package main

import (
	"bufio"
	"encoding/json"
	"errors"
	"fmt"
	"golang.org/x/sys/unix"
	"local/taildeck/helperdns"
	"local/taildeck/route"
	"net"
	"net/netip"
	"os"
	"sort"
	"strings"
	"time"
)

// routePlan is the app's RoutePlan payload, one JSON object per line.
type routePlan struct {
	Names map[string]struct {
		target
		UniqueShort bool
	}
	NoSearch bool
	Subnets  map[string]int
	Daemons  []int
	Reserved []string
}

func (p routePlan) tables() (map[string]target, map[string]string, []subnet, error) {
	names, aliases := make(map[string]target, len(p.Names)), map[string]string{}
	for name, entry := range p.Names {
		names[name] = entry.target
		short, suffix, ok := strings.Cut(name, ".")
		if ok && entry.UniqueShort && helperdns.IsPrivateSearchSuffix(suffix) {
			aliases[short+"."+helperdns.FilteredSuffix] = name
		}
	}
	var subnets []subnet
	for text, port := range p.Subnets {
		prefix, err := netip.ParsePrefix(text)
		if err != nil {
			return nil, nil, nil, errors.New("Invalid subnet route")
		}
		subnets = append(subnets, subnet{prefix, port})
	}
	return names, aliases, subnets, nil
}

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
		var plan routePlan
		if json.Unmarshal(scan.Bytes(), &plan) != nil {
			return errors.New("Invalid route data")
		}
		m, aliases, subnets, err := plan.tables()
		if err != nil {
			return err
		}
		names := make([]string, 0, len(m))
		for k := range m {
			names = append(names, k)
		}
		sort.Strings(names)
		rt.setSubnets(subnets, plan.Daemons)
		rt.setReserved(plan.Reserved)
		rt.updateWithAliases(m, aliases)
		c.SetDeadline(time.Now().Add(8 * time.Second))
		routes := rt.directIPs()
		for prefix := range plan.Subnets {
			routes = append(routes, prefix)
		}
		req := route.Request{NoSearch: plan.NoSearch, Filtered: len(aliases) > 0, Names: names, Routes: routes}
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
						cur.in <- pkt[4:n]
					}
				}
			}()
			go func() {
				pkt := make([]byte, 1504)
				pkt[3] = unix.AF_INET
				for {
					n := copy(pkt[4:], <-cur.out)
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
