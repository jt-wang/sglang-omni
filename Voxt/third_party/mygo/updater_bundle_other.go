//go:build !unix && !js

package mygo

// Only the macOS startup path calls this.
func cleanBundleLeftovers(string) {}
