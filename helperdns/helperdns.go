//go:build darwin

// Package helperdns installs transient split DNS for exact peer FQDNs via
// SCDynamicStore. Keys are temporary: configd drops them when the session
// closes (Close, or helper process exit/crash).
package helperdns

/*
#cgo LDFLAGS: -framework SystemConfiguration -framework CoreFoundation
#include <stdlib.h>
#include <SystemConfiguration/SystemConfiguration.h>

static SCDynamicStoreRef hd_open(void) {
	return SCDynamicStoreCreate(NULL, CFSTR("taildeck.helperdns"), NULL, NULL);
}

static CFStringRef hd_str(const char *s) {
	return CFStringCreateWithCString(NULL, s, kCFStringEncodingUTF8);
}

// hd_set replaces the temporary DNS key. n == 0 just removes it. Returns 0 on success.
static int hd_set(SCDynamicStoreRef st, const char *key, const char *server, int port, char **names, int n) {
	CFStringRef k = hd_str(key);
	SCDynamicStoreRemoveValue(st, k); // AddTemporaryValue fails if the key already exists
	if (n == 0) { CFRelease(k); return 0; }

	CFMutableArrayRef domains = CFArrayCreateMutable(NULL, n, &kCFTypeArrayCallBacks);
	for (int i = 0; i < n; i++) {
		CFStringRef d = hd_str(names[i]);
		CFArrayAppendValue(domains, d);
		CFRelease(d);
	}
	CFStringRef srv = hd_str(server);
	CFArrayRef servers = CFArrayCreate(NULL, (const void **)&srv, 1, &kCFTypeArrayCallBacks);
	int one = 1;
	CFNumberRef noSearch = CFNumberCreate(NULL, kCFNumberIntType, &one);
	CFNumberRef p = CFNumberCreate(NULL, kCFNumberIntType, &port);

	CFMutableDictionaryRef dict = CFDictionaryCreateMutable(NULL, 0, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
	CFDictionarySetValue(dict, kSCPropNetDNSServerAddresses, servers);
	CFDictionarySetValue(dict, kSCPropNetDNSServerPort, p);
	CFDictionarySetValue(dict, kSCPropNetDNSSupplementalMatchDomains, domains);
	CFDictionarySetValue(dict, CFSTR("SupplementalMatchDomainsNoSearch"), noSearch);

	Boolean ok = SCDynamicStoreAddTemporaryValue(st, k, dict);

	CFRelease(dict); CFRelease(p); CFRelease(noSearch); CFRelease(servers);
	CFRelease(srv); CFRelease(domains); CFRelease(k);
	return ok ? 0 : SCError();
}

static void hd_close(SCDynamicStoreRef st, const char *key) {
	CFStringRef k = hd_str(key);
	SCDynamicStoreRemoveValue(st, k);
	CFRelease(k);
	CFRelease(st);
}
*/
import "C"

import (
	"crypto/rand"
	"errors"
	"fmt"
	"strings"
	"sync"
	"unsafe"
)

const (
	Server = "198.19.255.253"
	Port   = 53
)

type Store struct {
	mu  sync.Mutex
	st  C.SCDynamicStoreRef
	key string
}

// New opens an SCDynamicStore session. Nothing is configured until Set.
func New() (*Store, error) {
	st := C.hd_open()
	if st == 0 {
		return nil, fmt.Errorf("helperdns: SCDynamicStoreCreate: %s", scErr(int(C.SCError())))
	}
	var id [16]byte
	rand.Read(id[:])
	return &Store{st: st, key: fmt.Sprintf("State:/Network/Service/taildeck-%x/DNS", id)}, nil
}

// Set replaces the match domains with exactly names. Empty names removes the config.
func (s *Store) Set(names []string) error {
	clean, err := normalize(names)
	if err != nil {
		return err
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.st == 0 {
		return errors.New("helperdns: store closed")
	}
	cnames := make([]*C.char, len(clean)+1) // +1 so &cnames[0] is valid when empty
	for i, n := range clean {
		cnames[i] = C.CString(n)
		defer C.free(unsafe.Pointer(cnames[i]))
	}
	ckey, csrv := C.CString(s.key), C.CString(Server)
	defer C.free(unsafe.Pointer(ckey))
	defer C.free(unsafe.Pointer(csrv))
	if rc := C.hd_set(s.st, ckey, csrv, C.int(Port), (**C.char)(unsafe.Pointer(&cnames[0])), C.int(len(clean))); rc != 0 {
		return fmt.Errorf("helperdns: set: %s", scErr(int(rc)))
	}
	return nil
}

// Close removes the key and ends the session. Safe to call twice.
func (s *Store) Close() {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.st == 0 {
		return
	}
	ckey := C.CString(s.key)
	defer C.free(unsafe.Pointer(ckey))
	C.hd_close(s.st, ckey)
	s.st = 0
}

// normalize is defense in depth; the caller already validated the names.
func normalize(names []string) ([]string, error) {
	out := make([]string, 0, len(names))
	seen := map[string]bool{}
	for _, n := range names {
		n = strings.ToLower(strings.TrimSuffix(n, "."))
		if !ValidFQDN(n) {
			return nil, fmt.Errorf("helperdns: invalid name %q", n)
		}
		if !seen[n] {
			seen[n] = true
			out = append(out, n)
		}
	}
	return out, nil
}

func ValidFQDN(n string) bool {
	if len(n) == 0 || len(n) > 253 || !strings.Contains(n, ".") {
		return false
	}
	for _, l := range strings.Split(n, ".") {
		if len(l) == 0 || len(l) > 63 || l[0] == '-' || l[len(l)-1] == '-' {
			return false
		}
		for _, c := range l {
			if !(c >= 'a' && c <= 'z' || c >= '0' && c <= '9' || c == '-') {
				return false
			}
		}
	}
	return true
}

func scErr(code int) string {
	return fmt.Sprintf("%s (%d)", C.GoString(C.SCErrorString(C.int(code))), code)
}
