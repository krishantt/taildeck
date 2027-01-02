// Package route defines the request the router sends to the privileged helper.
// The helper decodes with Decode, so every rule here is enforced as root.
package route

import (
	"encoding/json"
	"errors"
	"fmt"
	"net/netip"
	"slices"
)

const limit = 4096

type Request struct {
	NoSearch bool     `json:"noSearch,omitempty"`
	Filtered bool     `json:"filtered,omitempty"`
	Names    []string `json:"names"`
	// Peer addresses and subnet ranges.
	Routes []string `json:"ips,omitempty"`
}

var (
	peers   = netip.MustParsePrefix("100.64.0.0/10")
	private = []netip.Prefix{
		netip.MustParsePrefix("10.0.0.0/8"),
		netip.MustParsePrefix("172.16.0.0/12"),
		netip.MustParsePrefix("192.168.0.0/16"),
	}
)

// Decode returns a request that is safe to act on, with sorted unique routes.
func Decode(data []byte) (Request, error) {
	var r Request
	if json.Unmarshal(data, &r) != nil || len(r.Names)+len(r.Routes) == 0 || len(r.Names) > limit || len(r.Routes) > limit {
		return Request{}, errors.New("invalid route request")
	}
	for _, s := range r.Routes {
		if !IsPeer(s) && !IsSubnet(s) && !IsInternet(s) {
			return Request{}, fmt.Errorf("invalid route: %q", s)
		}
	}
	slices.Sort(r.Routes)
	r.Routes = slices.Compact(r.Routes)
	return r, nil
}

// IsInternet reports whether s is one half of the IPv4 internet. Two halves take
// precedence over the default route without replacing it.
func IsInternet(s string) bool { return s == "0.0.0.0/1" || s == "128.0.0.0/1" }

// IsPeer reports whether s is a canonical Tailscale device address.
func IsPeer(s string) bool {
	ip, err := netip.ParseAddr(s)
	return err == nil && ip.String() == s && peers.Contains(ip) &&
		s != "100.100.100.100" && s != "100.64.0.0" && s != "100.127.255.255"
}

// IsSubnet reports whether s is a canonical private IPv4 range, never a default or public route.
func IsSubnet(s string) bool {
	p, err := netip.ParsePrefix(s)
	return err == nil && p == p.Masked() && p.String() == s && slices.ContainsFunc(private, func(outer netip.Prefix) bool {
		return p.Bits() >= outer.Bits() && outer.Contains(p.Addr())
	})
}
