//go:build darwin

// Package helperdns installs transient split DNS for exact peer FQDNs (and
// search suffixes for short MagicDNS names) via SCDynamicStore. Keys are
// temporary: configd drops them when the session closes (Close, or helper
// process exit/crash).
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

// hd_set replaces the temporary DNS keys. n == 0 just removes them.
// Exact peer FQDNs go in key with SupplementalMatchDomainsNoSearch=1.
// Private MagicDNS suffixes go in searchKey without NoSearch so macOS adds
// them to resolver search domains for short-name lookups (e.g. `razako`).
// Returns 0 on success.
static int hd_set(SCDynamicStoreRef st, const char *key, const char *searchKey, const char *server, int port, char **names, int n, char **search, int nsearch) {
	CFStringRef k = hd_str(key);
	CFStringRef sk = hd_str(searchKey);
	SCDynamicStoreRemoveValue(st, k); // AddTemporaryValue fails if the key already exists
	SCDynamicStoreRemoveValue(st, sk);
	if (n == 0) { CFRelease(sk); CFRelease(k); return 0; }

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
	int rc = ok ? 0 : SCError();

	if (rc == 0 && nsearch > 0) {
		CFMutableArrayRef searchDomains = CFArrayCreateMutable(NULL, nsearch, &kCFTypeArrayCallBacks);
		for (int i = 0; i < nsearch; i++) {
			CFStringRef s = hd_str(search[i]);
			CFArrayAppendValue(searchDomains, s);
			CFRelease(s);
		}
		CFMutableDictionaryRef sdict = CFDictionaryCreateMutable(NULL, 0, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
		CFDictionarySetValue(sdict, kSCPropNetDNSServerAddresses, servers);
		CFDictionarySetValue(sdict, kSCPropNetDNSServerPort, p);
		CFDictionarySetValue(sdict, kSCPropNetDNSSupplementalMatchDomains, searchDomains);
		if (!SCDynamicStoreAddTemporaryValue(st, sk, sdict)) {
			rc = SCError();
		}
		CFRelease(sdict);
		CFRelease(searchDomains);
	}

	CFRelease(dict); CFRelease(p); CFRelease(noSearch); CFRelease(servers);
	CFRelease(srv); CFRelease(domains); CFRelease(sk); CFRelease(k);
	return rc;
}

static void hd_close(SCDynamicStoreRef st, const char *key, const char *searchKey) {
	CFStringRef k = hd_str(key);
	CFStringRef sk = hd_str(searchKey);
	SCDynamicStoreRemoveValue(st, k);
	SCDynamicStoreRemoveValue(st, sk);
	CFRelease(sk);
	CFRelease(k);
	CFRelease(st);
}
*/
import "C"

import (
	"crypto/rand"
	"errors"
	"fmt"
	"sort"
	"strings"
	"sync"
	"unsafe"
)

const (
	Server = "198.19.255.253"
	Port   = 53
)

type Store struct {
	mu        sync.Mutex
	st        C.SCDynamicStoreRef
	key       string
	searchKey string
}

// New opens an SCDynamicStore session. Nothing is configured until Set.
func New() (*Store, error) {
	st := C.hd_open()
	if st == 0 {
		return nil, fmt.Errorf("helperdns: SCDynamicStoreCreate: %s", scErr(int(C.SCError())))
	}
	var id [16]byte
	rand.Read(id[:])
	return &Store{
		st:        st,
		key:       fmt.Sprintf("State:/Network/Service/taildeck-%x/DNS", id),
		searchKey: fmt.Sprintf("State:/Network/Service/taildeck-%x-search/DNS", id),
	}, nil
}

const FilteredSuffix = "taildeck.invalid"

// Set replaces the match domains with exactly names. Empty names removes the config.
func (s *Store) Set(names []string, noSearch, filtered bool) error {
	clean, err := normalize(names)
	if err != nil {
		return err
	}
	var search []string
	if filtered {
		search = []string{FilteredSuffix}
	} else if !noSearch {
		search = deriveSuffixes(clean)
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
	csearch := make([]*C.char, len(search)+1) // +1 so &csearch[0] is valid when empty
	for i, suf := range search {
		csearch[i] = C.CString(suf)
		defer C.free(unsafe.Pointer(csearch[i]))
	}
	ckey, cskey, csrv := C.CString(s.key), C.CString(s.searchKey), C.CString(Server)
	defer C.free(unsafe.Pointer(ckey))
	defer C.free(unsafe.Pointer(cskey))
	defer C.free(unsafe.Pointer(csrv))
	if rc := C.hd_set(s.st, ckey, cskey, csrv, C.int(Port), (**C.char)(unsafe.Pointer(&cnames[0])), C.int(len(clean)), (**C.char)(unsafe.Pointer(&csearch[0])), C.int(len(search))); rc != 0 {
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
	ckey, cskey := C.CString(s.key), C.CString(s.searchKey)
	defer C.free(unsafe.Pointer(ckey))
	defer C.free(unsafe.Pointer(cskey))
	C.hd_close(s.st, ckey, cskey)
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

// IsPrivateSearchSuffix returns true only for namespaces that won't shadow
// unrelated public hosts when added as a supplemental search domain.
func IsPrivateSearchSuffix(s string) bool {
	if s == "" || s == "local" || s == "localhost" || strings.HasSuffix(s, ".local") {
		return false
	}
	return (strings.HasSuffix(s, ".ts.net") && strings.Count(s, ".") == 2) ||
		strings.HasSuffix(s, ".internal") ||
		s == "home.arpa" || strings.HasSuffix(s, ".home.arpa") ||
		!strings.Contains(s, ".")
}

func deriveSuffixes(names []string) []string {
	seen := map[string]bool{}
	out := make([]string, 0)
	for _, n := range names {
		if _, suf, ok := strings.Cut(n, "."); ok && IsPrivateSearchSuffix(suf) && !seen[suf] {
			seen[suf] = true
			out = append(out, suf)
		}
	}
	sort.Strings(out)
	return out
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
