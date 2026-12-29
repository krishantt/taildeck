package route

import (
	"encoding/json"
	"reflect"
	"testing"
)

func TestRoundTrip(t *testing.T) {
	sent := Request{NoSearch: true, Filtered: true, Names: []string{"nas.home.ts.net"},
		Routes: []string{"100.64.0.2", "10.1.11.0/24", "100.64.0.1", "100.64.0.2"}}
	data, err := json.Marshal(sent)
	if err != nil {
		t.Fatal(err)
	}
	got, err := Decode(data)
	sent.Routes = []string{"10.1.11.0/24", "100.64.0.1", "100.64.0.2"}
	if err != nil || !reflect.DeepEqual(got, sent) {
		t.Fatalf("got %+v %v", got, err)
	}
	// Every name can be withheld as a duplicate while a subnet stays usable.
	if _, err := Decode([]byte(`{"names":null,"ips":["10.1.11.0/24"]}`)); err != nil {
		t.Fatal(err)
	}
}

func TestDecodeRejects(t *testing.T) {
	for _, bad := range []string{
		"100.100.100.100", "100.64.0.0", "100.127.255.255", "100.63.255.255", "100.128.0.0", "127.0.0.1", "192.168.1.1",
		"10.0.0.1", "198.19.0.1", "8.8.8.8", "::ffff:100.64.0.1", "0100.64.0.1", "", "not-an-ip",
		"0.0.0.0/0", "0.0.0.0/1", "8.8.8.0/24", "10.0.0.0/7", "10.1.11.5/24", "172.0.0.0/8", "192.0.0.0/8",
		"100.64.0.0/10", "127.0.0.0/8", "169.254.0.0/16", "198.19.0.0/16", "fd00::/8", "::ffff:10.0.0.0/104",
		"10.1.11.0/024", "10.1.11.0/", "-net/24",
	} {
		data, _ := json.Marshal(Request{Names: []string{"nas.home.ts.net"}, Routes: []string{bad}})
		if _, err := Decode(data); err == nil {
			t.Errorf("accepted %q", bad)
		}
	}
	for _, bad := range []string{`[]`, `{}`, `{"names":[]}`, `not-json`} {
		if _, err := Decode([]byte(bad)); err == nil {
			t.Errorf("accepted %s", bad)
		}
	}
	for _, ok := range []string{"10.0.0.0/8", "10.2.0.0/22", "172.16.0.0/12", "192.168.1.5/32"} {
		if !IsSubnet(ok) {
			t.Errorf("rejected %q", ok)
		}
	}
}
