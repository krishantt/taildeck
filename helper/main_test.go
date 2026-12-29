package main

import (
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
