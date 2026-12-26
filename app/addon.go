package main

import (
	"bytes"
	"io/fs"
	"os"
	"path/filepath"
	"regexp"
	"sort"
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

// addonFiles is a copy of the addon in memory: "Gilded/Core.lua" -> contents.
type addonFiles map[string][]byte

const tocPath = "Gilded/Gilded.toc"

func (f addonFiles) version() string {
	if m := tocVersion.FindSubmatch(f[tocPath]); m != nil {
		return string(m[1])
	}
	return ""
}

func bundledAddon() (addonFiles, error) {
	files := addonFiles{}
	err := fs.WalkDir(gilded.AddonFS, "Gilded", func(path string, d fs.DirEntry, err error) error {
		if err != nil || d.IsDir() {
			return err
		}
		files[path], err = gilded.AddonFS.ReadFile(path)
		return err
	})
	return files, err
}

// install writes the files that differ into the AddOns folder and returns how many it wrote.
// It keeps an existing Data\SyncData.lua and Data\HistoryData.lua (your prices) and never
// touches your saved data, which WoW keeps in the WTF folder.
func (f addonFiles) install(addons string) (int, error) {
	paths := make([]string, 0, len(f))
	for p := range f {
		if p != tocPath {
			paths = append(paths, p)
		}
	}
	sort.Strings(paths)
	// the .toc goes last: it carries the version, so an interrupted install is retried
	paths = append(paths, tocPath)
	changed := 0
	for _, path := range paths {
		dst := filepath.Join(addons, filepath.FromSlash(path))
		old, err := os.ReadFile(dst)
		if err == nil && (bytes.Equal(old, f[path]) || path == "Gilded/Data/SyncData.lua" || path == "Gilded/Data/HistoryData.lua") {
			continue
		}
		if err := os.MkdirAll(filepath.Dir(dst), 0o755); err != nil {
			return changed, err
		}
		tmp := dst + ".tmp"
		if err := os.WriteFile(tmp, f[path], 0o644); err != nil {
			return changed, err
		}
		if err := os.Rename(tmp, dst); err != nil {
			return changed, err
		}
		changed++
	}
	return changed, nil
}

// InstallAddon copies the addon that ships inside this app into AddOns\Gilded.
func InstallAddon(addons string) error {
	files, err := bundledAddon()
	if err != nil {
		return err
	}
	_, err = files.install(addons)
	return err
}
