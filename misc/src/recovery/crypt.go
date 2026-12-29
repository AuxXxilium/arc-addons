package main

import (
	"crypto/sha256"
	"crypto/sha512"
	"crypto/subtle"
	"hash"
	"strconv"
	"strings"
)

const b64 = "./0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz"

// known is whether verify can check a hash of this kind.
func known(h string) bool { return strings.HasPrefix(h, "$6$") || strings.HasPrefix(h, "$5$") }

// verify is whether pass is the password of a line of /etc/shadow.
func verify(pass, h string) bool {
	got := shaCrypt(pass, h)
	return got != "" && subtle.ConstantTimeCompare([]byte(got), []byte(h)) == 1
}

// shaCrypt is crypt(3) with SHA-512 ($6$) and SHA-256 ($5$), after Ulrich
// Drepper's "Unix crypt using SHA-256 and SHA-512": what the loader writes
// into its /etc/shadow. "" for any other kind.
func shaCrypt(pass, setting string) string {
	var mk func() hash.Hash
	var order [][3]int
	switch {
	case strings.HasPrefix(setting, "$6$"):
		mk = sha512.New
		for i, a := 0, [3]int{0, 21, 42}; i < 21; i++ {
			order = append(order, a)
			a = [3]int{a[1] + 1, a[2] + 1, a[0] + 1}
		}
		order = append(order, [3]int{-1, -1, 63})
	case strings.HasPrefix(setting, "$5$"):
		mk = sha256.New
		for i, a := 0, [3]int{0, 10, 20}; i < 10; i++ {
			order = append(order, a)
			a = [3]int{a[2] + 1, a[0] + 1, a[1] + 1}
		}
		order = append(order, [3]int{-1, 31, 30})
	default:
		return ""
	}
	prefix, rest := setting[:3], setting[3:]
	rounds := 5000
	if r, after, ok := strings.Cut(rest, "$"); ok && strings.HasPrefix(r, "rounds=") {
		n, err := strconv.Atoi(r[len("rounds="):])
		if err != nil {
			return ""
		}
		rounds = min(max(n, 1000), 999999999)
		prefix += "rounds=" + strconv.Itoa(rounds) + "$"
		rest = after
	}
	salt, _, _ := strings.Cut(rest, "$")
	if len(salt) > 16 {
		salt = salt[:16]
	}

	p, s := []byte(pass), []byte(salt)
	sum := func(parts ...[]byte) []byte {
		h := mk()
		for _, b := range parts {
			h.Write(b)
		}
		return h.Sum(nil)
	}
	fill := func(d []byte, n int) []byte {
		out := make([]byte, 0, n+len(d))
		for len(out) < n {
			out = append(out, d...)
		}
		return out[:n]
	}

	b := sum(p, s, p)
	h := mk()
	h.Write(p)
	h.Write(s)
	h.Write(fill(b, len(p)))
	for n := len(p); n > 0; n >>= 1 {
		if n&1 != 0 {
			h.Write(b)
		} else {
			h.Write(p)
		}
	}
	a := h.Sum(nil)

	h = mk()
	for range p {
		h.Write(p)
	}
	pb := fill(h.Sum(nil), len(p))
	h = mk()
	for i := 0; i < 16+int(a[0]); i++ {
		h.Write(s)
	}
	sb := fill(h.Sum(nil), len(s))

	for i := range rounds {
		h := mk()
		if i&1 != 0 {
			h.Write(pb)
		} else {
			h.Write(a)
		}
		if i%3 != 0 {
			h.Write(sb)
		}
		if i%7 != 0 {
			h.Write(pb)
		}
		if i&1 != 0 {
			h.Write(a)
		} else {
			h.Write(pb)
		}
		a = h.Sum(nil)
	}

	var out strings.Builder
	at := func(i int) uint {
		if i < 0 {
			return 0
		}
		return uint(a[i])
	}
	for _, o := range order {
		v, n := at(o[0])<<16|at(o[1])<<8|at(o[2]), 4
		if o[0] < 0 {
			n = 3
			if o[1] < 0 {
				n = 2
			}
		}
		for ; n > 0; n-- {
			out.WriteByte(b64[v&63])
			v >>= 6
		}
	}
	return prefix + salt + "$" + out.String()
}
