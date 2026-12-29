package main

import (
	"bufio"
	"encoding/json"
	"errors"
	"fmt"
	"golang.org/x/sys/unix"
	"local/taildeck/helperdns"
	"net"
	"net/netip"
	"os"
	"sort"
	"strings"
	"time"
)

func runClient() error {
	c, e := net.DialUnix("unix", nil, &net.UnixAddr{Name: "/var/run/np.com.krishant.taildeck.helper.sock", Net: "unix"})
	if e != nil {
		return errors.New("Routing helper unavailable. Install the Taildeck helper.")
	}
	defer c.Close()
	raw, e := c.SyscallConn()
	if e != nil {
		return e
	}
	root := false
	if raw.Control(func(fd uintptr) {
		cred, err := unix.GetsockoptXucred(int(fd), unix.SOL_LOCAL, unix.LOCAL_PEERCRED)
		root = err == nil && cred.Uid == 0
	}) != nil || !root {
		return errors.New("Unexpected routing helper identity")
	}
	if !start() {
		return errors.New("Network stack unavailable")
	}
	scan := bufio.NewScanner(os.Stdin)
	scan.Buffer(nil, 1024*1024)
	first := true
	for scan.Scan() {
		var entries map[string]struct {
			target
			NoSearch    bool
			UniqueShort bool
			Routes      []string
			Pids        []int
		}
		if json.Unmarshal(scan.Bytes(), &entries) != nil {
			return errors.New("Invalid route data")
		}
		m := make(map[string]target, len(entries))
		noSearch := false
		aliases := map[string]string{}
		var subnets []subnet
		var routes []string
		var daemons []int
		for name, entry := range entries {
			m[name] = entry.target
			short, suffix, ok := strings.Cut(name, ".")
			if ok && entry.UniqueShort && helperdns.IsPrivateSearchSuffix(suffix) {
				aliases[short+"."+helperdns.FilteredSuffix] = name
			}
			noSearch = noSearch || entry.NoSearch
			for _, route := range entry.Routes {
				prefix, err := netip.ParsePrefix(route)
				if err != nil {
					return errors.New("Invalid subnet route")
				}
				subnets = append(subnets, subnet{prefix, entry.Port})
				routes = append(routes, route)
				daemons = entry.Pids
			}
		}
		names := make([]string, 0, len(m))
		for k := range m {
			names = append(names, k)
		}
		sort.Strings(names)
		rt.setSubnets(subnets, daemons)
		rt.updateWithAliases(m, aliases)
		c.SetDeadline(time.Now().Add(8 * time.Second))
		req := struct {
			NoSearch bool     `json:"noSearch,omitempty"`
			Filtered bool     `json:"filtered,omitempty"`
			Names    []string `json:"names"`
			IPs      []string `json:"ips,omitempty"`
		}{NoSearch: noSearch, Filtered: len(aliases) > 0, Names: names, IPs: append(rt.directIPs(), routes...)}
		if e = json.NewEncoder(c).Encode(req); e != nil {
			return e
		}
		b, oob := make([]byte, 1), make([]byte, 128)
		_, n, _, _, e := c.ReadMsgUnix(b, oob)
		if e != nil {
			return e
		}
		if b[0] != 1 {
			msg, _ := bufio.NewReader(c).ReadString('\n')
			return fmt.Errorf("Routing helper: %s", msg)
		}
		if first {
			msgs, e := unix.ParseSocketControlMessage(oob[:n])
			if e != nil || len(msgs) != 1 {
				return errors.New("Missing tunnel descriptor")
			}
			fds, e := unix.ParseUnixRights(&msgs[0])
			if e != nil || len(fds) != 1 {
				return errors.New("Invalid tunnel descriptor")
			}
			f := os.NewFile(uintptr(fds[0]), "utun")
			defer f.Close()
			go func() {
				for {
					pkt := make([]byte, 1504)
					n, err := f.Read(pkt)
					if err != nil {
						os.Exit(1)
					}
					if n > 4 && pkt[3] == unix.AF_INET {
						input(pkt[4:n])
					}
				}
			}()
			go func() {
				pkt := make([]byte, 1504)
				pkt[3] = unix.AF_INET
				for {
					n := read(pkt[4:])
					if n == 0 {
						return
					}
					if _, err := f.Write(pkt[:4+n]); err != nil {
						os.Exit(1)
					}
				}
			}()
			first = false
			fmt.Println("ready")
		}
	}
	return scan.Err()
}
