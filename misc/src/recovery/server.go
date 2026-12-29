package main

import (
	"context"
	"crypto/rand"
	_ "embed"
	"encoding/hex"
	"io"
	"net"
	"net/http"
	"net/http/httputil"
	"net/url"
	"strings"
	"sync"
	"time"

	"arc-recovery/webtls"
)

// page.html is three parts, split at its <!-- marks -->: the head, the
// sign-in and the tools. No template: nothing in it comes from outside.
//
//go:embed page.html
var pageHTML string

// __Host-: the browser takes it only over HTTPS, and sends it to this host.
const cookie = "__Host-recovery"

var sessionFor = 12 * time.Hour

type server struct {
	name, hash string
	// tries is what sign-ins go through; a wrong one waits slow.
	tries webtls.Tries
	slow  time.Duration
	mu    sync.Mutex
	known map[string]session
	// onSignIn, if any, is run before the terminal opens.
	onSignIn func()
}

// session is one sign-in: its end, signed out or after sessionFor, ends the
// terminals and transfers opened with it.
type session struct {
	context.Context
	end context.CancelFunc
}

// handler is the sign-in, and behind it the terminal and the files, each a
// program on a socket of its own that nothing else reaches.
func (s *server) handler(terminal, files string) http.Handler {
	mux := http.NewServeMux()
	mux.Handle("/terminal/", s.auth(proxy(terminal)))
	mux.Handle("/files/", s.auth(proxy(files)))
	mux.HandleFunc("/login", s.login)
	mux.HandleFunc("/logout", s.logout)
	mux.HandleFunc("/", s.front)
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		h := w.Header()
		h.Set("X-Frame-Options", "SAMEORIGIN")
		h.Set("X-Content-Type-Options", "nosniff")
		h.Set("Referrer-Policy", "same-origin")
		// Another page in the same browser, DSM's on port 5000 for one,
		// must not write here with this session.
		if !ownOrigin(r) {
			http.Error(w, "from another page", http.StatusForbidden)
			return
		}
		mux.ServeHTTP(w, r)
	})
}

// ownOrigin is whether a request that changes something, or opens the
// terminal's WebSocket, comes from this page. Programs send no Origin.
func ownOrigin(r *http.Request) bool {
	ws := strings.EqualFold(r.Header.Get("Upgrade"), "websocket")
	if !ws && (r.Method == http.MethodGet || r.Method == http.MethodHead) {
		return true
	}
	o := r.Header.Get("Origin")
	return o == "" && !ws || o == "https://"+r.Host
}

// session is the one r belongs to, or nil.
func (s *server) session(r *http.Request) *session {
	c, err := r.Cookie(cookie)
	if err != nil {
		return nil
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	in, ok := s.known[c.Value]
	if !ok || in.Err() != nil {
		return nil
	}
	return &in
}

func (s *server) auth(next http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		in := s.session(r)
		if in == nil {
			if r.Method == http.MethodGet && strings.Contains(r.Header.Get("Accept"), "text/html") {
				http.Redirect(w, r, "/", http.StatusSeeOther)
				return
			}
			http.Error(w, "sign in first", http.StatusUnauthorized)
			return
		}
		ctx, cancel := context.WithCancel(r.Context())
		defer cancel()
		defer context.AfterFunc(in, cancel)()
		next.ServeHTTP(w, r.WithContext(ctx))
	})
}

func (s *server) front(w http.ResponseWriter, r *http.Request) {
	if r.URL.Path != "/" {
		http.NotFound(w, r)
		return
	}
	s.show(w, http.StatusOK, s.session(r) != nil, "")
}

func (s *server) show(w http.ResponseWriter, code int, in bool, wrong string) {
	h := w.Header()
	h.Set("Content-Type", "text/html; charset=utf-8")
	h.Set("Cache-Control", "no-store")
	h.Set("Content-Security-Policy", "default-src 'none'; style-src 'unsafe-inline'; frame-src 'self'; form-action 'self'; base-uri 'none'; frame-ancestors 'none'")
	w.WriteHeader(code)
	part := strings.Split(strings.ReplaceAll(pageHTML, "@NAME@", s.name), "<!-- part -->\n")
	body := part[1]
	if in {
		body = part[2]
	} else {
		if wrong != "" {
			wrong = `<p class="wrong">` + wrong + "</p>"
		}
		body = strings.Replace(body, "<!-- wrong -->", wrong, 1)
	}
	io.WriteString(w, part[0]+body)
}

func (s *server) login(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		http.Redirect(w, r, "/", http.StatusSeeOther)
		return
	}
	r.Body = http.MaxBytesReader(w, r.Body, 4096)
	user, pass := r.PostFormValue("user"), r.PostFormValue("password")
	ok, busy := s.tries.Check(r, s.slow, func() bool {
		return user == "root" && len(pass) <= 512 && verify(pass, s.hash)
	})
	if busy {
		s.show(w, http.StatusTooManyRequests, false, "Another sign-in from here is still being checked. Try again in a moment.")
		return
	}
	if !ok {
		s.show(w, http.StatusUnauthorized, false, "That user name or password is not right.")
		return
	}
	if s.onSignIn != nil {
		s.onSignIn()
	}
	b := make([]byte, 32)
	rand.Read(b)
	id := hex.EncodeToString(b)
	s.mu.Lock()
	for k, in := range s.known {
		if in.Err() != nil {
			in.end()
			delete(s.known, k)
		}
	}
	ctx, end := context.WithTimeout(context.Background(), sessionFor)
	s.known[id] = session{ctx, end}
	s.mu.Unlock()
	http.SetCookie(w, &http.Cookie{Name: cookie, Value: id, Path: "/", Secure: true, HttpOnly: true, SameSite: http.SameSiteStrictMode})
	http.Redirect(w, r, "/", http.StatusSeeOther)
}

func (s *server) logout(w http.ResponseWriter, r *http.Request) {
	if r.Method == http.MethodPost {
		if c, err := r.Cookie(cookie); err == nil {
			s.mu.Lock()
			if in, ok := s.known[c.Value]; ok {
				in.end()
				delete(s.known, c.Value)
			}
			s.mu.Unlock()
		}
		http.SetCookie(w, &http.Cookie{Name: cookie, Path: "/", MaxAge: -1, Secure: true, HttpOnly: true, SameSite: http.SameSiteStrictMode})
	}
	http.Redirect(w, r, "/", http.StatusSeeOther)
}

// proxy hands a request on to the program on a unix socket, without the
// session it came with.
func proxy(socket string) http.Handler {
	to := &url.URL{Scheme: "http", Host: "localhost"}
	return &httputil.ReverseProxy{
		Rewrite: func(p *httputil.ProxyRequest) {
			p.SetURL(to)
			p.Out.Host = p.In.Host
			p.Out.Header.Del("Cookie")
		},
		Transport: &http.Transport{
			DialContext: func(ctx context.Context, _, _ string) (net.Conn, error) {
				return (&net.Dialer{}).DialContext(ctx, "unix", socket)
			},
			DisableCompression: true,
		},
		FlushInterval: -1,
	}
}
