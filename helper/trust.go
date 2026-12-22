package main

import (
	"encoding/json"
	"errors"
	"fmt"
	"net"
	"os"
	"path/filepath"
	"slices"
	"strconv"
	"strings"

	"golang.org/x/net/publicsuffix"
	"local/taildeck/helperdns"
)

// Only the root-owned installed helper writes this per-user list. The normal
// socket protocol accepts hostnames, never changes to the list.
func approvalPath(uid uint32) string {
	return fmt.Sprintf("/var/db/np.com.krishant.taildeck.dns-%d.json", uid)
}
func approvals(path string) ([]string, error) {
	data, err := os.ReadFile(path)
	if errors.Is(err, os.ErrNotExist) {
		return nil, nil
	}
	if err != nil {
		return nil, err
	}
	var list []string
	err = json.Unmarshal(data, &list)
	return list, err
}
func validateSuffix(s string) error {
	if !helperdns.ValidFQDN("x."+s) || s == "localhost" || s == "local" || s == "arpa" || strings.HasSuffix(s, ".local") || net.ParseIP(s) != nil || strings.HasSuffix(s, ".arpa") && s != "home.arpa" && !strings.HasSuffix(s, ".home.arpa") {
		return errors.New("invalid DNS suffix")
	}
	if suffix, icann := publicsuffix.PublicSuffix(s); suffix == s && s != "home.arpa" && (icann || strings.Contains(s, ".")) {
		return errors.New("cannot approve an entire public suffix")
	}
	return nil
}
func changeApproval(path, action, s string) error {
	if err := validateSuffix(s); err != nil {
		return err
	}
	list, err := approvals(path)
	if err != nil {
		return err
	}
	switch action {
	case "--approve":
		if !slices.Contains(list, s) {
			list = append(list, s)
		}
	case "--revoke":
		list = slices.DeleteFunc(list, func(x string) bool { return x == s })
	default:
		return errors.New("unknown DNS action")
	}
	data, err := json.Marshal(list)
	if err != nil {
		return err
	}
	f, err := os.CreateTemp(filepath.Dir(path), ".taildeck-dns-*")
	if err != nil {
		return err
	}
	defer os.Remove(f.Name())
	if _, err = f.Write(data); err == nil {
		err = f.Chmod(0644)
	}
	if closeErr := f.Close(); err == nil {
		err = closeErr
	}
	if err != nil {
		return err
	}
	return os.Rename(f.Name(), path)
}
func manageApproval(args []string) error {
	if len(args) != 3 {
		return errors.New("expected action, user ID and suffix")
	}
	uid, e := strconv.ParseUint(args[1], 10, 32)
	if e != nil || uid < 500 {
		return errors.New("invalid user ID")
	}
	return changeApproval(approvalPath(uint32(uid)), args[0], args[2])
}
