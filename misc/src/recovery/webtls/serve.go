package webtls

import (
	"context"
	"crypto/tls"
	"io"
	"log"
	"net"
	"net/http"
	"net/netip"
	"net/url"
	"regexp"
	"strconv"
	"strings"
	"sync"
	"time"
)

// firstByte is how long a client has to say what it speaks. Browsers open
// connections ahead and leave them silent; those are opened anew.
var firstByte = 10 * time.Second

// idle is how long a connection stays open with nothing asked on it.
var idle = 2 * time.Minute

// Serve answers on ln until it fails: page over HTTPS, and the same port
// tells plain HTTP to come back with HTTPS. Which one a client speaks is in
// its first byte.
func Serve(ln net.Listener, k *Keeper, page http.Handler, g *Gate) error {
	conf := &tls.Config{
		MinVersion:     tls.VersionTLS12,
		GetCertificate: k.Get,
		// The terminal and the build's lines are WebSockets, which take
		// the connection over: not with HTTP/2.
		NextProtos: []string{"http/1.1"},
	}
	secure, plain := newQueue(ln.Addr()), newQueue(ln.Addr())
	defer secure.Close()
	defer plain.Close()

	quiet := log.New(io.Discard, "", 0)
	front := &http.Server{
		Handler: pageOrLocal(page, g),
		// Generous: a build streams for minutes, and the browser is on
		// the same LAN.
		ReadHeaderTimeout: 20 * time.Second,
		IdleTimeout:       idle,
		// A browser that does not know the certificate yet ends the
		// handshake with an error, every time.
		ErrorLog: quiet,
	}
	back := &http.Server{
		Handler:        plainHTTP(g),
		ReadTimeout:    10 * time.Second,
		WriteTimeout:   10 * time.Second,
		MaxHeaderBytes: 16 << 10,
		ErrorLog:       quiet,
	}
	back.SetKeepAlivesEnabled(false)
	go front.Serve(secure)
	go back.Serve(plain)

	wait := 5 * time.Millisecond
	for {
		c, err := ln.Accept()
		if err != nil {
			// Out of file descriptors, a client gone again: as net/http.
			if ne, ok := err.(net.Error); ok && ne.Temporary() { //nolint:staticcheck
				time.Sleep(wait)
				wait = min(2*wait, time.Second)
				continue
			}
			return err
		}
		wait = 5 * time.Millisecond
		go sort(c, conf, secure, plain)
	}
}

// sort reads a connection's first byte and hands it on.
func sort(c net.Conn, conf *tls.Config, secure, plain *queue) {
	c.SetReadDeadline(time.Now().Add(firstByte))
	var b [1]byte
	if _, err := io.ReadFull(c, b[:]); err != nil {
		c.Close()
		return
	}
	c.SetReadDeadline(time.Time{})
	pc := &peeked{Conn: c, first: b[0], has: true}
	switch {
	case b[0] == 0x16: // a TLS handshake
		secure.put(tls.Server(pc, conf))
	case b[0] < 'A' || b[0] > 'Z': // no HTTP method
		c.Close()
	case loopback(c):
		secure.put(pc)
	default:
		plain.put(pc)
	}
}

// peeked is a connection whose first byte has been read.
type peeked struct {
	net.Conn
	first byte
	has   bool
}

func (p *peeked) Read(b []byte) (int, error) {
	if p.has && len(b) > 0 {
		b[0], p.has = p.first, false
		return 1, nil
	}
	return p.Conn.Read(b)
}

// queue is a net.Listener of the connections put into it.
type queue struct {
	addr net.Addr
	c    chan net.Conn
	done chan struct{}
	once sync.Once
}

func newQueue(a net.Addr) *queue {
	return &queue{addr: a, c: make(chan net.Conn), done: make(chan struct{})}
}

func (q *queue) put(c net.Conn) {
	select {
	case q.c <- c:
	case <-q.done:
		c.Close()
	}
}

func (q *queue) Accept() (net.Conn, error) {
	select {
	case c := <-q.c:
		return c, nil
	case <-q.done:
		return nil, net.ErrClosed
	}
}

func (q *queue) Addr() net.Addr { return q.addr }

func (q *queue) Close() error {
	q.once.Do(func() { close(q.done) })
	return nil
}

// loopback is whether both ends are this computer: nothing of it is on a
// wire.
func loopback(c net.Conn) bool {
	from, to := addrIP(c.RemoteAddr()), addrIP(c.LocalAddr())
	return from != nil && to != nil && from.IsLoopback() && to.IsLoopback()
}

// pageOrLocal is the page over HTTPS. Without it, from this computer itself,
// only the API answers: the program on the screen asks there, and Arc
// Control, which builds with the loader's own program inside DSM.
func pageOrLocal(page http.Handler, g *Gate) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.TLS == nil {
			host, _, _ := splitHost(r.Host)
			own := host == "127.0.0.1" || host == "[::1]" || host == "localhost"
			if !own || !(strings.HasPrefix(r.URL.Path, "/api/") || strings.HasPrefix(r.URL.Path, "/local/")) {
				redirect(w, r)
				return
			}
		} else if g != nil && r.URL.Path == WaitPath {
			// A browser that turns every http address into https lands
			// here; the page knows.
			g.serve(w, r)
			return
		}
		page.ServeHTTP(w, r)
	})
}

