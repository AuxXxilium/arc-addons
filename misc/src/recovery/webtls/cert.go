// Package webtls puts the loader's page behind HTTPS: the certificate the
// loader makes for itself, the listener that takes HTTPS and sends plain
// HTTP on to it, and the page that waits for DSM.
//
// The same file in Arc and Arx; what differs is in Options.
package webtls

import (
	"bytes"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/sha256"
	"crypto/tls"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/hex"
	"encoding/pem"
	"errors"
	"io/fs"
	"log"
	"math/big"
	"net"
	"os"
	"path/filepath"
	"regexp"
	"slices"
	"strings"
	"sync"
	"time"
)

// The certificate is valid from a year before it was made: the loader's
// clock may be wrong, and a computer without a battery has the browser a
// good while ahead or behind. 824 days in all, because Safari and Chrome
// on Apple's systems refuse a longer one without a way past it (825 is
// their limit for one the user has not installed as a root).
const (
	backdate = 365 * 24 * time.Hour
	lifetime = 824 * 24 * time.Hour
	// renew is how long before its end it is made again.
	renew = 30 * 24 * time.Hour
)

// saveAgain is how long after a failed save the next one is.
const saveAgain = time.Minute

// written is a date no clock can be before: this code was not there yet. A
// clock that says so is wrong (no battery, 1970 or 2000), and nothing is
// judged by it.
var written = time.Date(2026, 12, 29, 0, 0, 0, 0, time.UTC)

// certFile holds the key and its certificates, one file, so that they
// never come apart.
const certFile = "loader.pem"

// maxPrev is how many addresses the loader had before stay in the
// certificate: one that comes back finds the certificate the browser
// already knows.
const maxPrev = 8

// maxCerts is how many certificates are kept, see Keeper.
const maxCerts = 4

// Options are where a loader keeps its certificate, and what a test puts in
// the place of this computer.
type Options struct {
	// Name is the loader's, "Arc" or "Arx".
	Name string
	// Dir is on the loader's third partition, which must be mounted at
	// Mount. RAM is where it goes when that cannot be written: gone with
	// the next start, but there again when only the loader's program
	// starts anew.
	Dir, Mount, RAM string
	// Note is the file the fingerprint is written to, for the program on
	// the screen. The fingerprint is no secret.
	Note string

	Now      func() time.Time
	Addrs    func() []net.IP
	Hostname func() (string, error)
	Mounted  func(string) bool
}

// Keeper has the loader's certificate, and makes one more when there is an
// address it does not name, or it runs out.
//
// One more, because a browser's yes is for the one certificate it was asked
// about: with another in its place, every open page would be cut off, only
// because a second network card got its address. So an address keeps the
// certificate it was first met with, and only a new address has the new one.
// Mostly there is one: what no browser has seen yet is replaced.
type Keeper struct {
	o Options

	mu  sync.Mutex
	key *ecdsa.PrivateKey
	// certs are the certificates, the oldest first, all of one key.
	certs []*tls.Certificate
	// unseen is whether the last one was made by this program, no client
	// has got it and Shown has not been called.
	unseen bool
	kept   bool
	// disk is whether the loader disk's own file has been looked for, and
	// tried when saving was last.
	disk  bool
	tried time.Time
	noted string
	// failed is what could not be done last, said once.
	failed string
}

// Open reads the loader's certificate, or makes one. It never fails for the
// disk's sake: without one to keep it on, the certificate is in memory. The
// error is that of a system that cannot make a key at all.
func Open(o Options) (*Keeper, error) {
	if o.Now == nil {
		o.Now = time.Now
	}
	if o.Addrs == nil {
		o.Addrs = hostAddrs
	}
	if o.Hostname == nil {
		o.Hostname = os.Hostname
	}
	if o.Mounted == nil {
		o.Mounted = mounted
	}
	k := &Keeper{o: o}
	k.mu.Lock()
	defer k.mu.Unlock()
	k.disk = o.Mounted(o.Mount)
	if k.disk && k.load(o.Dir) {
		k.kept = true
	} else if k.load(o.RAM) && k.disk {
		// The disk could not be written before, and may be now.
		k.save()
	}
	return k, k.refresh(nil)
}

// Get is tls.Config's GetCertificate. A client that came in on an address no
// certificate names gets one that does.
func (k *Keeper) Get(h *tls.ClientHelloInfo) (*tls.Certificate, error) {
	k.mu.Lock()
	defer k.mu.Unlock()
	ip := connIP(h.Conn)
	if ip != nil && !ip.IsLoopback() && k.names(ip) == nil {
		if err := k.refresh(ip); err != nil {
			log.Printf("the certificate stays as it is: %v", err)
		}
	}
	c := k.of(ip)
	if c == k.last() {
		k.unseen = false
	}
	return c, nil
}

