package main

import (
	"net"
	"reflect"
	"testing"
)

func TestSuffixes(t *testing.T) {
	for name, want := range map[string]bool{"host.work.ts.net": true, "host.home.internal": true, "host.ts.net": false, "host.example.org": false, "host.work.ts.net.example.org": false, "host.vpn.example.org": true, "host.fakevpn.example.org": false} {
		if allowed(name, []string{"vpn.example.org"}) != want {
			t.Error(name)
		}
	}
}

func TestParseRequestAndPeerIP(t *testing.T) {
	names, ips, _, err := parseRequest([]byte(`["nas.home.ts.net"]`))
	if err != nil || !reflect.DeepEqual(names, []string{"nas.home.ts.net"}) || len(ips) != 0 {
		t.Fatalf("legacy array: %v %v %v", names, ips, err)
	}
	names, ips, _, err = parseRequest([]byte(`{"names":["nas.home.ts.net"],"ips":["100.64.0.2","100.64.0.1","100.64.0.2"]}`))
	if err != nil || !reflect.DeepEqual(names, []string{"nas.home.ts.net"}) || !reflect.DeepEqual(ips, []string{"100.64.0.1", "100.64.0.2"}) {
		t.Fatalf("object request: %v %v %v", names, ips, err)
	}
	for _, bad := range []string{
		"100.100.100.100",
		"100.64.0.0",
		"100.127.255.255",
		"100.63.255.255",
		"100.128.0.0",
		"127.0.0.1",
		"192.168.1.1",
		"10.0.0.1",
		"198.19.0.1",
		"8.8.8.8",
		"::ffff:100.64.0.1",
		"0100.64.0.1",
		"",
		"not-an-ip",
	} {
		if validatePeerIP(bad) == nil {
			t.Errorf("accepted invalid peer IP %q", bad)
		}
	}
	for _, badReq := range []string{
		`[]`,
		`{"names":[],"ips":["100.64.0.1"]}`,
		`{"names":["nas.home.ts.net"],"ips":["127.0.0.1"]}`,
		`{"names":["nas.home.ts.net"],"ips":["100.100.100.100"]}`,
		`not-json`,
	} {
		if _, _, _, err := parseRequest([]byte(badReq)); err == nil {
			t.Errorf("accepted invalid request %s", badReq)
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

func TestNoSearch(t *testing.T) {
	_, _, policy, err := parseRequest([]byte(`{"names":["nas.home.ts.net"],"noSearch":true}`))
	if err != nil || !policy.disabled || policy.filtered {
		t.Fatal("lost search policy", err)
	}
}

func TestFilteredSearch(t *testing.T) {
	_, _, policy, err := parseRequest([]byte(`{"names":["git.work.internal"],"noSearch":true,"filtered":true}`))
	if err != nil || !policy.filtered || !policy.disabled {
		t.Fatal(policy, err)
	}
}

func TestSubnetRoutes(t *testing.T) {
	_, got, _, err := parseRequest([]byte(`{"names":["nas.home.ts.net"],"ips":["10.1.11.0/24","100.64.0.1","10.1.11.0/24"]}`))
	if err != nil || !reflect.DeepEqual(got, []string{"10.1.11.0/24", "100.64.0.1"}) {
		t.Fatal(got, err)
	}
	for _, ok := range []string{"10.0.0.0/8", "10.2.0.0/22", "172.16.0.0/12", "192.168.1.5/32"} {
		if err := validateSubnet(ok); err != nil {
			t.Error(err)
		}
	}
	for _, bad := range []string{"0.0.0.0/0", "0.0.0.0/1", "8.8.8.0/24", "10.0.0.0/7", "10.1.11.5/24", "172.0.0.0/8", "192.0.0.0/8",
		"100.64.0.0/10", "127.0.0.0/8", "169.254.0.0/16", "198.19.0.0/16", "fd00::/8", "::ffff:10.0.0.0/104", "10.1.11.0/024", "10.1.11.0/", "-net/24"} {
		if validateSubnet(bad) == nil {
			t.Errorf("accepted %q", bad)
		}
		if _, _, _, err := parseRequest([]byte(`{"names":["nas.home.ts.net"],"ips":["` + bad + `"]}`)); err == nil {
			t.Errorf("accepted request with %q", bad)
		}
	}
	lan := []net.Addr{&net.IPNet{IP: net.IPv4(10, 1, 11, 20), Mask: net.CIDRMask(24, 32)}, &net.IPNet{IP: net.ParseIP("fe80::1"), Mask: net.CIDRMask(64, 128)}}
	if got := withoutLocal([]string{"10.1.0.0/16", "10.1.11.0/25", "10.2.0.0/22", "100.64.0.1"}, lan); !reflect.DeepEqual(got, []string{"10.2.0.0/22", "100.64.0.1"}) {
		t.Fatal(got)
	}
}
