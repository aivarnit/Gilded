package main

import (
	"io/fs"
	"os"
	"path/filepath"
	"regexp"
	"strconv"
	"strings"

	gilded "github.com/aivarnit/gilded"
)

var tocVersion = regexp.MustCompile(`(?m)^## Version:\s*(\S+)`)

func BundledAddonVersion() string {
	b, err := gilded.AddonFS.ReadFile("Gilded/Gilded.toc")
	if err != nil {
		return ""
	}
	if m := tocVersion.FindSubmatch(b); m != nil {
		return string(m[1])
	}
	return ""
}

// InstalledAddonVersion returns "" when the addon isn't installed.
func InstalledAddonVersion(addons string) string {
	b, err := os.ReadFile(filepath.Join(addons, "Gilded", "Gilded.toc"))
	if err != nil {
		return ""
	}
	if m := tocVersion.FindSubmatch(b); m != nil {
		return string(m[1])
	}
	return "unknown"
}

// newerVersion reports whether a > b for dotted versions like 1.10.2.
func newerVersion(a, b string) bool {
	pa, pb := strings.Split(strings.TrimPrefix(a, "v"), "."), strings.Split(strings.TrimPrefix(b, "v"), ".")
	for i := 0; i < len(pa) || i < len(pb); i++ {
		var x, y int
		if i < len(pa) {
			x, _ = strconv.Atoi(pa[i])
		}
		if i < len(pb) {
			y, _ = strconv.Atoi(pb[i])
		}
		if x != y {
			return x > y
		}
	}
	return false
}

// InstallAddon copies the bundled addon into AddOns\Gilded. It keeps an existing
// Data\SyncData.lua and Data\HistoryData.lua (your prices) and never touches your saved data, which WoW keeps
// in the WTF folder.
func InstallAddon(addons string) error {
	if !isDir(addons) {
		if err := os.MkdirAll(addons, 0o755); err != nil {
			return err
		}
	}
	return fs.WalkDir(gilded.AddonFS, "Gilded", func(path string, d fs.DirEntry, err error) error {
		if err != nil {
			return err
		}
		dst := filepath.Join(addons, filepath.FromSlash(path))
		if d.IsDir() {
			return os.MkdirAll(dst, 0o755)
		}
		if path == "Gilded/Data/SyncData.lua" || path == "Gilded/Data/HistoryData.lua" {
			if _, err := os.Stat(dst); err == nil {
				return nil
			}
		}
		b, err := gilded.AddonFS.ReadFile(path)
		if err != nil {
			return err
		}
		tmp := dst + ".tmp"
		if err := os.WriteFile(tmp, b, 0o644); err != nil {
			return err
		}
		return os.Rename(tmp, dst)
	})
}
