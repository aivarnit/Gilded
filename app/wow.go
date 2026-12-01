package main

import (
	"os"
	"path/filepath"
	"regexp"
	"runtime"
	"strings"
)

// NormalizeWowPath accepts the WoW folder, its _forever_ folder, or the AddOns folder
// (with or without \Gilded) and returns the "World of Warcraft" folder, or "" if it
// doesn't look like a WoW: Forever install.
func NormalizeWowPath(p string) string {
	p = strings.TrimSpace(strings.Trim(p, `"`))
	if p == "" {
		return ""
	}
	p = filepath.Clean(p)
	for i := 0; i < 5 && p != "" && p != filepath.Dir(p); i++ {
		if isDir(filepath.Join(p, "_forever_")) {
			return p
		}
		p = filepath.Dir(p)
	}
	return ""
}

func AddonsDir(wow string) string {
	return filepath.Join(wow, "_forever_", "Interface", "AddOns")
}

func isDir(p string) bool {
	st, err := os.Stat(p)
	return err == nil && st.IsDir()
}

var productDBPath = regexp.MustCompile(`[A-Za-z]:[\\/][^\x00-\x1f"*?<>|]{0,200}?World of Warcraft`)

// FindWow looks in the Battle.net launcher's install list and the usual folders on every
// drive. Returns every WoW: Forever install it finds.
func FindWow() []string {
	var candidates []string
	if runtime.GOOS == "windows" {
		// Battle.net keeps install locations in product.db
		pd := filepath.Join(os.Getenv("ProgramData"), "Battle.net", "Agent", "product.db")
		if b, err := os.ReadFile(pd); err == nil {
			for _, m := range productDBPath.FindAllString(string(b), -1) {
				candidates = append(candidates, filepath.FromSlash(m))
			}
		}
		for d := 'C'; d <= 'Z'; d++ {
			root := string(d) + `:\`
			if !isDir(root) {
				continue
			}
			for _, sub := range []string{"World of Warcraft", `Program Files (x86)\World of Warcraft`,
				`Program Files\World of Warcraft`, `Games\World of Warcraft`, `Blizzard\World of Warcraft`,
				`Battle.net\World of Warcraft`, `Program Files (x86)\Battle.net\World of Warcraft`} {
				candidates = append(candidates, filepath.Join(root, sub))
			}
		}
	}
	seen := map[string]bool{}
	var found []string
	for _, c := range candidates {
		if w := NormalizeWowPath(c); w != "" && !seen[strings.ToLower(w)] {
			seen[strings.ToLower(w)] = true
			found = append(found, w)
		}
	}
	return found
}