// names is the certificate for ip, the oldest one that names it, or nil.
func (k *Keeper) names(ip net.IP) *tls.Certificate {
	for _, c := range k.certs {
		if ip != nil && hasIP(c.Leaf.IPAddresses, ip) {
			return c
		}
	}
	return nil
}

// of is the certificate a client on ip gets.
func (k *Keeper) of(ip net.IP) *tls.Certificate {
	if c := k.names(ip); c != nil {
		return c
	}
	return k.last()
}

func (k *Keeper) last() *tls.Certificate {
	if len(k.certs) == 0 {
		return nil
	}
	return k.certs[len(k.certs)-1]
}

// Refresh looks whether the certificates still fit, and makes one when not.
func (k *Keeper) Refresh() {
	k.mu.Lock()
	defer k.mu.Unlock()
	if err := k.refresh(nil); err != nil && err.Error() != k.failed {
		k.failed = err.Error()
		log.Printf("the certificate stays as it is: %v", err)
	}
}

// Shown is Refresh before the fingerprint is written where it stays, the
// serial console: the certificate it names is not replaced after that.
func (k *Keeper) Shown() {
	k.Refresh()
	k.mu.Lock()
	k.unseen = false
	k.mu.Unlock()
}

// Watch is Refresh every few seconds, so that the fingerprint on the screen
// is the one a browser will meet.
func (k *Keeper) Watch() {
	for {
		time.Sleep(3 * time.Second)
		k.Refresh()
	}
}

// Info is what the page shows.
type Info struct {
	// SHA256 is the certificate's fingerprint as browsers show it:
	// AA:BB:..., 32 of them.
	SHA256 string    `json:"sha256"`
	Until  time.Time `json:"until"`
	// Kept is whether it is on the loader disk, there again after a
	// restart.
	Kept bool `json:"kept"`
}

// Info is the certificate a client on the address local has, a request's
// http.LocalAddrContextKey.
func (k *Keeper) Info(local net.Addr) Info {
	k.mu.Lock()
	defer k.mu.Unlock()
	c := k.of(addrIP(local)).Leaf
	return Info{SHA256: Fingerprint(c.Raw), Until: c.NotAfter, Kept: k.kept}
}

// Fingerprint is a certificate's SHA-256 as browsers write it.
func Fingerprint(der []byte) string {
	sum := sha256.Sum256(der)
	h := strings.ToUpper(hex.EncodeToString(sum[:]))
	var b strings.Builder
	for i := 0; i < len(h); i += 2 {
		if i > 0 {
			b.WriteByte(':')
		}
		b.WriteString(h[i : i+2])
	}
	return b.String()
}

// refresh drops the certificates that have run out, and makes one where one
// is missing; the key stays. asked is the address a client is there on, or
// nil. k.mu is held.
func (k *Keeper) refresh(asked net.IP) error {
	k.keepLate()
	addrs := k.o.Addrs()
	last := k.last()
	fit := slices.DeleteFunc(slices.Clone(k.certs), k.ranOut)
	if !k.missing(fit, addrs, asked) {
		if len(fit) != len(k.certs) {
			k.certs = fit
			k.save()
		}
		k.note(addrs)
		return nil
	}
	if k.key == nil {
		key, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
		if err != nil {
			return err
		}
		k.key = key
	}
	ips := slices.Clone(addrs)
	if last != nil {
		prev := 0
		for _, ip := range last.Leaf.IPAddresses {
			if ip.To4() != nil && !ip.IsLoopback() && !hasIP(ips, ip) && prev < maxPrev {
				ips = append(ips, ip)
				prev++
			}
		}
	}
	cert, err := k.issue(ips)
	if err != nil {
		return err
	}
	if k.unseen && len(fit) > 0 && fit[len(fit)-1] == last {
		fit = fit[:len(fit)-1]
	}
	fit = append(fit, cert)
	k.certs, k.unseen = fit[max(0, len(fit)-maxCerts):], true
	k.save()
	k.note(addrs)
	return nil
}

// keepLate saves what could not be saved before, once the disk takes it. When
// the disk was not there at all until now, a certificate on it is the one the
// browsers know, and is taken instead.
func (k *Keeper) keepLate() {
	if k.kept || len(k.certs) == 0 || time.Since(k.tried) < saveAgain || !k.o.Mounted(k.o.Mount) {
		return
	}
	if !k.disk {
		k.disk = true
		if k.load(k.o.Dir) {
			k.kept, k.unseen = true, false
			os.Remove(filepath.Join(k.o.RAM, certFile))
			return
		}
	}
	k.save()
}

