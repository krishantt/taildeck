package main

import (
	"encoding/json"
	"net"
	"os"
	"os/exec"
	"reflect"
	"slices"
	"testing"

	"github.com/miekg/dns"
	"local/taildeck/route"
)

func planOf(names map[string]target, direct map[string]int) routePlan {
	p := routePlan{Direct: direct}
	data, _ := json.Marshal(names)
	if err := json.Unmarshal(data, &p.Names); err != nil {
		panic(err)
	}
	return p
}

func TestOverlappingTailnets(t *testing.T) {
	r := router{ids: map[string]string{}}
	a, b := "nas.home.ts.net", "nas.work.ts.net"
	home, work := target{"100.64.0.1", 21111}, target{"100.64.0.1", 22222}
	r.apply(planOf(map[string]target{a: home, b: work}, nil))
	lookup := func(name string) string {
		msg := r.answer(new(dns.Msg).SetQuestion(name+".", dns.TypeA))
		if len(msg.Answer) != 1 {
			t.Fatal(name)
		}
		return msg.Answer[0].(*dns.A).A.String()
	}
	x, y := lookup(a), lookup(b)
	if x == y || r.routes[x] != home || r.routes[y] != work {
		t.Fatal("routing collision")
	}
	r.apply(planOf(map[string]target{b: work}, nil))
	if _, ok := r.routes[x]; ok || lookup(b) != y {
		t.Fatal("stale route")
	}
	if r.answer(new(dns.Msg).SetQuestion(a+".", dns.TypeA)).Rcode != dns.RcodeNameError {
		t.Fatal("stale record")
	}
}

func TestIsPeer6(t *testing.T) {
	for s, want := range map[string]bool{
		"fd7a:115c:a1e0::7": true, "fd7a:115c:a1e0:ab12::1": true,
		"fd7a:115c:a1e1::7": false, "2001:db8::1": false, "::1": false, "fe80::1": false,
		"fd7a:115c:a1e0::7%en0": false, "100.64.0.1": false, "::ffff:100.64.0.1": false, "": false,
	} {
		if isPeer6(s) != want {
			t.Error(s)
		}
	}
}

// The payload matches the one RoutePlan encodes in PrimaryTests.swift.
func TestApplyPayload(t *testing.T) {
	var p routePlan
	if err := json.Unmarshal([]byte(`{"names":{"nas.home.ts.net":{"IP":"100.64.0.7","Port":21111,"UniqueShort":true},"tv.vpn.example.org":{"IP":"100.64.0.8","Port":21111,"UniqueShort":true}},
		"noSearch":true,"direct":{"100.64.0.7":21111},"subnets":{"10.1.11.0/24":22222},"daemons":{"21111":41,"22222":42}}`), &p); err != nil {
		t.Fatal(err)
	}
	r := router{ids: map[string]string{}}
	req, err := r.apply(p)
	if err != nil {
		t.Fatal(err)
	}
	slices.Sort(req.Names)
	slices.Sort(req.Routes)
	want := route.Request{NoSearch: true, Filtered: true, Names: []string{"nas.home.ts.net", "tv.vpn.example.org"}, Routes: []string{"10.1.11.0/24", "100.64.0.7"}}
	if !reflect.DeepEqual(req, want) || !reflect.DeepEqual(r.daemons, map[int]int{21111: 41, 22222: 42}) {
		t.Fatalf("%+v %v", req, r.daemons)
	}
	data, _ := json.Marshal(req)
	if _, err := route.Decode(data); err != nil {
		t.Fatal("helper would refuse", err)
	}
	if r.names["nas.taildeck.invalid."] != r.names["nas.home.ts.net."] || r.names["tv.taildeck.invalid."] != "" {
		t.Fatal("short names", r.names)
	}
	for ip, want := range map[string]kind{r.names["nas.home.ts.net."]: byName, "100.64.0.7": byAddress, "10.1.11.227": bySubnet, "100.64.0.8": unrouted, "10.1.12.1": unrouted, "8.8.8.8": unrouted} {
		if _, got := r.lookup(ip); got != want {
			t.Errorf("%s: %v", ip, got)
		}
	}
	// A malformed plan leaves the current table alone.
	if _, err := r.apply(routePlan{Subnets: map[string]int{"bad": 1}}); err == nil || len(r.routes) != 2 {
		t.Fatal("half-applied plan")
	}
	if _, err := r.apply(routePlan{}); err != nil || len(r.names)+len(r.routes)+len(r.direct)+len(r.subnets) != 0 {
		t.Fatal("stale table")
	}
}

func TestAdmitRefusesDaemons(t *testing.T) {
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
	other := exec.Command("/bin/sleep", "10")
	if err := other.Start(); err != nil {
		t.Fatal(err)
	}
	defer func() { other.Process.Kill(); other.Wait() }()
	source, port := uint16(c.LocalAddr().(*net.TCPAddr).Port), uint16(l.Addr().(*net.TCPAddr).Port)
	udp := uint16(u.LocalAddr().(*net.UDPAddr).Port)
	me, them := os.Getpid(), other.Process.Pid

	r := router{ids: map[string]string{}}
	plan := planOf(map[string]target{"nas.home.ts.net": {"100.64.0.7", 1}, "lan.home.ts.net": {"192.168.1.5", 1}}, map[string]int{"100.64.0.7": 1})
	plan.Subnets = map[string]int{"10.1.11.0/24": 1}
	for _, test := range []struct {
		daemons        map[int]int
		direct, subnet bool
	}{
		{map[int]int{1: me, 2: them}, false, false}, // the route's own daemon
		{map[int]int{1: them, 2: me}, true, false},  // another profile's daemon
		{map[int]int{1: them}, true, true},          // an ordinary app
	} {
		plan.Daemons = test.daemons
		r.apply(plan)
		for _, tcp := range []bool{true, false} {
			from := source
			if !tcp {
				from = udp
			}
			if _, ok := r.admit(tcp, "100.64.0.7", from, port); ok != test.direct {
				t.Errorf("direct tcp=%v %v", tcp, test)
			}
			if _, ok := r.admit(tcp, "10.1.11.227", from, port); ok != test.subnet {
				t.Errorf("subnet tcp=%v %v", tcp, test)
			}
			if _, ok := r.admit(tcp, r.names["nas.home.ts.net."], from, port); !ok {
				t.Error("refused a full name")
			}
		}
	}
	if ownsFlow(me, true, source, port+1) {
		t.Error("matched a different connection")
	}
	if _, ok := r.admit(false, r.names["lan.home.ts.net."], udp, port); ok {
		t.Error("UDP to a non-peer address")
	}
	if _, ok := r.admit(true, "8.8.8.8", source, port); ok {
		t.Error("admitted an unrouted address")
	}
}
