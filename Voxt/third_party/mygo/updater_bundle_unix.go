//go:build unix

package mygo

import (
	"log"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"syscall"
)

func cleanBundleLeftovers(target string) {
	dir := filepath.Dir(target)
	entries, err := os.ReadDir(dir)
	if err != nil {
		log.Printf("mygo: looking for old app bundles: %v", err)
		return
	}
	prefix := "." + filepath.Base(target) + ".old-"
	for _, entry := range entries {
		suffix, ok := strings.CutPrefix(entry.Name(), prefix)
		if !ok {
			continue
		}
		pidText, counter, numbered := strings.Cut(suffix, "-")
		if numbered {
			n, err := strconv.ParseUint(counter, 10, 64)
			if err != nil || n == 0 {
				continue
			}
		}
		pid, err := strconv.ParseUint(pidText, 10, 31)
		if err != nil || pid == 0 || int(pid) == os.Getpid() || syscall.Kill(int(pid), 0) != syscall.ESRCH {
			continue
		}
		if err := os.RemoveAll(filepath.Join(dir, entry.Name())); err != nil {
			log.Printf("mygo: removing old app bundle: %v", err)
		}
	}
}
