//go:build !linux

package webtls

func mounted(string) bool { return false }
