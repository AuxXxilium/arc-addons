package main

import (
	"bytes"
	"compress/gzip"
	"errors"
	"io"
	"io/fs"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"time"
)

// loader is what the sign-in needs from the loader's third partition.
type loader struct {
	name string // "Arc" or "Arx"
	hash string // root's password there, as crypt(3) writes it
	cert []byte // the loader page's key and certificate, or nil
}

// The passwords of a loader whose owner has set none: they are in each
// loader's documentation, and let anyone into its page as well.
var defaults = map[string]string{"Arc": "arc", "Arx": "arx"}

// readLoader reads the partition mounted at dir. An error means that the
// loader's password cannot be told: then nobody gets in, rather than
// everybody who knows the default.
func readLoader(dir string) (*loader, error) {
	l := &loader{}
	switch {
	case exists(filepath.Join(dir, "bzImage-arx")):
		l.name = "Arx"
	case exists(filepath.Join(dir, "bzImage-apex")), exists(filepath.Join(dir, "bzImage-arc")):
		l.name = "Arc"
	default:
		return nil, errors.New("there is no loader on the loader disk")
	}
	b, err := os.ReadFile(filepath.Join(dir, "initrd-user"))
	switch {
	case errors.Is(err, fs.ErrNotExist):
	case err != nil:
		return nil, err
	default:
		shadow, err := cpioFile(b, "etc/shadow")
		if err != nil {
			return nil, errors.New("the loader's password cannot be read: " + err.Error())
		}
		l.hash = rootHash(shadow)
	}
	if l.hash == "" {
		l.hash = shaCrypt(defaults[l.name], "$6$recovery$")
	}
	if !known(l.hash) {
		return nil, errors.New("the loader's password is of a kind this program does not know")
	}
	l.cert, _ = os.ReadFile(filepath.Join(dir, "tls", "loader.pem"))
	return l, nil
}

func exists(p string) bool {
	_, err := os.Stat(p)
	return err == nil
}

func rootHash(shadow []byte) string {
	for _, l := range strings.Split(string(shadow), "\n") {
		if f := strings.Split(l, ":"); len(f) > 1 && f[0] == "root" {
			return strings.TrimSpace(f[1])
		}
	}
	return ""
}

// cpioFile is one file of an initramfs (newc), nil when it is not in it.
func cpioFile(b []byte, want string) ([]byte, error) {
	if bytes.HasPrefix(b, []byte{0x1f, 0x8b}) {
		gz, err := gzip.NewReader(bytes.NewReader(b))
		if err != nil {
			return nil, err
		}
		if b, err = io.ReadAll(io.LimitReader(gz, 64<<20)); err != nil {
			return nil, err
		}
	}
	damaged := errors.New("initrd-user is damaged")
	var found []byte
	for pos := 0; ; {
		if len(b)-pos < 110 || (string(b[pos:pos+6]) != "070701" && string(b[pos:pos+6]) != "070702") {
			return nil, damaged
		}
		field := func(i int) int {
			n, err := strconv.ParseUint(string(b[pos+6+8*i:pos+14+8*i]), 16, 31)
			if err != nil {
				return -1
			}
			return int(n)
		}
		size, nameLen := field(6), field(11)
		if size < 0 || nameLen < 1 || pos+110+nameLen > len(b) {
			return nil, damaged
		}
		name := string(b[pos+110 : pos+110+nameLen-1])
		data := (pos + 110 + nameLen + 3) &^ 3
		if name == "TRAILER!!!" {
			return found, nil
		}
		if data+size > len(b) {
			return nil, damaged
		}
		if strings.TrimPrefix(strings.TrimPrefix(name, "."), "/") == want {
			found = b[data : data+size]
		}
		pos = (data + size + 3) &^ 3
	}
}

// waitFor is whether path is there within d.
func waitFor(path string, d time.Duration) bool {
	for end := time.Now().Add(d); ; time.Sleep(time.Second) {
		if exists(path) {
			return true
		}
		if time.Now().After(end) {
			return false
		}
	}
}

// mountedAt is where dev is mounted by /proc/mounts, or "". same compares two
// device names.
func mountedAt(mounts, dev string, same func(a, b string) bool) string {
	for _, l := range strings.Split(mounts, "\n") {
		f := strings.Fields(l)
		if len(f) < 3 || f[0] != dev && (!strings.HasPrefix(f[0], "/") || !same(f[0], dev)) {
			continue
		}
		return strings.NewReplacer(`\040`, " ", `\011`, "\t", `\012`, "\n", `\134`, `\`).Replace(f[1])
	}
	return ""
}