// plainHTTP answers what comes without HTTPS: with where to go, and nothing
// else. Two answers are no redirect, and neither has anything in it:
//
// The page a loader from before HTTPS left open in a browser asks for / to
// see whether the loader is back from its update. The redirect would fail
// there, on a certificate nobody has accepted yet, and the page wait for
// good; "204 No Content" makes it say "back", and its reload is redirected.
// The waiting page asks the same way. A browser that opens an address asks
// for text/html and is redirected.
//
// And the waiting page itself, while a start of DSM is under way (Gate).
func plainHTTP(g *Gate) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		get := r.Method == http.MethodGet || r.Method == http.MethodHead
		switch {
		case get && g != nil && r.URL.Path == WaitPath && g.Open():
			g.serve(w, r)
		case get && r.URL.Path == "/" && r.URL.RawQuery == "" && !strings.Contains(r.Header.Get("Accept"), "text/html"):
			w.Header().Set("Cache-Control", "no-store")
			w.WriteHeader(http.StatusNoContent)
		default:
			redirect(w, r)
		}
	})
}

// redirect sends a client to the same address with HTTPS. Not for good, as
// far as the browser is concerned (no-store): the same address may be DSM's
// or another loader's tomorrow.
func redirect(w http.ResponseWriter, r *http.Request) {
	h := w.Header()
	h.Set("Cache-Control", "no-store")
	h.Set("Connection", "close")
	h.Set("Location", secureURL(r))
	w.WriteHeader(http.StatusPermanentRedirect)
}

// secureURL is the address asked for, with HTTPS. A host that is not one is
// replaced by the address the client came in on. A session that was in the
// address has been on the wire and is left behind.
func secureURL(r *http.Request) string {
	host, port, ok := splitHost(r.Host)
	if r.URL.Host != "" {
		// Meant for a proxy.
		ok = false
	}
	if !ok {
		a, _ := r.Context().Value(http.LocalAddrContextKey).(net.Addr)
		host, port = "localhost", ""
		if a != nil {
			host, port, _ = splitHost(a.String())
		}
	} else if port == "" {
		// The port of the loader may be another one outside: the
		// client's is right, and none is 80.
		port = "80"
	}
	u := url.URL{Scheme: "https", Host: host, Path: r.URL.Path, RawPath: r.URL.RawPath, RawQuery: r.URL.RawQuery}
	if port != "" && port != "443" {
		u.Host += ":" + port
	}
	if !strings.HasPrefix(u.Path, "/") {
		u.Path, u.RawPath = "/", ""
	}
	if q := u.Query(); q.Has("token") {
		q.Del("token")
		u.RawQuery = q.Encode()
	}
	return u.String()
}

var dnsName = regexp.MustCompile(`^[A-Za-z0-9_]([A-Za-z0-9_.-]{0,251}[A-Za-z0-9_.])?$`)

// splitHost takes a Host header apart: an IPv4 address, an IPv6 one in its
// brackets (they stay on) or a name, and the port or "". Anything else is
// not ok.
func splitHost(s string) (host, port string, ok bool) {
	rest := ""
	if strings.HasPrefix(s, "[") {
		end := strings.IndexByte(s, ']')
		if end < 0 {
			return "", "", false
		}
		host, rest = s[:end+1], s[end+1:]
		in, _, zoned := strings.Cut(s[1:end], "%")
		ip, err := netip.ParseAddr(in)
		if err != nil || !ip.Is6() {
			return "", "", false
		}
		if zoned {
			// Only the client knows its zone, and no browser takes one.
			host = "[" + in + "]"
		}
	} else {
		host = s
		if i := strings.IndexByte(s, ':'); i >= 0 {
			host, rest = s[:i], s[i:]
		}
		if !dnsName.MatchString(host) {
			return "", "", false
		}
	}
	if rest == "" {
		return host, "", true
	}
	n, err := strconv.ParseUint(rest[1:], 10, 16)
	if rest[0] != ':' || err != nil || n == 0 {
		return "", "", false
	}
	return host, strconv.FormatUint(n, 10), true
}

// WaitPath is where the page that waits for DSM is.
const WaitPath = "/wait"

// Gate has the page that waits for DSM, and holds DSM's start back until
// the browser has it.
type Gate struct {
	html []byte
	csp  string

	mu    sync.Mutex
	until time.Time
	got   chan struct{}
}

// Arm opens the gate for a start of DSM: the page is there from now on, for
// two minutes.
func (g *Gate) Arm() {
	g.mu.Lock()
	defer g.mu.Unlock()
	g.until, g.got = time.Now().Add(2*time.Minute), make(chan struct{})
}

// Open is whether a start of DSM is under way.
func (g *Gate) Open() bool {
	g.mu.Lock()
	defer g.mu.Unlock()
	return time.Now().Before(g.until)
}

// Hold waits until the browser has the page, max at most, and then a moment
// for the page to reach it. Without Arm it does not wait.
func (g *Gate) Hold(max time.Duration) {
	if g == nil {
		return
	}
	g.mu.Lock()
	got := g.got
	g.mu.Unlock()
	if got == nil {
		return
	}
	ctx, cancel := context.WithTimeout(context.Background(), max)
	defer cancel()
	select {
	case <-got:
		time.Sleep(500 * time.Millisecond)
	case <-ctx.Done():
	}
}

func (g *Gate) serve(w http.ResponseWriter, r *http.Request) {
	h := w.Header()
	h.Set("Content-Type", "text/html; charset=utf-8")
	h.Set("Cache-Control", "no-store")
	h.Set("Content-Security-Policy", g.csp)
	h.Set("X-Content-Type-Options", "nosniff")
	h.Set("Referrer-Policy", "no-referrer")
	w.Write(g.html)
	if f, ok := w.(http.Flusher); ok {
		f.Flush()
	}
	g.mu.Lock()
	defer g.mu.Unlock()
	if g.got != nil {
		select {
		case <-g.got:
		default:
			close(g.got)
		}
	}
}
