package main

import (
	"bytes"
	"crypto/tls"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/http/cookiejar"
	"net/http/httptest"
	"net/url"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"testing"
	"time"
)

func newc(files ...string) []byte {
	var b bytes.Buffer
	put := func(name, data string) {
		fmt.Fprintf(&b, "070701%08X%08X%s%08X%s%08X%08X", 1, 0o100600, strings.Repeat("0", 32), len(data), strings.Repeat("0", 32), len(name)+1, 0)
		b.WriteString(name + "\x00")
		for b.Len()%4 != 0 {
			b.WriteByte(0)
		}
		b.WriteString(data)
		for b.Len()%4 != 0 {
			b.WriteByte(0)
		}
	}
	for i := 0; i < len(files); i += 2 {
		put(files[i], files[i+1])
	}
	put("TRAILER!!!", "")
	return b.Bytes()
}

func TestReadLoader(t *testing.T) {
	own := shaCrypt("secret", "$6$abc$")
	for _, c := range []struct {
		name, kernel string
		user         []byte
		pass         string
		bad          bool
	}{
		{"arc, no password set", "bzImage-apex", nil, "arc", false},
		{"arx, no password set", "bzImage-arx", nil, "arx", false},
		{"arx, own", "bzImage-arx", newc("etc", "", "etc/shadow", "root:"+own+":1::::::\n"), "secret", false},
		{"only another file in it", "bzImage-apex", newc("etc/arc.conf", "HTTP_PORT=81"), "arc", false},
		{"damaged", "bzImage-apex", []byte("not an archive"), "", true},
		{"cut off", "bzImage-apex", newc("etc/shadow", "root:"+own+":1::::::\n")[:150], "", true},
		{"locked", "bzImage-apex", newc("etc/shadow", "root:*:1::::::\n"), "", true},
		{"no loader", "other", nil, "", true},
	} {
		dir := t.TempDir()
		os.WriteFile(filepath.Join(dir, c.kernel), nil, 0o600)
		if c.user != nil {
			os.WriteFile(filepath.Join(dir, "initrd-user"), c.user, 0o600)
		}
		l, err := readLoader(dir)
		if (err != nil) != c.bad {
			t.Errorf("%s: err = %v", c.name, err)
			continue
		}
		if err == nil && (!verify(c.pass, l.hash) || verify("other", l.hash)) {
			t.Errorf("%s: %q does not sign in, or another one does", c.name, c.pass)
		}
	}
}

