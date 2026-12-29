package main

import (
	"bufio"
	"encoding/json"
	"errors"
	"fmt"
	"golang.org/x/sys/unix"
	"net"
	"os"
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
		var plan routePlan
		if json.Unmarshal(scan.Bytes(), &plan) != nil {
			return errors.New("Invalid route data")
		}
		req, e := rt.apply(plan)
		if e != nil {
			return e
		}
		c.SetDeadline(time.Now().Add(8 * time.Second))
		if e = json.NewEncoder(c).Encode(req); e != nil {
			return e
		}
		b, oob := make([]byte, 1), make([]byte, 128)
		_, n, _, _, e := c.ReadMsgUnix(b, oob)
		if e != nil {
			return e
		}
		refused := map[string]string{}
		if b[0] != 1 {
			line, _ := bufio.NewReader(c).ReadString('\n')
			if b[0] != 2 {
				return fmt.Errorf("Routing helper: %s", line)
			}
			if json.Unmarshal([]byte(line), &refused) != nil {
				return errors.New("Invalid helper reply")
			}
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
		}
		// One line per applied plan tells the app routing works and what the Mac refused.
		if e = json.NewEncoder(os.Stdout).Encode(refused); e != nil {
			return e
		}
	}
	return scan.Err()
}
