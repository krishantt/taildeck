package main

import (
	"context"
	"encoding/binary"
	"io"
	"net"
	"os"
	"strconv"
	"testing"
	"time"

	"github.com/miekg/dns"
	"gvisor.dev/gvisor/pkg/buffer"
	"gvisor.dev/gvisor/pkg/tcpip"
	"gvisor.dev/gvisor/pkg/tcpip/adapters/gonet"
	"gvisor.dev/gvisor/pkg/tcpip/header"
	"gvisor.dev/gvisor/pkg/tcpip/link/channel"
	"gvisor.dev/gvisor/pkg/tcpip/network/ipv4"
	"gvisor.dev/gvisor/pkg/tcpip/stack"
	"gvisor.dev/gvisor/pkg/tcpip/transport/tcp"
	"gvisor.dev/gvisor/pkg/tcpip/transport/udp"
)

// client plays the macOS side: a stack whose raw IPv4 packets go through the pipe.
func client(t *testing.T) *stack.Stack {
	s := stack.New(stack.Options{
		NetworkProtocols:   []stack.NetworkProtocolFactory{ipv4.NewProtocol},
		TransportProtocols: []stack.TransportProtocolFactory{tcp.NewProtocol, udp.NewProtocol},
	})
	ep := channel.New(256, 1500, "")
	if e := s.CreateNIC(1, ep); e != nil {
		t.Fatal(e)
	}
	s.AddProtocolAddress(1, tcpip.ProtocolAddress{Protocol: ipv4.ProtocolNumber,
		AddressWithPrefix: tcpip.AddrFrom4([4]byte{198, 19, 255, 254}).WithPrefix()}, stack.AddressProperties{})
	s.SetRouteTable([]tcpip.Route{{Destination: header.IPv4EmptySubnet, NIC: 1}})
	ctx, cancel := context.WithCancel(context.Background())
	t.Cleanup(func() { cancel(); s.Close() })
	go func() {
		for {
			pkt := ep.ReadContext(ctx)
			if pkt == nil {
				return
			}
			v := pkt.ToView()
			cur.in <- append([]byte(nil), v.AsSlice()...)
			v.Release()
			pkt.DecRef()
		}
	}()
	go func() {
		for data := range cur.out {
			pkt := stack.NewPacketBuffer(stack.PacketBufferOptions{Payload: buffer.MakeWithData(data)})
			ep.InjectInbound(ipv4.ProtocolNumber, pkt)
			pkt.DecRef()
		}
	}()
	return s
}

func addr(ip string, port int) tcpip.FullAddress {
	return tcpip.FullAddress{Addr: tcpip.AddrFromSlice(net.ParseIP(ip).To4()), Port: uint16(port)}
}

// headerLen is the size of a SOCKS5 address header, from its address type.
func headerLen(h []byte) int {
	if h[3] == 4 {
		return 22
	}
	return 10
}

// fakeSocks accepts SOCKS5 CONNECT requests, records each target and echoes data.
func fakeSocks(t *testing.T) (int, chan string) {
	l, e := net.Listen("tcp", "127.0.0.1:0")
	if e != nil {
		t.Fatal(e)
	}
	t.Cleanup(func() { l.Close() })
	got := make(chan string, 4)
	go func() {
		for {
			c, e := l.Accept()
			if e != nil {
				return
			}
			go func(c net.Conn) {
				defer c.Close()
				b := make([]byte, 3)
				if _, err := io.ReadFull(c, b); err != nil {
					return
				}
				c.Write([]byte{5, 0})
				h := make([]byte, 22) // ver cmd rsv atyp ip port
				if _, err := io.ReadFull(c, h[:4]); err != nil {
					return
				}
				h = h[:headerLen(h)]
				if _, err := io.ReadFull(c, h[4:]); err != nil {
					return
				}
				end := len(h) - 2
				got <- net.JoinHostPort(net.IP(h[4:end]).String(), strconv.Itoa(int(binary.BigEndian.Uint16(h[end:]))))
				c.Write([]byte{5, 0, 0, 1, 0, 0, 0, 0, 0, 0})
				io.Copy(c, c)
			}(c)
		}
	}()
	return l.Addr().(*net.TCPAddr).Port, got
}