func TestSignIn(t *testing.T) {
	if runtime.GOOS == "windows" {
		t.Skip("unix sockets")
	}
	sock := filepath.Join(t.TempDir(), "s")
	ln, err := net.Listen("unix", sock)
	if err != nil {
		t.Fatal(err)
	}
	go http.Serve(ln, http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		io.WriteString(w, "inside "+r.URL.Path+" cookie="+r.Header.Get("Cookie"))
	}))
	s := &server{name: "Arc", hash: shaCrypt("secret", "$6$abc$"), known: map[string]session{}}
	srv := httptest.NewTLSServer(s.handler(sock, sock))
	defer srv.Close()
	c := srv.Client()
	c.Jar, _ = cookiejar.New(nil)
	do := func(method, path, origin string, form url.Values) (int, string) {
		req, _ := http.NewRequest(method, srv.URL+path, strings.NewReader(form.Encode()))
		if form != nil {
			req.Header.Set("Content-Type", "application/x-www-form-urlencoded")
		}
		if origin != "" {
			req.Header.Set("Origin", origin)
		}
		res, err := c.Do(req)
		if err != nil {
			t.Fatal(err)
		}
		defer res.Body.Close()
		b, _ := io.ReadAll(res.Body)
		return res.StatusCode, string(b)
	}
	want := func(what string, code int, body string, wantCode int, has string) {
		t.Helper()
		if code != wantCode || !strings.Contains(body, has) {
			t.Errorf("%s: %d %q", what, code, body)
		}
	}
	for _, p := range []string{"/terminal/", "/terminal/ws", "/files/", "/files/etc/shadow"} {
		code, body := do("GET", p, "", nil)
		want(p+" without a session", code, body, 401, "sign in first")
	}
	code, body := do("GET", "/", "", nil)
	want("front", code, body, 200, "Sign in as root")
	if strings.Contains(body, "not right") || strings.Contains(body, "secret") || strings.Contains(body, "<!--") {
		t.Errorf("front: %s", body)
	}
	for _, f := range []url.Values{{"user": {"root"}, "password": {"wrong"}}, {"user": {"root"}, "password": {""}}, {"user": {"admin"}, "password": {"secret"}}} {
		code, body = do("POST", "/login", srv.URL, f)
		want("wrong sign-in", code, body, 401, "not right")
	}
	right := url.Values{"user": {"root"}, "password": {"secret"}}
	code, body = do("POST", "/login", "http://127.0.0.1:5000", right)
	want("from another page", code, body, 403, "")
	code, body = do("POST", "/login", srv.URL, right)
	want("sign-in", code, body, 200, "/terminal/")
	code, body = do("GET", "/files/x", "", nil)
	want("files", code, body, 200, "inside /files/x cookie=")
	if strings.Contains(body, "__Host") {
		t.Errorf("the session is handed on: %s", body)
	}
	code, body = do("PUT", "/files/x", "http://127.0.0.1:5000", nil)
	want("write from another page", code, body, 403, "")
	do("POST", "/logout", srv.URL, url.Values{})
	code, _ = do("GET", "/files/x", "", nil)
	want("after signing out", code, "", 401, "")
}

func TestOwnOrigin(t *testing.T) {
	ws := func(origin string) *http.Request {
		r := httptest.NewRequest("GET", "https://10.0.0.5:7681/terminal/ws", nil)
		r.Header.Set("Upgrade", "websocket")
		if origin != "" {
			r.Header.Set("Origin", origin)
		}
		return r
	}
	if !ownOrigin(ws("https://10.0.0.5:7681")) || ownOrigin(ws("")) || ownOrigin(ws("http://10.0.0.5:5000")) || ownOrigin(ws("https://10.0.0.5:5001")) {
		t.Error("the terminal's WebSocket is open to another page, or not to its own")
	}
}

// inside is a server in front of a program that takes a WebSocket and then
// says nothing, signed in to.
func inside(t *testing.T) (srv *httptest.Server, cookies func() string, open func(cookie string) net.Conn) {
	if runtime.GOOS == "windows" {
		t.Skip("unix sockets")
	}
	sock := filepath.Join(t.TempDir(), "s")
	ln, err := net.Listen("unix", sock)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { ln.Close() })
	go http.Serve(ln, http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		c, _, err := w.(http.Hijacker).Hijack()
		if err != nil {
			return
		}
		defer c.Close()
		io.WriteString(c, "HTTP/1.1 101 Switching Protocols\r\nConnection: Upgrade\r\nUpgrade: websocket\r\n\r\n")
		io.Copy(io.Discard, c)
	}))
	s := &server{name: "Arc", hash: shaCrypt("secret", "$6$abc$"), known: map[string]session{}}
	srv = httptest.NewTLSServer(s.handler(sock, sock))
	t.Cleanup(srv.Close)
	c := srv.Client()
	c.CheckRedirect = func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse }
	cookies = func() string {
		res, err := c.PostForm(srv.URL+"/login", url.Values{"user": {"root"}, "password": {"secret"}})
		if err != nil || len(res.Cookies()) != 1 {
			t.Fatal(err, res)
		}
		return res.Cookies()[0].Name + "=" + res.Cookies()[0].Value
	}
	open = func(cookie string) net.Conn {
		conn, err := tls.Dial("tcp", srv.Listener.Addr().String(), &tls.Config{InsecureSkipVerify: true})
		if err != nil {
			t.Fatal(err)
		}
		t.Cleanup(func() { conn.Close() })
		io.WriteString(conn, "GET /terminal/ws HTTP/1.1\r\nHost: x\r\nOrigin: https://x\r\nConnection: Upgrade\r\nUpgrade: websocket\r\nCookie: "+cookie+"\r\n\r\n")
		conn.SetReadDeadline(time.Now().Add(5 * time.Second))
		b := make([]byte, 12)
		if _, err := io.ReadFull(conn, b); err != nil || string(b) != "HTTP/1.1 101" {
			t.Fatalf("%q %v", b, err)
		}
		return conn
	}
	return srv, cookies, open
}

