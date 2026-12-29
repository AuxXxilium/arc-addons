package webtls

import (
	"os"
	"path/filepath"
	"strings"
)

// outside is whether a browser elsewhere can come in on this interface: a
// network card, or a bond, a bridge or a VLAN on one. The bridges of Docker
// and the like come and go with addresses nobody opens the page on, and each
// would ask for another certificate. sys is /sys/class/net. What cannot be
// told counts as a card.
func outside(sys, name string) bool {
	return onCard(sys, name, 5)
}

func onCard(sys, name string, deep int) bool {
	dir, err := filepath.EvalSymlinks(filepath.Join(sys, name))
	if err != nil || !strings.Contains(filepath.ToSlash(dir), "/devices/virtual/") {
		return true
	}
	b, _ := os.ReadFile(filepath.Join(dir, "uevent"))
	kind := ""
	for _, l := range strings.Split(string(b), "\n") {
		if v, ok := strings.CutPrefix(l, "DEVTYPE="); ok {
			kind = v
		}
	}
	if deep == 0 || kind != "bond" && kind != "bridge" && kind != "vlan" {
		return false
	}
	below, _ := filepath.Glob(filepath.Join(dir, "lower_*"))
	for _, l := range below {
		if onCard(sys, strings.TrimPrefix(filepath.Base(l), "lower_"), deep-1) {
			return true
		}
	}
	return false
}
