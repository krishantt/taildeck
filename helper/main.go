// Taildeck's root service only owns the transient interface and DNS settings.
package main

import (
	"bufio"
	"encoding/json"
	"errors"
	"fmt"
	"golang.org/x/sys/unix"
	"golang.zx2c4.com/wireguard/tun"
	"local/taildeck/helperdns"
	"log"
	"net"
	"net/netip"
	"os"
	"os/exec"
	"slices"
	"sort"
	"strconv"
	"strings"
	"time"
)

const socket = "/var/run/np.com.krishant.taildeck.helper.sock"

var (
	_, tailscaleNet, _ = net.ParseCIDR("100.64.0.0/10")
)

const magicDNSIP = "100.100.100.100"

type routeRequest struct {
	NoSearch bool     `json:"noSearch"`
	Filtered bool     `json:"filtered"`
	Names    []string `json:"names"`
	IPs      []string `json:"ips,omitempty"`
}

func validatePeerIP(s string) error {
	ip := net.ParseIP(s)
	ip4 := ip.To4()
	if ip4 == nil || ip4.String() != s || !tailscaleNet.Contains(ip4) || s == magicDNSIP || s == "100.64.0.0" || s == "100.127.255.255" {
		return fmt.Errorf("invalid Tailscale peer IP: %q", s)
	}
	return nil
}

// Subnet routes must be canonical private IPv4 ranges, never a default or public route.
func validateSubnet(s string) error {
	p, err := netip.ParsePrefix(s)
	if err == nil && p.Addr().Is4() && p == p.Masked() && p.String() == s {
		for _, private := range []string{"10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16"} {
			if outer := netip.MustParsePrefix(private); p.Bits() >= outer.Bits() && outer.Contains(p.Addr()) {
				return nil
			}
		}
	}
	return fmt.Errorf("invalid subnet route: %q", s)
}

// Drops subnet routes that overlap a network this Mac is attached to.
func withoutLocal(routes []string, local []net.Addr) []string {
	return slices.DeleteFunc(slices.Clone(routes), func(s string) bool {
		p, err := netip.ParsePrefix(s)
		return err == nil && slices.ContainsFunc(local, func(a net.Addr) bool {
			l, err := netip.ParsePrefix(a.String())
			return err == nil && p.Overlaps(l.Masked())
		})
	})
}

type searchPolicy struct{ disabled, filtered bool }

func parseRequest(data []byte) ([]string, []string, searchPolicy, error) {
	trimmed := strings.TrimSpace(string(data))
	if strings.HasPrefix(trimmed, "[") {
		var names []string
		if json.Unmarshal(data, &names) != nil || len(names) == 0 || len(names) > 4096 {
			return nil, nil, searchPolicy{}, errors.New("invalid DNS request")
		}
		return names, nil, searchPolicy{}, nil
	}
	var req routeRequest
	if json.Unmarshal(data, &req) != nil || len(req.Names) == 0 || len(req.Names) > 4096 || len(req.IPs) > 4096 {
		return nil, nil, searchPolicy{}, errors.New("invalid route request")
	}
	seen := map[string]bool{}
	ips := make([]string, 0, len(req.IPs))
	for _, s := range req.IPs {
		validate := validatePeerIP
		if strings.Contains(s, "/") {
			validate = validateSubnet
		}
		if err := validate(s); err != nil {
			return nil, nil, searchPolicy{}, err
		}
		if !seen[s] {
			seen[s] = true
			ips = append(ips, s)
		}
	}
	sort.Strings(ips)
	return req.Names, ips, searchPolicy{req.NoSearch, req.Filtered}, nil
}

func routeKind(route string) string {
	if strings.Contains(route, "/") {
		return "-net"
	}
	return "-host"
}

func syncRoutes(ifname string, installed map[string]bool, desired []string) {
	want := make(map[string]bool, len(desired))
	for _, ip := range desired {
		want[ip] = true
	}
	for ip := range installed {
		if !want[ip] {
			exec.Command("/sbin/route", "-n", "delete", routeKind(ip), ip, "-interface", ifname).Run()
			delete(installed, ip)
		}
	}
	for _, ip := range desired {
		if installed[ip] {
			continue
		}
		if out, err := exec.Command("/sbin/route", "-n", "add", routeKind(ip), ip, "-interface", ifname).CombinedOutput(); err != nil {
			log.Printf("skipping route %s on %s: %v (%s)", ip, ifname, err, strings.TrimSpace(string(out)))
			continue
		}
		installed[ip] = true
	}
}

