package main

import (
	"net"
	"reflect"
	"strings"
	"testing"
)

func TestSuffixes(t *testing.T) {
	for name, want := range map[string]bool{"host.work.ts.net": true, "host.home.internal": true, "host.ts.net": false, "host.example.org": false, "host.work.ts.net.example.org": false, "host.vpn.example.org": true, "host.fakevpn.example.org": false} {
		if allowed(name, []string{"vpn.example.org"}) != want {
			t.Error(name)
		}
	}
}

func TestApproval(t *testing.T) {
	path := t.TempDir() + "/dns.json"
	for _, bad := range []string{"arpa", "com", "local", "localhost", "co.uk", "github.io", "*.example.net", "example.org.", "a..b", "EXAMPLE.ORG", "127.0.0.1", "in-addr.arpa", "evil.com\nfoo", "-a.example"} {
		if changeApproval(path, "--approve", bad) == nil {
			t.Fatalf("accepted %q", bad)
		}
	}
	for _, domain := range []string{"home.arpa", "vpn.example.org", "lan", "home.arpa"} {
		if e := changeApproval(path, "--approve", domain); e != nil {
			t.Fatal(e)
		}
	}
	if !allowed("nas.lan", []string{"lan"}) || validateSuffix("lan") != nil {
		t.Fatal("private suffix rejected")
	}
	list, e := approvals(path)
	if e != nil || len(list) != 3 || !allowed("nas.home.arpa", list) || !allowed("nas.lan", list) || allowed("nas.other.home.arpa", list) || allowed("nas.evilhome.arpa", list) {
		t.Fatal(list, e)
	}
	if e = changeApproval(path, "--revoke", "home.arpa"); e != nil {
		t.Fatal(e)
	}
	list, e = approvals(path)
	if e != nil || allowed("nas.home.arpa", list) || !allowed("nas.vpn.example.org", list) || !allowed("nas.lan", list) {
		t.Fatal(list, e)
	}
}

func TestWithoutLocal(t *testing.T) {
	lan := []net.Addr{&net.IPNet{IP: net.IPv4(10, 1, 11, 20), Mask: net.CIDRMask(24, 32)}, &net.IPNet{IP: net.ParseIP("fe80::1"), Mask: net.CIDRMask(64, 128)}}
	if got := withoutLocal([]string{"10.1.0.0/16", "10.1.11.0/25", "10.2.0.0/22", "100.64.0.1"}, lan); !reflect.DeepEqual(got, []string{"10.2.0.0/22", "100.64.0.1"}) {
		t.Fatal(got)
	}
}

func TestSyncRoutesRetriesOccupiedRoute(t *testing.T) {
	real := runRoute
	defer func() { runRoute = real }()
	occupied, calls := true, []string{}
	runRoute = func(args ...string) ([]byte, error) {
		calls = append(calls, strings.Join(args[1:4], " "))
		if occupied && args[1] == "add" {
			return []byte("add net 10.1.11.0: gateway utun9: File exists"), nil
		}
		return nil, nil
	}
	installed, want := map[string]bool{}, []string{"10.1.11.0/24"}
	syncRoutes("utun9", installed, want)
	syncRoutes("utun9", installed, nil) // must not delete another VPN's route
	if len(installed) != 0 || !reflect.DeepEqual(calls, []string{"add -net 10.1.11.0/24"}) {
		t.Fatal(installed, calls)
	}
	occupied = false
	syncRoutes("utun9", installed, want)
	syncRoutes("utun9", installed, want)
	syncRoutes("utun9", installed, nil)
	if len(installed) != 0 || !reflect.DeepEqual(calls[1:], []string{"add -net 10.1.11.0/24", "delete -net 10.1.11.0/24"}) {
		t.Fatal(installed, calls)
	}
}
