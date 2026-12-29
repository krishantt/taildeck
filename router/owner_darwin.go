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

// ownsFlow reports whether a process opened the flow from this local port.
func ownsFlow(pid int, tcp bool, local, remote uint16) bool {
	proto := C.int(0)
	if tcp {
		proto = 1
	}
	return pid > 0 && C.td_owns(C.int(pid), proto, C.int(local), C.int(remote)) != 0
}
