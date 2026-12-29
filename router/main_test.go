package main

import (
	"reflect"
	"testing"

	"github.com/miekg/dns"
)

func TestOverlappingTailnets(t *testing.T) {
	r := router{ids: map[string]string{}}
	a, b := "nas.home.ts.net", "nas.work.ts.net"
	home, work := target{"100.64.0.1", 21111}, target{"100.64.0.1", 22222}
	r.update(map[string]target{a: home, b: work})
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
	if len(r.directIPs()) != 0 {
		t.Fatalf("expected overlapping IP to be excluded from direct routes, got %v", r.directIPs())
	}
	r.update(map[string]target{b: work})
	if _, ok := r.routes[x]; ok || lookup(b) != y {
		t.Fatal("stale route")
	}
	if r.answer(new(dns.Msg).SetQuestion(a+".", dns.TypeA)).Rcode != dns.RcodeNameError {
		t.Fatal("stale record")
	}
	if !reflect.DeepEqual(r.directIPs(), []string{"100.64.0.1"}) || r.direct["100.64.0.1"] != work {
		t.Fatalf("expected unambiguous direct route after removal, got %v", r.direct)
	}
}

func TestDirectIPFiltering(t *testing.T) {
	r := router{ids: map[string]string{}}
	r.update(map[string]target{
		"ok.home.ts.net":      {"100.64.0.7", 21111},
		"same.home.ts.net":    {"100.64.0.8", 21111},
		"alias.home.ts.net":   {"100.64.0.8", 21111},
		"magic.home.ts.net":   {"100.100.100.100", 21111},
		"lan.home.ts.net":     {"192.168.1.5", 21111},
		"loop.home.ts.net":    {"127.0.0.1", 21111},
		"netaddr.home.ts.net": {"100.64.0.0", 21111},
	})
	want := []string{"100.64.0.7", "100.64.0.8"}
	if got := r.directIPs(); !reflect.DeepEqual(got, want) {
		t.Fatalf("got %v, want %v", got, want)
	}
}

func TestFilteredShortNames(t *testing.T) {
	r := router{ids: map[string]string{}}
	peers := map[string]target{
		"nas.home.ts.net":   {"100.64.0.1", 21111},
		"nas.work.internal": {"100.64.0.2", 22222},
		"git.work.internal": {"100.64.0.3", 22222},
	}
	r.updateWithAliases(peers, map[string]string{"git.taildeck.invalid": "git.work.internal"})
	if r.names["git.taildeck.invalid."] == "" || r.names["git.taildeck.invalid."] != r.names["git.work.internal."] || r.names["nas.taildeck.invalid."] != "" || r.names["nas.work.internal."] == r.names["nas.home.ts.net."] {
		t.Fatal(r.names)
	}
	r.update(peers)
	if r.names["git.taildeck.invalid."] != "" {
		t.Fatal("stale alias")
	}
}

func TestPrimaryKeepsItsAddress(t *testing.T) {
	r := router{ids: map[string]string{}}
	peers := map[string]target{"nas.work.internal": {"100.64.0.7", 21111}, "git.work.internal": {"100.64.0.8", 21111}}
	r.setReserved([]string{"100.64.0.7"})
	r.update(peers)
	if got := r.directIPs(); !reflect.DeepEqual(got, []string{"100.64.0.8"}) || r.routes[r.names["nas.work.internal."]] != peers["nas.work.internal"] {
		t.Fatal(got, r.routes)
	}
	r.setReserved(nil)
	r.update(peers)
	if len(r.directIPs()) != 2 {
		t.Fatal("reservation outlived the Primary")
	}
}
