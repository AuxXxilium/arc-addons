package main

import (
	"bytes"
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
	s := &server{name: "Arc", hash: shaCrypt("secret", "$6$abc$"), known: map[string]time.Time{}}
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
