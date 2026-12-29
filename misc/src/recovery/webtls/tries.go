package webtls

import (
	"net"
	"net/http"
	"net/netip"
	"sync"
	"time"
)

const (
	// maxChecks is how many passwords are compared at a time, from all
	// clients together: the comparing is what costs.
	maxChecks = 4
	// slotWait is how long an attempt waits for its turn.
	slotWait = 10 * time.Second
)

// Tries is what sign-ins go through. A client has one attempt at a time, and
// the wait after a wrong password is its own: whoever guesses keeps nobody
// else out. The zero value is ready.
type Tries struct {
	mu    sync.Mutex
	at    map[netip.Prefix]bool
	slots chan struct{}
}

// Check runs check for r's client, and waits slow when it says no. busy is
// true, and nothing checked, when an attempt of this client is not over yet
// or there are too many of others: http.StatusTooManyRequests.
func (t *Tries) Check(r *http.Request, slow time.Duration, check func() bool) (ok, busy bool) {
	who := client(r.RemoteAddr)
	t.mu.Lock()
	if t.at == nil {
		t.at, t.slots = map[netip.Prefix]bool{}, make(chan struct{}, maxChecks)
	}
	if t.at[who] {
		t.mu.Unlock()
		return false, true
	}
	t.at[who] = true
	t.mu.Unlock()
	defer func() {
		t.mu.Lock()
		delete(t.at, who)
		t.mu.Unlock()
	}()

	timer := time.NewTimer(slotWait)
	defer timer.Stop()
	select {
	case t.slots <- struct{}{}:
	case <-timer.C:
		return false, true
	case <-r.Context().Done():
		return false, true
	}
	func() {
		defer func() { <-t.slots }()
		ok = check()
	}()
	if !ok {
		// Also when the client has hung up: it would not wait otherwise.
		time.Sleep(slow)
	}
	return ok, false
}

// client is the address an attempt counts for. With IPv6 it is the network:
// one computer has as many addresses there as it likes.
func client(remote string) netip.Prefix {
	host, _, err := net.SplitHostPort(remote)
	if err != nil {
		host = remote
	}
	ip, err := netip.ParseAddr(host)
	if err != nil {
		return netip.Prefix{}
	}
	ip = ip.Unmap().WithZone("")
	bits := 32
	if ip.Is6() {
		bits = 64
	}
	p, _ := ip.Prefix(bits)
	return p
}
