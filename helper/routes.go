package main

import (
	"fmt"
	"log"
	"net"
	"net/netip"
	"os/exec"
	"slices"
	"strings"
)

// Reasons shown in the app for a route the Mac would not take.
const (
	overlapsLocal = "Overlaps your local network"
	occupied      = "Another VPN or route already covers this"
)

// system changes the Mac's routing table.
type system interface {
	add(route string) error
	remove(route string)
}

// routeTable owns the routes installed for one session.
type routeTable struct {
	system
	installed map[string]bool
}

// sync makes the installed routes match wanted and returns a reason for each one refused.
// Refused routes are tried again on the next call.
func (t *routeTable) sync(wanted []string, local []net.Addr) map[string]string {
	refused := map[string]string{}
	for _, route := range wanted {
		if overlaps(route, local) {
			refused[route] = overlapsLocal
		}
	}
	for route := range t.installed {
		if refused[route] != "" || !slices.Contains(wanted, route) {
			t.remove(route)
			delete(t.installed, route)
		}
	}
	for _, route := range wanted {
		if refused[route] != "" || t.installed[route] {
			continue
		}
		if err := t.add(route); err != nil {
			log.Printf("skipping route %s: %v", route, err)
			refused[route] = occupied
			continue
		}
		t.installed[route] = true
	}
	return refused
}

// Only subnet routes can overlap a network this Mac is attached to.
func overlaps(route string, local []net.Addr) bool {
	p, err := netip.ParsePrefix(route)
	return err == nil && p.Bits() > 1 && slices.ContainsFunc(local, func(a net.Addr) bool {
		l, err := netip.ParsePrefix(a.String())
		return err == nil && p.Overlaps(l.Masked())
	})
}

type macRoutes struct{ ifname string }

func (m macRoutes) run(action, route string) ([]byte, error) {
	kind := "-host"
	if strings.Contains(route, "/") {
		kind = "-net"
	}
	return exec.Command("/sbin/route", "-n", action, kind, route, "-interface", m.ifname).CombinedOutput()
}
func (m macRoutes) add(route string) error {
	out, err := m.run("add", route)
	// route(8) can exit 0 when the route already exists.
	if err != nil || strings.Contains(string(out), "File exists") {
		return fmt.Errorf("%v (%s)", err, strings.TrimSpace(string(out)))
	}
	return nil
}
func (m macRoutes) remove(route string) { m.run("delete", route) }