// Signing out, and the end of the session, close the open terminals of that
// session and no other.
func TestSessionEndsTerminal(t *testing.T) {
	srv, signIn, open := inside(t)
	mine, other := signIn(), signIn()
	a, b := open(mine), open(other)
	req, _ := http.NewRequest("POST", srv.URL+"/logout", nil)
	req.Header.Set("Cookie", mine)
	if _, err := srv.Client().Do(req); err != nil {
		t.Fatal(err)
	}
	if _, err := io.ReadAll(a); err != nil {
		t.Errorf("open after signing out: %v", err)
	}
	b.SetReadDeadline(time.Now().Add(300 * time.Millisecond))
	if _, err := io.ReadAll(b); err == nil {
		t.Error("another session's terminal was closed too")
	}

	old := sessionFor
	sessionFor = 500 * time.Millisecond
	defer func() { sessionFor = old }()
	if _, err := io.ReadAll(open(signIn())); err != nil {
		t.Errorf("open after the session's time: %v", err)
	}
}

// Whoever guesses waits alone.
func TestGuessingKeepsNobodyOut(t *testing.T) {
	s := &server{name: "Arc", hash: shaCrypt("secret", "$6$abc$"), slow: time.Second, known: map[string]session{}}
	h := s.handler("", "")
	from := func(addr, pass string) (int, string) {
		r := httptest.NewRequest("POST", "https://x/login", strings.NewReader(url.Values{"user": {"root"}, "password": {pass}}.Encode()))
		r.Header.Set("Content-Type", "application/x-www-form-urlencoded")
		r.RemoteAddr = addr
		w := httptest.NewRecorder()
		h.ServeHTTP(w, r)
		return w.Code, w.Body.String()
	}
	first := make(chan int)
	go func() { c, _ := from("10.0.0.66:1", "wrong"); first <- c }()
	time.Sleep(300 * time.Millisecond)
	if c, b := from("10.0.0.66:2", "secret"); c != 429 || !strings.Contains(b, "still being checked") {
		t.Errorf("a second attempt while the first waits: %d", c)
	}
	begun := time.Now()
	if c, _ := from("10.0.0.5:1", "secret"); c != 303 || time.Since(begun) > 500*time.Millisecond {
		t.Errorf("the owner: %d after %v", c, time.Since(begun))
	}
	if c := <-first; c != 401 {
		t.Errorf("wrong password: %d", c)
	}
}

func TestMountedAt(t *testing.T) {
	const mounts = "rootfs / rootfs rw 0 0\nproc /proc proc rw 0 0\n/dev/sdc1 /mnt/p1 vfat rw 0 0\n/dev/sdc3 /mnt/my\\040p3 ext4 rw 0 0\n"
	same := func(a, b string) bool { return a == "/dev/sdc3" && b == disk }
	if at := mountedAt(mounts, disk, same); at != "/mnt/my p3" {
		t.Errorf("%q", at)
	}
	if at := mountedAt("/dev/synoboot3 /mnt/p3 ext4 rw 0 0\n", disk, same); at != "/mnt/p3" {
		t.Errorf("%q", at)
	}
	if at := mountedAt("/dev/sdc1 /mnt/p1 vfat rw 0 0\n", disk, same); at != "" {
		t.Errorf("%q", at)
	}
}
