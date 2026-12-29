package main

import (
	"net"
	"net/netip"
	"os"
	"os/exec"
	"testing"
)

func TestSubnetLookup(t *testing.T) {
	r := router{ids: map[string]string{}}
	r.update(map[string]target{"nas.home.ts.net": {"100.64.0.7", 21111}})
	r.setSubnets([]subnet{{netip.MustParsePrefix("10.1.10.0/24"), 21111}, {netip.MustParsePrefix("10.1.11.0/24"), 22222}}, nil)
	for ip, want := range map[string]target{
		"10.1.10.5":   {"10.1.10.5", 21111},
		"10.1.11.227": {"10.1.11.227", 22222},
		"100.64.0.7":  {"100.64.0.7", 21111},
		"10.1.12.1":   {},
		"8.8.8.8":     {},
	} {
		if got, ok := r.lookup(ip); got != want || ok != (want != target{}) {
			t.Errorf("%s: %v %v", ip, got, ok)
		}
	}
	r.setSubnets(nil, nil)
	if _, ok := r.lookup("10.1.11.227"); ok {
		t.Fatal("stale subnet")
	}
}

func TestFromDaemon(t *testing.T) {
	l, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer l.Close()
	c, err := net.Dial("tcp4", l.Addr().String())
	if err != nil {
		t.Fatal(err)
	}
	defer c.Close()
	u, err := net.ListenUDP("udp", nil)
	if err != nil {
		t.Fatal(err)
	}
	defer u.Close()
	tcpPort, remote := uint16(c.LocalAddr().(*net.TCPAddr).Port), uint16(l.Addr().(*net.TCPAddr).Port)
	udpPort := uint16(u.LocalAddr().(*net.UDPAddr).Port)

	r := router{daemons: []int{os.Getpid()}}
	if !r.fromDaemon(true, tcpPort, remote) || !r.fromDaemon(false, udpPort, 41641) {
		t.Fatal("missed a daemon socket")
	}
	if r.fromDaemon(true, tcpPort, remote+1) {
		t.Fatal("matched a different connection")
	}

	other := exec.Command("/bin/sleep", "10")
	if err := other.Start(); err != nil {
		t.Fatal(err)
	}
	defer func() { other.Process.Kill(); other.Wait() }()
	r.daemons = []int{other.Process.Pid}
	if r.fromDaemon(true, tcpPort, remote) || r.fromDaemon(false, udpPort, 41641) {
		t.Fatal("blamed an unrelated process")
	}
}