func TestBridge(t *testing.T) {
	if !start() {
		t.Fatal("start")
	}
	port, got := fakeSocks(t)
	rt.apply(planOf(map[string]target{"nas.home.ts.net": {"100.64.0.7", port}}, map[string]int{"100.64.0.7": port}))
	s := client(t)
	q, _ := new(dns.Msg).SetQuestion("nas.home.ts.net.", dns.TypeA).Pack()

	u, e := gonet.DialUDP(s, nil, &tcpip.FullAddress{Addr: addr(dnsIP, 0).Addr, Port: 53}, ipv4.ProtocolNumber)
	if e != nil {
		t.Fatal(e)
	}
	defer u.Close()
	u.SetDeadline(time.Now().Add(5 * time.Second))
	u.Write(q)
	b := make([]byte, 512)
	n, e := u.Read(b)
	if e != nil {
		t.Fatal("udp dns:", e)
	}
	m := new(dns.Msg)
	if m.Unpack(b[:n]) != nil || len(m.Answer) != 1 {
		t.Fatal("udp answer", m)
	}
	ip := m.Answer[0].(*dns.A).A.String()

	c, e := gonet.DialTCP(s, addr(dnsIP, 53), ipv4.ProtocolNumber)
	if e != nil {
		t.Fatal("tcp dns dial:", e)
	}
	c.SetDeadline(time.Now().Add(5 * time.Second))
	c.Write(append(binary.BigEndian.AppendUint16(nil, uint16(len(q))), q...))
	var l uint16
	if e := binary.Read(c, binary.BigEndian, &l); e != nil {
		t.Fatal("tcp dns:", e)
	}
	io.ReadFull(c, b[:l])
	c.Close()
	if m.Unpack(b[:l]) != nil || m.Answer[0].(*dns.A).A.String() != ip {
		t.Fatal("tcp answer", m)
	}

	x, e := gonet.DialTCP(s, addr(ip, 8080), ipv4.ProtocolNumber)
	if e != nil {
		t.Fatal("proxy dial:", e)
	}
	x.SetDeadline(time.Now().Add(5 * time.Second))
	x.Write([]byte("ping"))
	if _, e := io.ReadFull(x, b[:4]); e != nil || string(b[:4]) != "ping" {
		t.Fatal("echo", e)
	}
	if g := <-got; g != "100.64.0.7:8080" {
		t.Fatal("socks target", g)
	}
	x.Close()

	// Direct Tailscale IP (100.64.0.7) without going through 198.19.x.x DNS.
	d, e := gonet.DialTCP(s, addr("100.64.0.7", 9090), ipv4.ProtocolNumber)
	if e != nil {
		t.Fatal("direct ip dial:", e)
	}
	d.SetDeadline(time.Now().Add(5 * time.Second))
	d.Write([]byte("pong"))
	if _, e := io.ReadFull(d, b[:4]); e != nil || string(b[:4]) != "pong" {
		t.Fatal("direct echo", e)
	}
	if g := <-got; g != "100.64.0.7:9090" {
		t.Fatal("direct socks target", g)
	}
	d.Close()

	// An IPv6-only device is reached by name, over IPv4 as far as the Mac can tell.
	rt.apply(planOf(map[string]target{"six.home.ts.net": {peer6, port}}, nil))
	v, e := gonet.DialTCP(s, addr(synthetic("six.home.ts.net"), 22), ipv4.ProtocolNumber)
	if e != nil {
		t.Fatal("ipv6 dial:", e)
	}
	v.SetDeadline(time.Now().Add(5 * time.Second))
	v.Write([]byte("six!"))
	if _, e := io.ReadFull(v, b[:4]); e != nil || string(b[:4]) != "six!" {
		t.Fatal("ipv6 echo", e)
	}
	if g := <-got; g != "["+peer6+"]:22" {
		t.Fatal("ipv6 socks target", g)
	}
	v.Close()

	checkSubnetTCP(t, s, port, got)
	checkUDPBridge(t, s, ip)
}

// fakeUDPRelay tags each response to identify the selected profile.
func fakeUDPRelay(t *testing.T, tag byte) (int, chan struct{}) {
	l, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { l.Close() })
	closed := make(chan struct{}, 4)
	go func() {
		for {
			c, err := l.Accept()
			if err != nil {
				return
			}
			go func() {
				defer c.Close()
				var b [10]byte
				c.SetDeadline(time.Now().Add(10 * time.Second))
				if _, err := io.ReadFull(c, b[:3]); err != nil {
					return
				}
				c.Write([]byte{5, 0})
				if _, err := io.ReadFull(c, b[:]); err != nil || b[1] != 3 {
					return
				}
				u, err := net.ListenUDP("udp4", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1)})
				if err != nil {
					return
				}
				defer u.Close()
				c.Write(binary.BigEndian.AppendUint16([]byte{5, 0, 0, 1, 127, 0, 0, 1}, uint16(u.LocalAddr().(*net.UDPAddr).Port)))
				go func() {
					buf := make([]byte, 8192)
					for {
						n, src, err := u.ReadFromUDP(buf)
						if err != nil {
							return
						}
						end := headerLen(buf) - 2
						host := net.IP(buf[4:end]).String()
						if n < end+2 || host != "100.64.0.7" && host != "10.1.11.7" && host != peer6 || binary.BigEndian.Uint16(buf[end:]) != 443 {
							return
						}
						buf[2] = 1
						u.WriteToUDP(buf[:n], src) // fragment must be ignored
						buf[2] = 0
						buf[end-1] = 8
						u.WriteToUDP(buf[:n], src) // wrong peer
						buf[end-1] = 7
						u.WriteToUDP(append(buf[:n], tag), src)
					}
				}()
				io.Copy(io.Discard, c)
				closed <- struct{}{}
			}()
		}
	}()
	return l.Addr().(*net.TCPAddr).Port, closed
}