func allowed(name string, extra []string) bool {
	labels := strings.Split(name, ".")
	if len(labels) < 2 {
		return false
	}
	suffix := strings.Join(labels[1:], ".")
	return strings.HasSuffix(suffix, ".internal") || (len(labels) == 4 && strings.HasSuffix(suffix, ".ts.net")) || slices.Contains(extra, suffix)
}
func authorized(c *net.UnixConn, uid uint32) bool {
	raw, err := c.SyscallConn()
	if err != nil {
		return false
	}
	ok := false
	err = raw.Control(func(fd uintptr) {
		cred, e := unix.GetsockoptXucred(int(fd), unix.SOL_LOCAL, unix.LOCAL_PEERCRED)
		ok = e == nil && cred.Uid == uid
	})
	return err == nil && ok
}
func service(c *net.UnixConn, uid uint32, extra []string) error {
	scan := bufio.NewScanner(c)
	scan.Buffer(nil, 512*1024)
	var device tun.Device
	var ifname string
	var last []string
	installed := map[string]bool{}
	store, e := helperdns.New()
	if e != nil {
		return e
	}
	defer store.Close()
	var lastNoSearch searchPolicy
	defer func() {
		if ifname != "" {
			syncRoutes(ifname, installed, nil)
		}
	}()
	for {
		c.SetDeadline(time.Now().Add(90 * time.Second))
		if !scan.Scan() {
			return scan.Err()
		}
		names, ips, noSearch, err := parseRequest(scan.Bytes())
		if err != nil {
			return err
		}
		approved, err := approvals(approvalPath(uid))
		if err != nil {
			return err
		}
		approved = append(approved, extra...)
		for _, n := range names {
			if !allowed(n, approved) {
				return errors.New("DNS suffix is not approved for this installation")
			}
		}
		fresh := device == nil
		if fresh {
			device, e = tun.CreateTUN("utun", 1500)
			if e != nil {
				return e
			}
			defer device.Close()
			go func() {
				for range device.Events() {
				}
			}()
			ifname, e = device.Name()
			if e != nil {
				return e
			}
			if e = exec.Command("/sbin/ifconfig", ifname, "198.19.255.254", "198.19.255.253", "up").Run(); e != nil {
				return fmt.Errorf("configure interface: %w", e)
			}
			if e = exec.Command("/sbin/route", "-n", "add", "-net", "198.19.0.0/16", "-interface", ifname).Run(); e != nil {
				return fmt.Errorf("route unavailable: %w", e)
			}
		}
		if noSearch != lastNoSearch || !slices.Equal(names, last) {
			if e = store.Set(names, noSearch.disabled, noSearch.filtered); e != nil {
				return e
			}
			last = names
			lastNoSearch = noSearch
		}
		local, err := net.InterfaceAddrs()
		if err != nil {
			return err
		}
		syncRoutes(ifname, installed, withoutLocal(ips, local))
		if fresh {
			_, _, e = c.WriteMsgUnix([]byte{1}, unix.UnixRights(int(device.File().Fd())), nil)
		} else {
			_, e = c.Write([]byte{1})
		}
		if e != nil {
			return e
		}
	}
}
func main() {
	if len(os.Args) == 3 && os.Args[1] == "--validate-suffix" {
		if validateSuffix(os.Args[2]) != nil {
			os.Exit(1)
		}
		return
	}
	if os.Getuid() != 0 || len(os.Args) < 2 {
		log.Fatal("expected launchd service with owner UID")
	}
	if strings.HasPrefix(os.Args[1], "--") {
		if err := manageApproval(os.Args[1:]); err != nil {
			log.Fatal(err)
		}
		return
	}
	uid, e := strconv.ParseUint(os.Args[1], 10, 32)
	if e != nil || uid < 500 {
		log.Fatal("invalid UID")
	}
	unix.Umask(0077)
	if info, e := os.Lstat(socket); e == nil && info.Mode()&os.ModeSocket != 0 {
		os.Remove(socket)
	}
	l, e := net.ListenUnix("unix", &net.UnixAddr{Name: socket, Net: "unix"})
	if e != nil {
		log.Fatal(e)
	}
	if e = os.Chown(socket, int(uid), -1); e != nil {
		log.Fatal(e)
	}
	if e = os.Chmod(socket, 0600); e != nil {
		log.Fatal(e)
	}
	for {
		c, e := l.AcceptUnix()
		if e != nil {
			log.Fatal(e)
		}
		if authorized(c, uint32(uid)) {
			if err := service(c, uint32(uid), os.Args[2:]); err != nil {
				log.Print(err)
				c.SetWriteDeadline(time.Now().Add(time.Second))
				fmt.Fprintf(c, "!%s\n", err)
			}
		}
		c.Close()
	}
}