// missing is whether another certificate is needed beside certs.
//
// An IPv4 address none of them names is a reason. An IPv6 address is one only
// where there is no other and a client is there on it: the prefix of a home
// connection changes by the day, the loader's own part of it with every start,
// and at a start it is there before DHCP has answered. A certificate for each
// would soon leave no room for the one the browsers know.
func (k *Keeper) missing(certs []*tls.Certificate, addrs []net.IP, asked net.IP) bool {
	if len(certs) == 0 {
		return true
	}
	v4, known := false, false
	for _, ip := range addrs {
		has := slices.ContainsFunc(certs, func(c *tls.Certificate) bool { return hasIP(c.Leaf.IPAddresses, ip) })
		known = known || has
		if ip.To4() != nil {
			v4 = true
			if !has {
				return true
			}
		}
	}
	return !v4 && !known && hasIP(addrs, asked)
}

// ranOut is whether a certificate is near its end, or was made by a clock
// that was ahead. Only a clock that can be right says so.
func (k *Keeper) ranOut(c *tls.Certificate) bool {
	now := k.o.Now()
	return !now.Before(written) && (now.Before(c.Leaf.NotBefore) || now.After(c.Leaf.NotAfter.Add(-renew)))
}

var hostName = regexp.MustCompile(`^[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?$`)

func (k *Keeper) issue(ips []net.IP) (*tls.Certificate, error) {
	now := k.o.Now()
	if now.Before(written) {
		now = written
	}
	// A serial number of its own each time: Firefox refuses two
	// certificates of one issuer with the same, with no way past it.
	serial, err := rand.Int(rand.Reader, new(big.Int).Lsh(big.NewInt(1), 126))
	if err != nil {
		return nil, err
	}
	pub, err := x509.MarshalPKIXPublicKey(&k.key.PublicKey)
	if err != nil {
		return nil, err
	}
	id := sha256.Sum256(pub)
	names := []string{"localhost"}
	if h, err := k.o.Hostname(); err == nil && hostName.MatchString(h) && h != "localhost" {
		names = append([]string{h}, names...)
	}
	t := &x509.Certificate{
		SerialNumber: serial.Add(serial, big.NewInt(1)),
		// A name of its own per loader: Firefox gets slow over many
		// certificates of one name.
		Subject:               pkix.Name{CommonName: k.o.Name + " Loader " + hex.EncodeToString(id[:4])},
		NotBefore:             now.Add(-backdate).UTC().Truncate(time.Second),
		NotAfter:              now.Add(lifetime - backdate).UTC().Truncate(time.Second),
		KeyUsage:              x509.KeyUsageDigitalSignature,
		ExtKeyUsage:           []x509.ExtKeyUsage{x509.ExtKeyUsageServerAuth},
		BasicConstraintsValid: true,
		DNSNames:              names,
		IPAddresses:           append(slices.Clone(ips), net.IPv4(127, 0, 0, 1), net.IPv6loopback),
	}
	der, err := x509.CreateCertificate(rand.Reader, t, t, &k.key.PublicKey, k.key)
	if err != nil {
		return nil, err
	}
	return pair(k.key, der)
}

func pair(key *ecdsa.PrivateKey, der []byte) (*tls.Certificate, error) {
	leaf, err := x509.ParseCertificate(der)
	if err != nil {
		return nil, err
	}
	return &tls.Certificate{Certificate: [][]byte{der}, PrivateKey: key, Leaf: leaf}, nil
}

// load reads the key and the certificates in dir. A key that is whole is
// taken although a certificate is not.
func (k *Keeper) load(dir string) bool {
	path := filepath.Join(dir, certFile)
	b, err := os.ReadFile(path)
	if err != nil {
		if !errors.Is(err, fs.ErrNotExist) {
			log.Printf("the certificate cannot be read, a new one is made: %v", err)
		}
		return false
	}
	key, certs, err := parse(b)
	if key == nil {
		log.Printf("the certificate is damaged, a new one is made: %v", err)
		return false
	}
	os.Chmod(dir, 0o700)
	os.Chmod(path, 0o600)
	k.key, k.certs = key, certs
	if err != nil {
		log.Printf("a certificate is damaged, one is made with its key where it is missing: %v", err)
	}
	return true
}

func parse(b []byte) (*ecdsa.PrivateKey, []*tls.Certificate, error) {
	var key *ecdsa.PrivateKey
	var ders [][]byte
	for {
		var p *pem.Block
		if p, b = pem.Decode(b); p == nil {
			break
		}
		switch p.Type {
		case "PRIVATE KEY":
			v, err := x509.ParsePKCS8PrivateKey(p.Bytes)
			if err != nil {
				return nil, nil, errors.New("its key does not read")
			}
			key, _ = v.(*ecdsa.PrivateKey)
		case "CERTIFICATE":
			ders = append(ders, p.Bytes)
		}
	}
	if key == nil || key.Curve != elliptic.P256() {
		return nil, nil, errors.New("it has no key")
	}
	var certs []*tls.Certificate
	err := errors.New("there is none")
	for _, der := range ders {
		c, perr := pair(key, der)
		switch {
		case perr != nil:
			err = errors.New("it does not read")
		case !key.PublicKey.Equal(c.Leaf.PublicKey) ||
			c.Leaf.CheckSignature(c.Leaf.SignatureAlgorithm, c.Leaf.RawTBSCertificate, c.Leaf.Signature) != nil:
			err = errors.New("it is not the key's")
		default:
			certs = append(certs, c)
		}
	}
	if len(certs) == len(ders) && len(ders) > 0 {
		err = nil
	}
	return key, certs, err
}

