// Package main forwards utun packets for selected destinations into per-profile SOCKS proxies.
package main

import (
	"encoding/binary"
	"fmt"
	"io"
	"net"
	"os"
	"slices"
	"sort"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/miekg/dns"
	"github.com/xjasonlyu/tun2socks/v2/core"
	"github.com/xjasonlyu/tun2socks/v2/core/adapter"
	"github.com/xjasonlyu/tun2socks/v2/core/device/iobased"
	"golang.org/x/net/proxy"
	"local/taildeck/route"
)

const dnsIP = "198.19.255.253"

type target struct {
	IP   string
	Port int
}
type router struct {
	sync.RWMutex
	names  map[string]string
	routes map[string]target
	direct map[string]target
	ids    map[string]string
	flows  map[*udpFlow]struct{}
	// Accepted subnet routes and the daemons whose own traffic must bypass them.
	subnets []subnet
	daemons []int
	// Peer addresses the Primary also uses. Reach these managed peers by name.
	reserved []string
}

func (r *router) update(m map[string]target) { r.updateWithAliases(m, nil) }

func (r *router) updateWithAliases(m map[string]target, aliases map[string]string) {
	r.Lock()
	defer r.Unlock()
	r.names = map[string]string{}
	r.routes = map[string]target{}
	r.direct = map[string]target{}
	ambiguous := map[string]bool{}
	for name, t := range m {
		key := name + "/" + t.IP
		ip := r.ids[key]
		if ip == "" {
			n := len(r.ids) + 1
			if n >= 65280 {
				continue
			}
			ip = fmt.Sprintf("198.19.%d.%d", n/256, n%256)
			r.ids[key] = ip
		}
		r.names[strings.ToLower(name)+"."] = ip
		r.routes[ip] = t
		if route.IsPeer(t.IP) && !ambiguous[t.IP] && !slices.Contains(r.reserved, t.IP) {
			if prev, exists := r.direct[t.IP]; exists && prev.Port != t.Port {
				delete(r.direct, t.IP)
				ambiguous[t.IP] = true
			} else {
				r.direct[t.IP] = t
			}
		}
	}
	for f := range r.flows {
		if t, ok := r.lookup(f.local); !ok || t != f.target {
			f.cancel()
		}
	}
	for alias, name := range aliases {
		if ip := r.names[name+"."]; ip != "" && r.names[alias+"."] == "" {
			r.names[alias+"."] = ip
		}
	}
}

func (r *router) directIPs() []string {
	r.RLock()
	defer r.RUnlock()
	ips := make([]string, 0, len(r.direct))
	for ip := range r.direct {
		ips = append(ips, ip)
	}
	sort.Strings(ips)
	return ips
}
func (r *router) answer(q *dns.Msg) *dns.Msg {
	a := new(dns.Msg)
	a.SetReply(q)
	a.Authoritative = true
	if len(q.Question) != 1 {
		return a
	}
	x := q.Question[0]
	r.RLock()
	ip := r.names[strings.ToLower(x.Name)]
	r.RUnlock()
	if ip == "" {
		a.Rcode = dns.RcodeNameError
	} else if x.Qtype == dns.TypeA {
		a.Answer = []dns.RR{&dns.A{Hdr: dns.RR_Header{Name: x.Name, Rrtype: dns.TypeA, Class: dns.ClassINET, Ttl: 1}, A: net.ParseIP(ip).To4()}}
	}
	return a
}

// reply answers one wire-format query; nil means drop it.
func (r *router) reply(b []byte) []byte {
	q := new(dns.Msg)
	if q.Unpack(b) != nil {
		return nil
	}
	out, _ := r.answer(q).Pack()
	return out
}

func (r *router) HandleUDP(c adapter.UDPConn) {
	id := c.ID()
	if id.LocalAddress.String() != dnsIP {
		r.forwardUDP(c)
		return
	}
	if id.LocalPort != 53 {
		c.Close()
		return
	}
	go func() {
		defer c.Close()
		buf := make([]byte, 65535)
		for {
			c.SetReadDeadline(time.Now().Add(30 * time.Second))
			n, e := c.Read(buf)
			if e != nil {
				return
			}
			if out := r.reply(buf[:n]); out != nil {
				c.Write(out)
			}
		}
	}()
}

func (r *router) serveTCPDNS(c net.Conn) {
	for {
		c.SetDeadline(time.Now().Add(30 * time.Second))
		var n uint16
		if binary.Read(c, binary.BigEndian, &n) != nil {
			return
		}
		b := make([]byte, n)
		if _, e := io.ReadFull(c, b); e != nil {
			return
		}
		out := r.reply(b)
		if out == nil {
			return
		}
		if _, e := c.Write(append(binary.BigEndian.AppendUint16(nil, uint16(len(out))), out...)); e != nil {
			return
		}
	}
}

func (r *router) HandleTCP(c adapter.TCPConn) {
	go func() {
		defer c.Close()
		id := c.ID()
		local := id.LocalAddress.String()
		if local == dnsIP && id.LocalPort == 53 {
			r.serveTCPDNS(c)
			return
		}
		r.RLock()
		t, ok := r.lookup(local)
		r.RUnlock()
		if !ok || isSubnetIP(local) && r.fromDaemon(true, id.RemotePort, id.LocalPort) {
			return
		}
		d, e := proxy.SOCKS5("tcp", fmt.Sprintf("127.0.0.1:%d", t.Port), nil, &net.Dialer{Timeout: 10 * time.Second})
		if e != nil {
			return
		}
		out, e := d.Dial("tcp", net.JoinHostPort(t.IP, strconv.Itoa(int(id.LocalPort))))
		if e != nil {
			return
		}
		defer out.Close()
		go func() {
			io.Copy(out, c)
			if w, ok := out.(interface{ CloseWrite() error }); ok {
				w.CloseWrite()
			}
		}()
		io.Copy(c, out)
	}()
}

// pipe is the link between the stack and the packet flow: in carries packets to the stack, out from it.
type pipe struct{ in, out chan []byte }

func (p *pipe) Read(b []byte) (int, error) { return copy(b, <-p.in), nil }
func (p *pipe) Write(b []byte) (int, error) {
	p.out <- append([]byte(nil), b...)
	return len(b), nil
}

var (
	cur *pipe
	rt  = &router{ids: map[string]string{}}
)

func start() bool {
	p := &pipe{in: make(chan []byte, 256), out: make(chan []byte, 256)}
	ep, e := iobased.New(p, 1500, 0)
	if e != nil {
		return false
	}
	if _, e = core.CreateStack(&core.Config{LinkEndpoint: ep, TransportHandler: rt}); e != nil {
		return false
	}
	cur = p
	return true
}

func main() {
	if err := runClient(); err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(1)
	}
}
