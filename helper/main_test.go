package main

import "testing"

func TestSuffixes(t *testing.T) {
	for name, want := range map[string]bool{"host.work.ts.net": true, "host.home.internal": true, "host.ts.net": false, "host.example.org": false, "host.work.ts.net.example.org": false, "host.vpn.example.org": true, "host.fakevpn.example.org": false} {
		if allowed(name, []string{"vpn.example.org"}) != want {
			t.Error(name)
		}
	}
}
