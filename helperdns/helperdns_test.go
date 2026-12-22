//go:build darwin

package helperdns

import (
	"reflect"
	"testing"
)

// No live config: only pure validation is exercised; New/Set need root and touch configd.
func TestNormalize(t *testing.T) {
	got, err := normalize([]string{"Peer.Tail.ts.net.", "peer.tail.ts.net", "b.example"})
	if err != nil || !reflect.DeepEqual(got, []string{"peer.tail.ts.net", "b.example"}) {
		t.Fatalf("got %v %v", got, err)
	}
	for _, bad := range []string{"", "nodot", "a..b", "-a.b", "a_b.c", "a.b\x00", "a b.c", "*.a.b"} {
		if _, err := normalize([]string{bad}); err == nil {
			t.Errorf("accepted %q", bad)
		}
	}
}

func TestDeriveSuffixes(t *testing.T) {
	got := deriveSuffixes([]string{
		"nas.work.internal",
		"box.home.ts.net",
		"api.work.internal",
		"razako.home.ts.net",
		"git.vpn.example.org", // public-looking custom domain must not shadow non-peer subdomains
		"cam.home.arpa",
		"tv.lan",
	})
	want := []string{"home.arpa", "home.ts.net", "lan", "work.internal"}
	if !reflect.DeepEqual(got, want) {
		t.Fatalf("got %v, want %v", got, want)
	}
	if len(deriveSuffixes(nil)) != 0 {
		t.Fatal("expected empty suffixes")
	}
}
