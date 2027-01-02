package main

import (
	"errors"
	"fmt"
	"net/netip"
	"strings"

	"local/taildeck/helperdns"
	"local/taildeck/route"
)

// routePlan is the app's RoutePlan payload, one JSON object per line. The app
// has already resolved every conflict between networks.
type routePlan struct {
	Names map[string]struct {
		target
		UniqueShort bool
	}
	NoSearch bool
	// Device addresses and subnet ranges, each with its profile's SOCKS port.
	Direct  map[string]int
	Subnets map[string]int
	// Daemon process IDs by SOCKS port.
	Daemons map[int]int
}

type subnet struct {
	prefix netip.Prefix
	port   int
}
type kind int

const (
	unrouted kind = iota
	byName
	byAddress
	bySubnet
)

// apply replaces the whole table at once, cancels flows whose route changed and
// returns the request that makes the helper match it.
func (r *router) apply(p routePlan) (route.Request, error) {
	var subnets []subnet
	req := route.Request{NoSearch: p.NoSearch, Names: make([]string, 0, len(p.Names))}
	for text, port := range p.Subnets {
		prefix, err := netip.ParsePrefix(text)
		if err != nil {
			return req, errors.New("Invalid subnet route")
		}
		subnets = append(subnets, subnet{prefix, port})
		req.Routes = append(req.Routes, text)
	}
	for ip := range p.Direct {
		req.Routes = append(req.Routes, ip)
	}
	r.Lock()
	defer r.Unlock()
	r.names, r.routes = map[string]string{}, map[string]target{}
	r.direct, r.subnets, r.daemons = p.Direct, subnets, p.Daemons
	for name, entry := range p.Names {
		req.Names = append(req.Names, name)
		key := name + "/" + entry.IP
		ip := r.ids[key]
		if ip == "" {
			n := len(r.ids) + 1
			if n >= 65280 {
				continue
			}
			ip = fmt.Sprintf("198.19.%d.%d", n/256, n%256)
			r.ids[key] = ip
		}
		r.names[strings.ToLower(name)+"."] = ip
		r.routes[ip] = entry.target
		short, suffix, ok := strings.Cut(name, ".")
		if ok && entry.UniqueShort && helperdns.IsPrivateSearchSuffix(suffix) {
			r.names[short+"."+helperdns.FilteredSuffix+"."] = ip
			req.Filtered = true
		}
	}
	for f := range r.flows {
		if t, _ := r.lookup(f.local); t != f.target {
			f.cancel()
		}
	}
	return req, nil
}

// Tailscale and Headscale give devices IPv6 addresses from this range. The Mac
// has no route for them, so they are only ever a name's destination.
var peers6 = netip.MustParsePrefix("fd7a:115c:a1e0::/48")

func isPeer6(s string) bool {
	ip, err := netip.ParseAddr(s)
	return err == nil && peers6.Contains(ip)
}

// Caller holds the lock.
func (r *router) lookup(local string) (target, kind) {
	if t, ok := r.routes[local]; ok {
		return t, byName
	}
	if port, ok := r.direct[local]; ok {
		return target{local, port}, byAddress
	}
	if ip, err := netip.ParseAddr(local); err == nil {
		for _, s := range r.subnets {
			if s.prefix.Contains(ip) {
				return target{local, s.port}, bySubnet
			}
		}
	}
	return target{}, unrouted
}

// admit decides where a new flow goes. Userspace daemons do not bind around the
// Mac's routes, so a daemon that lacks a route, or probes a private endpoint,
// would send its own traffic back here forever.
func (r *router) admit(tcp bool, local string, source, port uint16) (target, bool) {
	r.RLock()
	t, how := r.lookup(local)
	var refuse []int
	switch how {
	case byAddress:
		// Another profile's daemon may legitimately use this device.
		refuse = append(refuse, r.daemons[t.Port])
	case bySubnet:
		for _, pid := range r.daemons {
			refuse = append(refuse, pid)
		}
	}
	r.RUnlock()
	if how == unrouted || !tcp && how != bySubnet && !route.IsPeer(t.IP) && !isPeer6(t.IP) {
		return target{}, false
	}
	for _, pid := range refuse {
		if ownsFlow(pid, tcp, source, port) {
			return target{}, false
		}
	}
	return t, true
}
