package main

import (
	"bytes"
	"context"
	"encoding/binary"
	"io"
	"net"
	"strconv"
	"time"

	"github.com/xjasonlyu/tun2socks/v2/core/adapter"
)

const maxUDPFlows = 256
const udpIdle = 90 * time.Second

type udpFlow struct {
	local  string
	target target
	cancel context.CancelFunc
}

func (r *router) forwardUDP(c adapter.UDPConn) {
	id := c.ID()
	local := id.LocalAddress.String()
	t, ok := r.admit(false, local, id.RemotePort, id.LocalPort)
	r.Lock()
	// The plan may have changed since the flow was admitted.
	if now, _ := r.lookup(local); !ok || now != t || len(r.flows) >= maxUDPFlows || id.LocalPort == 0 {
		r.Unlock()
		c.Close()
		return
	}
	if r.flows == nil {
		r.flows = make(map[*udpFlow]struct{})
	}
	ctx, cancel := context.WithCancel(context.Background())
	f := &udpFlow{local, t, cancel}
	r.flows[f] = struct{}{}
	r.Unlock()
	go func() {
		defer func() {
			cancel()
			c.Close()
			r.Lock()
			delete(r.flows, f)
			r.Unlock()
		}()
		f.serve(ctx, c, id.LocalPort)
	}()
}

// udpHeader is the SOCKS5 prefix that names a datagram's destination.
func udpHeader(ip string, port uint16) []byte {
	kind, addr := byte(1), net.ParseIP(ip).To4()
	if addr == nil {
		kind, addr = 4, net.ParseIP(ip)
	}
	return binary.BigEndian.AppendUint16(append([]byte{0, 0, 0, kind}, addr...), port)
}

// Each local flow owns a SOCKS5 association. The control socket determines
// its lifetime. Only accept replies from the selected relay and peer.
func (f *udpFlow) serve(ctx context.Context, c net.Conn, port uint16) {
	d := net.Dialer{Timeout: 5 * time.Second}
	ctrl, err := d.DialContext(ctx, "tcp4", net.JoinHostPort("127.0.0.1", strconv.Itoa(f.target.Port)))
	if err != nil {
		return
	}
	defer ctrl.Close()
	stop := context.AfterFunc(ctx, func() { ctrl.Close(); c.Close() })
	defer stop()
	ctrl.SetDeadline(time.Now().Add(5 * time.Second))
	var reply [10]byte
	if _, err = ctrl.Write([]byte{5, 1, 0}); err != nil {
		return
	}
	if _, err = io.ReadFull(ctrl, reply[:2]); err != nil || reply[0] != 5 || reply[1] != 0 {
		return
	}
	if _, err = ctrl.Write([]byte{5, 3, 0, 1, 0, 0, 0, 0, 0, 0}); err != nil {
		return
	}
	if _, err = io.ReadFull(ctrl, reply[:]); err != nil || !bytes.Equal(reply[:8], []byte{5, 0, 0, 1, 127, 0, 0, 1}) {
		return
	}
	relayPort := binary.BigEndian.Uint16(reply[8:])
	if relayPort == 0 {
		return
	}
	relay, err := net.DialUDP("udp4", nil, &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1), Port: int(relayPort)})
	if err != nil {
		return
	}
	defer relay.Close()
	ctrl.SetDeadline(time.Time{})
	go func() { var b [1]byte; ctrl.Read(b[:]); f.cancel() }()

	header := udpHeader(f.target.IP, port)
	touch := func() { c.SetReadDeadline(time.Now().Add(udpIdle)) }
	touch()
	go func() {
		defer f.cancel()
		buf := make([]byte, 8193)
		for {
			n, err := relay.Read(buf)
			if err != nil {
				return
			}
			if n < len(header) || n > 8192 || !bytes.Equal(buf[:len(header)], header) {
				continue
			}
			if ctx.Err() != nil {
				return
			}
			touch()
			if _, err = c.Write(buf[len(header):n]); err != nil {
				return
			}
		}
	}()
	buf := make([]byte, len(header)+65535)
	copy(buf, header)
	for {
		n, err := c.Read(buf[len(header):])
		if err != nil || ctx.Err() != nil {
			return
		}
		touch()
		// The bundled daemon reads SOCKS datagrams into an 8 KiB buffer.
		if n+len(header) > 8192 {
			continue
		}
		if _, err = relay.Write(buf[:len(header)+n]); err != nil {
			return
		}
	}
}
