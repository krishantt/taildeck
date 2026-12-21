package main

import (
	"github.com/miekg/dns"
	"testing"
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
	r.update(map[string]target{b: work})
	if _, ok := r.routes[x]; ok || lookup(b) != y {
		t.Fatal("stale route")
	}
	if r.answer(new(dns.Msg).SetQuestion(a+".", dns.TypeA)).Rcode != dns.RcodeNameError {
		t.Fatal("stale record")
	}
}
