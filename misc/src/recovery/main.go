// arc-recovery is the way into a DSM that no longer starts: a terminal and
// the files of the installer's system, in the browser, in the loader's
// recovery mode.
//
// Only over HTTPS and only after a sign-in, as root with the password of the
// loader's own page: the one the owner of the machine has already, also
// without a monitor. It is read from the loader disk, never given on a
// command line and never written anywhere. ttyd and dufs do the work, each
// on a unix socket in a folder of root's.
//
// Everything it writes is in the installer's memory and gone with the next
// start.
package main

import (
	"bytes"
	"flag"
	"fmt"
	"log"
	"net"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strings"
	"sync"
	"syscall"
	"time"

	"arc-recovery/webtls"
)

const (
	runDir = "/run/arc-recovery"
	disk   = "/dev/synoboot3"
	// Not below /usr/arc: Arx writes that as /usr/arx in recovery.cgi.
	scripts = "/usr/lib/recovery"
)

func main() {
	port := flag.Int("port", 7681, "port of the page")
	flag.Parse()
	log.SetPrefix("arc-recovery: ")

	if err := os.MkdirAll(runDir, 0o700); err != nil {
		log.Fatal(err)
	}
	os.Chmod(runDir, 0o700)
	// One of them; the lock goes with the process.
	lock, err := os.OpenFile(filepath.Join(runDir, "lock"), os.O_CREATE|os.O_RDWR, 0o600)
	if err != nil {
		log.Fatal(err)
	}
	if syscall.Flock(int(lock.Fd()), syscall.LOCK_EX|syscall.LOCK_NB) != nil {
		return
	}
	l, err := fromDisk()
	if err != nil {
		log.Fatalf("not started, nobody could sign in: %v. The loader's own page has a terminal and a file manager too.", err)
	}
	certs := filepath.Join(runDir, "tls")
	os.MkdirAll(certs, 0o700)
	if l.cert != nil {
		os.WriteFile(filepath.Join(certs, "loader.pem"), l.cert, 0o600)
	}
	k, err := webtls.Open(webtls.Options{Name: l.name, RAM: certs, Mounted: func(string) bool { return false }})
	if err != nil {
		log.Fatal(err)
	}
	go k.Watch()

	// ttyd takes a path for a socket only by its ending.
	terminal, files := filepath.Join(runDir, "terminal.sock"), filepath.Join(runDir, "files.sock")
	keep(terminal, "/usr/sbin/ttyd", "-i", terminal, "-W", "-b", "/terminal", "-t", "titleFixed="+l.name+" Recovery", "login", "-f", "root")
	keep(files, "/usr/sbin/dufs", "-A", "-b", files, "--path-prefix", "/files", "/")

	ln, err := net.Listen("tcp", fmt.Sprintf(":%d", *port))
	if err != nil {
		log.Fatal(err)
	}
	s := &server{name: l.name, hash: l.hash, slow: time.Second, known: map[string]session{}, onSignIn: mountSystem, scripts: scripts}
	log.Printf("https on port %d", *port)
	log.Fatal(webtls.Serve(ln, k, s.handler(terminal, files), nil))
}

// fromDisk reads the loader disk, which can take a while to be there. It is
// mounted read-only and only for that, without its journal: a recovery
// changes nothing on it.
func fromDisk() (*loader, error) {
	if !waitFor(disk, time.Minute) {
		return nil, fmt.Errorf("%s is not there", disk)
	}
	dir := filepath.Join(runDir, "p3")
	os.MkdirAll(dir, 0o700)
	// Synology's kernel mounts the loader disk only while this flag is set.
	const flag = "/proc/sys/kernel/syno_install_flag"
	if old, err := os.ReadFile(flag); err == nil {
		os.WriteFile(flag, []byte("1"), 0)
		defer os.WriteFile(flag, old, 0)
	}
	var err error
	for range 3 {
		if err = syscall.Mount(disk, dir, "ext4", syscall.MS_RDONLY|syscall.MS_NOSUID|syscall.MS_NODEV|syscall.MS_NOEXEC, "noload"); err == nil {
			defer os.Remove(dir)
			defer syscall.Unmount(dir, 0)
			return readLoader(dir)
		}
		// Mounted already, by an addon that writes to it: read there.
		if b, merr := os.ReadFile("/proc/mounts"); merr == nil {
			if at := mountedAt(string(b), disk, sameDevice); at != "" {
				return readLoader(at)
			}
		}
		time.Sleep(time.Second)
	}
	return nil, fmt.Errorf("%s cannot be read: %w", disk, err)
}

// sameDevice is whether two names are one block device: the loader disk has
// more than one.
func sameDevice(a, b string) bool {
	var x, y syscall.Stat_t
	return syscall.Stat(a, &x) == nil && syscall.Stat(b, &y) == nil &&
		x.Mode&syscall.S_IFMT == syscall.S_IFBLK && y.Mode&syscall.S_IFMT == syscall.S_IFBLK && x.Rdev == y.Rdev
}

// mountSystem mounts DSM's system partition at /tmpRoot, as the terminal's
// first lines say. Without one, or with one mounted already, nothing happens.
var mounting sync.Mutex

func mountSystem() {
	mounting.Lock()
	defer mounting.Unlock()
	const md, at = "/dev/md0", "/tmpRoot"
	if b, err := os.ReadFile("/proc/mounts"); err != nil || !exists(md) || strings.Contains(string(b), " "+at+" ") {
		return
	}
	os.MkdirAll(at, 0o755)
	if out, err := exec.Command("/bin/mount", md, at).CombinedOutput(); err != nil {
		log.Printf("the system partition is not mounted: %v %s", err, bytes.TrimSpace(out))
	}
}

// keep runs a program that listens on socket, and again when it ends. It
// ends with this one.
func keep(socket, name string, args ...string) {
	go func() {
		// Pdeathsig is the thread's end, not the process's.
		runtime.LockOSThread()
		for {
			os.Remove(socket)
			c := exec.Command(name, args...)
			c.Env = []string{"PATH=/usr/syno/sbin:/usr/syno/bin:/usr/sbin:/usr/bin:/sbin:/bin", "HOME=/root", "TERM=xterm-256color"}
			c.SysProcAttr = &syscall.SysProcAttr{Pdeathsig: syscall.SIGTERM}
			if err := c.Run(); err != nil {
				log.Printf("%s: %v", filepath.Base(name), err)
			}
			time.Sleep(2 * time.Second)
		}
	}()
}