const peer6 = "fd7a:115c:a1e0::7"

func synthetic(name string) string {
	rt.RLock()
	defer rt.RUnlock()
	return rt.names[name+"."]
}

func checkUDPBridge(t *testing.T, s *stack.Stack, homeIP string) {
	a, closedA := fakeUDPRelay(t, 'A')
	b, closedB := fakeUDPRelay(t, 'B')
	home := target{"100.64.0.7", a}
	work := target{"100.64.0.7", b}
	dial := func(ip string) net.Conn {
		dst := addr(ip, 443)
		c, err := gonet.DialUDP(s, nil, &dst, ipv4.ProtocolNumber)
		if err != nil {
			t.Fatal(err)
		}
		t.Cleanup(func() { c.Close() })
		return c
	}
	echo := func(c net.Conn, payload, tag string) {
		c.SetDeadline(time.Now().Add(3 * time.Second))
		if _, err := c.Write([]byte(payload)); err != nil {
			t.Fatal(err)
		}
		buf := make([]byte, 1500)
		n, err := c.Read(buf)
		if err != nil || string(buf[:n]) != payload+tag {
			t.Fatalf("UDP %s: %q %v", tag, buf[:n], err)
		}
	}
	waitClosed := func(ch chan struct{}) {
		select {
		case <-ch:
		case <-time.After(2 * time.Second):
			t.Fatal("UDP association still open")
		}
	}
	rt.apply(planOf(map[string]target{"nas.home.ts.net": home}, map[string]int{home.IP: a}))
	echo(dial(home.IP), "direct", "A")
	both := map[string]target{"nas.home.ts.net": home, "nas.work.ts.net": work}
	rt.apply(planOf(both, nil))
	waitClosed(closedA)
	workIP := synthetic("nas.work.ts.net")
	first, second := dial(homeIP), dial(workIP)
	echo(first, string(make([]byte, 1200)), "A")
	echo(second, "second", "B")
	rt.apply(planOf(both, nil))
	echo(first, "again", "A")
	rt.apply(planOf(map[string]target{"nas.work.ts.net": work}, nil))
	waitClosed(closedA)
	echo(second, "still here", "B")
	rt.apply(routePlan{})
	waitClosed(closedB)

	rt.apply(routePlan{Subnets: map[string]int{"10.1.11.0/24": a}})
	echo(dial("10.1.11.7"), "subnet", "A")
	rt.apply(routePlan{})
	waitClosed(closedA)

	rt.apply(planOf(map[string]target{"six.home.ts.net": {peer6, a}}, nil))
	echo(dial(synthetic("six.home.ts.net")), "six", "A")
	rt.apply(routePlan{})
	waitClosed(closedA)
}

func checkSubnetTCP(t *testing.T, s *stack.Stack, port int, got chan string) {
	subnets := map[string]int{"10.1.11.0/24": port}
	rt.apply(routePlan{Subnets: subnets})
	b := make([]byte, 4)
	c, err := gonet.DialTCP(s, addr("10.1.11.227", 5432), ipv4.ProtocolNumber)
	if err != nil {
		t.Fatal(err)
	}
	c.SetDeadline(time.Now().Add(5 * time.Second))
	c.Write([]byte("psql"))
	if _, err := io.ReadFull(c, b); err != nil || string(b) != "psql" {
		t.Fatal("subnet echo", err)
	}
	if g := <-got; g != "10.1.11.227:5432" {
		t.Fatal("subnet socks target", g)
	}
	c.Close()

	// This process stands in for a daemon that owns the flow's source port.
	l, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer l.Close()
	rt.apply(routePlan{Subnets: subnets, Daemons: map[int]int{port: os.Getpid()}})
	c, err = gonet.DialTCPWithBind(context.Background(), s, addr("198.19.255.254", l.Addr().(*net.TCPAddr).Port),
		addr("10.1.11.227", 5432), ipv4.ProtocolNumber)
	if err != nil {
		t.Fatal(err)
	}
	defer c.Close()
	c.SetDeadline(time.Now().Add(5 * time.Second))
	c.Write([]byte("loop"))
	if _, err := io.ReadFull(c, b); err == nil {
		t.Fatal("daemon flow re-entered the subnet route")
	}
	select {
	case g := <-got:
		t.Fatal("daemon flow reached SOCKS", g)
	default:
	}
}
