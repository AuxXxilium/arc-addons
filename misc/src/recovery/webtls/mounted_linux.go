package webtls

import (
	"path/filepath"
	"syscall"
)

// mounted is whether a file system of its own is at dir. An empty dir where
// the partition should be is in the loader's memory: what is written there
// is gone with the next start, and hidden by a mount that comes later.
func mounted(dir string) bool {
	var d, up syscall.Stat_t
	return syscall.Stat(dir, &d) == nil && syscall.Stat(filepath.Dir(dir), &up) == nil && d.Dev != up.Dev
}