// save keeps the key and the certificates on the loader disk, or in memory
// when that cannot be: not mounted, read-only, full. k.mu is held.
func (k *Keeper) save() {
	k.kept, k.tried = false, time.Now()
	if len(k.certs) == 0 {
		return
	}
	key, err := x509.MarshalPKCS8PrivateKey(k.key)
	if err != nil {
		return
	}
	var b bytes.Buffer
	pem.Encode(&b, &pem.Block{Type: "PRIVATE KEY", Bytes: key})
	for _, c := range k.certs {
		pem.Encode(&b, &pem.Block{Type: "CERTIFICATE", Bytes: c.Certificate[0]})
	}
	err = errors.New("the loader disk is not mounted")
	if k.o.Mounted(k.o.Mount) {
		err = write(k.o.Dir, b.Bytes())
	}
	if err == nil {
		k.kept = true
		os.Remove(filepath.Join(k.o.RAM, certFile))
		return
	}
	if err.Error() != k.failed {
		k.failed = err.Error()
		log.Printf("the certificate is not kept, the next start makes another: %v", err)
	}
	write(k.o.RAM, b.Bytes())
}

// write puts the file in place whole or not at all, readable by root alone
// from its first byte.
func write(dir string, b []byte) error {
	if err := os.MkdirAll(dir, 0o700); err != nil {
		return err
	}
	if err := os.Chmod(dir, 0o700); err != nil {
		return err
	}
	tmp := filepath.Join(dir, certFile+".new")
	os.Remove(tmp)
	f, err := os.OpenFile(tmp, os.O_WRONLY|os.O_CREATE|os.O_EXCL, 0o600)
	if err != nil {
		return err
	}
	_, err = f.Write(b)
	if err == nil {
		err = f.Sync()
	}
	if cerr := f.Close(); err == nil {
		err = cerr
	}
	if err == nil {
		err = os.Rename(tmp, filepath.Join(dir, certFile))
	}
	if err != nil {
		os.Remove(tmp)
		return err
	}
	if d, err := os.Open(dir); err == nil {
		d.Sync()
		d.Close()
	}
	return nil
}

// note writes the fingerprints for the screen, when they are others: a line
// for each certificate in use, with the addresses it is met on.
func (k *Keeper) note(addrs []net.IP) {
	var b strings.Builder
	for _, c := range k.certs {
		var on []string
		for _, ip := range addrs {
			if k.of(ip) == c {
				on = append(on, ip.String())
			}
		}
		if len(on) > 0 || (len(addrs) == 0 && c == k.last()) {
			b.WriteString(strings.Join(append([]string{Fingerprint(c.Leaf.Raw)}, on...), " ") + "\n")
		}
	}
	if k.o.Note == "" || b.String() == k.noted {
		return
	}
	tmp := k.o.Note + ".new"
	if os.MkdirAll(filepath.Dir(tmp), 0o755) == nil && os.WriteFile(tmp, []byte(b.String()), 0o644) == nil &&
		os.Rename(tmp, k.o.Note) == nil {
		k.noted = b.String()
	}
}

// hostAddrs are the addresses a browser elsewhere can have come to.
func hostAddrs() []net.IP {
	var out []net.IP
	ifaces, _ := net.Interfaces()
	for _, i := range ifaces {
		if i.Flags&net.FlagUp == 0 || i.Flags&net.FlagLoopback != 0 || !outside("/sys/class/net", i.Name) {
			continue
		}
		addrs, _ := i.Addrs()
		for _, a := range addrs {
			if n, ok := a.(*net.IPNet); ok && n.IP.IsGlobalUnicast() {
				out = append(out, n.IP)
			}
		}
	}
	return out
}

func hasIP(l []net.IP, ip net.IP) bool {
	return slices.ContainsFunc(l, ip.Equal)
}

func connIP(c net.Conn) net.IP {
	if c == nil {
		return nil
	}
	return addrIP(c.LocalAddr())
}

func addrIP(a net.Addr) net.IP {
	if a == nil {
		return nil
	}
	host, _, err := net.SplitHostPort(a.String())
	if err != nil {
		return nil
	}
	host, _, _ = strings.Cut(host, "%")
	return net.ParseIP(host)
}
