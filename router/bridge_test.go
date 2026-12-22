package main

import (
	"context"
	"encoding/binary"
	"io"
	"net"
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

// client plays the macOS side: a stack whose raw IPv4 packets go through input/read.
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
			input(append([]byte(nil), v.AsSlice()...))
			v.Release()
			pkt.DecRef()
		}
	}()
	go func() {
		buf := make([]byte, 1500)
		for {
			n := read(buf)
			if n == 0 {
				return
			}
			pkt := stack.NewPacketBuffer(stack.PacketBufferOptions{Payload: buffer.MakeWithData(append([]byte(nil), buf[:n]...))})
			ep.InjectInbound(ipv4.ProtocolNumber, pkt)
			pkt.DecRef()
		}
	}()
	return s
}

func addr(ip string, port int) tcpip.FullAddress {
	return tcpip.FullAddress{Addr: tcpip.AddrFromSlice(net.ParseIP(ip).To4()), Port: uint16(port)}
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
				h := make([]byte, 10) // ver cmd rsv atyp=1 ip4 port
				if _, err := io.ReadFull(c, h); err != nil {
					return
				}
				got <- net.IP(h[4:8]).String() + ":" + strconv.Itoa(int(binary.BigEndian.Uint16(h[8:])))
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
	if !update([]byte(`{"nas.home.ts.net":{"IP":"100.64.0.7","Port":` + strconv.Itoa(port) + `}}`)) {
		t.Fatal("update")
	}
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

	done := make(chan int)
	go func() { done <- read(b) }()
	stop()
	select {
	case n := <-done:
		if n != 0 {
			// a queued packet may win the race; the next read must see the stop
			if read(b) != 0 {
				t.Fatal("read after stop")
			}
		}
	case <-time.After(5 * time.Second):
		t.Fatal("read did not unblock on stop")
	}
}
