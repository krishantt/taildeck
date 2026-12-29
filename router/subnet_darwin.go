package main

/*
#include <libproc.h>
#include <arpa/inet.h>
#include <stdlib.h>

// Reports whether pid holds an IPv4-capable socket with this protocol and local
// port that is unconnected or connected to the given remote port.
static int td_owns(int pid, int tcp, int lport, int rport) {
	int size = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, NULL, 0);
	if (size <= 0) return 0;
	struct proc_fdinfo *fds = malloc(size);
	if (!fds) return 1;
	int n = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, fds, size) / (int)sizeof(*fds);
	int found = 0;
	for (int i = 0; i < n && !found; i++) {
		if (fds[i].proc_fdtype != PROX_FDTYPE_SOCKET) continue;
		struct socket_fdinfo s;
		if (proc_pidfdinfo(pid, fds[i].proc_fd, PROC_PIDFDSOCKETINFO, &s, sizeof(s)) < (int)sizeof(s)) continue;
		if (s.psi.soi_kind != (tcp ? SOCKINFO_TCP : SOCKINFO_IN)) continue;
		struct in_sockinfo *in = tcp ? &s.psi.soi_proto.pri_tcp.tcpsi_ini : &s.psi.soi_proto.pri_in;
		int remote = ntohs(in->insi_fport);
		found = ntohs(in->insi_lport) == lport && (remote == 0 || remote == rport);
	}
	free(fds);
	return found;
}
*/
import "C"

import "net/netip"

type subnet struct {
	prefix netip.Prefix
	port   int
}

func (r *router) setSubnets(subnets []subnet, daemons []int) {
	r.Lock()
	defer r.Unlock()
	r.subnets, r.daemons = subnets, daemons
}

func (r *router) setReserved(ips []string) {
	r.Lock()
	defer r.Unlock()
	r.reserved = ips
}

// Caller holds the routing table lock. The app withholds ranges that overlap
// between profiles, so any match names the right profile.
func (r *router) lookupSubnet(local string) (target, bool) {
	ip, err := netip.ParseAddr(local)
	if err != nil {
		return target{}, false
	}
	for _, s := range r.subnets {
		if s.prefix.Contains(ip) {
			return target{local, s.port}, true
		}
	}
	return target{}, false
}

func isSubnetIP(local string) bool {
	ip, err := netip.ParseAddr(local)
	return err == nil && ip.Is4() && ip.IsPrivate()
}

// Userspace daemons do not bind around our routes. A daemon dialing or probing
// an address inside an accepted subnet would loop back through this router.
func (r *router) fromDaemon(tcp bool, local, remote uint16) bool {
	r.RLock()
	daemons := r.daemons
	r.RUnlock()
	proto := C.int(0)
	if tcp {
		proto = 1
	}
	for _, pid := range daemons {
		if C.td_owns(C.int(pid), proto, C.int(local), C.int(remote)) != 0 {
			return true
		}
	}
	return false
}
