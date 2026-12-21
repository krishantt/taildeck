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
	"os"
	"os/exec"
	"slices"
	"strconv"
	"strings"
	"time"
)

const socket = "/var/run/local.taildeck.helper.sock"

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
	var last []string
	store, e := helperdns.New()
	if e != nil {
		return e
	}
	defer store.Close()
	for {
		c.SetDeadline(time.Now().Add(90 * time.Second))
		if !scan.Scan() {
			return scan.Err()
		}
		var names []string
		if json.Unmarshal(scan.Bytes(), &names) != nil || len(names) == 0 || len(names) > 4096 {
			return errors.New("invalid DNS request")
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
			name, e := device.Name()
			if e != nil {
				return e
			}
			if e = exec.Command("/sbin/ifconfig", name, "198.19.255.254", "198.19.255.253", "up").Run(); e != nil {
				return fmt.Errorf("configure interface: %w", e)
			}
			if e = exec.Command("/sbin/route", "-n", "add", "-net", "198.19.0.0/16", "-interface", name).Run(); e != nil {
				return fmt.Errorf("route unavailable: %w", e)
			}
		}
		if !slices.Equal(names, last) {
			if e = store.Set(names); e != nil {
				return e
			}
			last = names
		}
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
