package main

import (
	"errors"
	"net"
	"reflect"
	"testing"
)

type fakeRoutes struct {
	table map[string]string // route to owner
	fail  bool
}

func (f *fakeRoutes) add(r string) error {
	if f.fail || f.table[r] != "" {
		return errors.New("File exists")
	}
	f.table[r] = "us"
	return nil
}
func (f *fakeRoutes) remove(r string) { delete(f.table, r) }

func TestRouteTable(t *testing.T) {
	mac := &fakeRoutes{table: map[string]string{"10.1.11.0/24": "other VPN"}}
	rt := routeTable{mac, map[string]bool{}}
	check := func(step string, got, refused, table map[string]string) {
		t.Helper()
		if !reflect.DeepEqual(got, refused) || !reflect.DeepEqual(mac.table, table) {
			t.Fatalf("%s: refused %v, table %v", step, got, mac.table)
		}
	}
	none := map[string]string{}
	wanted := []string{"10.1.11.0/24", "100.64.0.1"}
	check("occupied", rt.sync(wanted, nil), map[string]string{"10.1.11.0/24": occupied},
		map[string]string{"10.1.11.0/24": "other VPN", "100.64.0.1": "us"})
	check("withdraw leaves the other VPN alone", rt.sync(nil, nil), none, map[string]string{"10.1.11.0/24": "other VPN"})

	delete(mac.table, "10.1.11.0/24")
	check("retry", rt.sync(wanted, nil), none, map[string]string{"10.1.11.0/24": "us", "100.64.0.1": "us"})
	mac.fail = true
	check("installed routes are not added again", rt.sync(wanted, nil), none, map[string]string{"10.1.11.0/24": "us", "100.64.0.1": "us"})
	mac.fail = false

	lan := []net.Addr{&net.IPNet{IP: net.IPv4(10, 1, 11, 20), Mask: net.CIDRMask(24, 32)}, &net.IPNet{IP: net.ParseIP("fe80::1"), Mask: net.CIDRMask(64, 128)}}
	check("joined an overlapping network", rt.sync(wanted, lan), map[string]string{"10.1.11.0/24": overlapsLocal}, map[string]string{"100.64.0.1": "us"})
	check("left it", rt.sync(wanted, nil), none, map[string]string{"10.1.11.0/24": "us", "100.64.0.1": "us"})
	check("close", rt.sync(nil, nil), none, none)
}

func TestOverlaps(t *testing.T) {
	lan := []net.Addr{&net.IPNet{IP: net.IPv4(10, 1, 11, 20), Mask: net.CIDRMask(24, 32)}}
	for route, want := range map[string]bool{"10.1.0.0/16": true, "10.1.11.0/25": true, "10.2.0.0/22": false, "100.64.0.1": false} {
		if overlaps(route, lan) != want {
			t.Error(route)
		}
	}
}
