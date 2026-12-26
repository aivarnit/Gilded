package main

import (
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"log"
	"os"
	"strings"
	"time"
)

const (
	exeAsset  = "Gilded.exe"
	sumsAsset = "SHA256SUMS.txt"
	maxExe    = 200 << 20
)

type release struct {
	Tag    string `json:"tag_name"`
	URL    string `json:"html_url"`
	Assets []struct {
		Name string `json:"name"`
		URL  string `json:"browser_download_url"`
	} `json:"assets"`
}

func (r *release) asset(name string) string {
	for _, a := range r.Assets {
		if a.Name == name {
			return a.URL
		}
	}
	return ""
}

// latestRelease looks up the repo's latest release (the feed release is a prerelease, so it
// never counts) and remembers it for the "new version" banner.
func (a *App) latestRelease() (*release, error) {
	b, err := download(a.cfg.LatestReleaseURL(), a.userAgent(), 4<<20)
	if err != nil {
		return nil, err
	}
	var rel release
	if err := json.Unmarshal(b, &rel); err != nil || rel.Tag == "" {
		return nil, errors.New("GitHub's answer about the latest release made no sense")
	}
	a.mu.Lock()
	a.latestApp, a.latestURL = rel.Tag, rel.URL
	a.mu.Unlock()
	a.changed()
	return &rel, nil
}

// SyncLauncher replaces this program with the latest release and restarts it.
func (a *App) SyncLauncher() error {
	return a.run(func() error {
		if a.restart == nil || version == "dev" {
			return errors.New("this copy of the launcher can't update itself (development build)")
		}
		rel, err := a.latestRelease()
		if err != nil {
			return fmt.Errorf("couldn't check for a new launcher: %w", err)
		}
		if !newerVersion(rel.Tag, version) {
			a.setResult("The launcher is up to date (v" + version + ").")
			return nil
		}
		exe, err := a.exePath()
		if err != nil {
			return err
		}
		b, err := a.downloadLauncher(rel)
		if err != nil {
			return fmt.Errorf("couldn't download the new launcher: %w", err)
		}
		if err := swapExe(exe, b); err != nil {
			return fmt.Errorf("couldn't replace Gilded.exe (%w). Download it from the Releases page instead", err)
		}
		log.Printf("launcher updated from %s to %s", version, rel.Tag)
		a.setResult("Launcher updated to " + rel.Tag + ". Restarting...")
		// give the window a moment to show the message
		time.AfterFunc(restartDelay, func() { a.restart(exe) })
		return nil
	})
}

var restartDelay = 1500 * time.Millisecond

func (a *App) downloadLauncher(rel *release) ([]byte, error) {
	exeURL, sumsURL := rel.asset(exeAsset), rel.asset(sumsAsset)
	if exeURL == "" || sumsURL == "" {
		return nil, errors.New("release " + rel.Tag + " has no " + exeAsset + " or checksum yet; try again in a few minutes")
	}
	sums, err := download(sumsURL, a.userAgent(), 1<<20)
	if err != nil {
		return nil, err
	}
	want := ""
	for _, line := range strings.Split(string(sums), "\n") {
		if f := strings.Fields(line); len(f) == 2 && strings.TrimPrefix(f[1], "*") == exeAsset {
			want = strings.ToLower(f[0])
		}
	}
	b, err := download(exeURL, a.userAgent(), maxExe)
	if err != nil {
		return nil, err
	}
	if got := sha256.Sum256(b); hex.EncodeToString(got[:]) != want {
		return nil, errors.New("the file doesn't match its published checksum, so it was not installed")
	}
	return b, nil
}

// swapExe puts new contents at exe. Windows won't overwrite a running program but does allow
// renaming it, so the old one steps aside and removeOldExe deletes it on the next start.
func swapExe(exe string, b []byte) error {
	next, old := exe+".new", exe+".old"
	if err := os.WriteFile(next, b, 0o755); err != nil {
		return err
	}
	_ = os.Remove(old)
	if err := os.Rename(exe, old); err != nil {
		_ = os.Remove(next)
		return err
	}
	if err := os.Rename(next, exe); err != nil {
		_ = os.Rename(old, exe) // put the working copy back
		_ = os.Remove(next)
		return err
	}
	return nil
}

// removeOldExe clears what swapExe left behind. The old program may still be closing.
func removeOldExe(exe string) {
	for i := 0; i < 10; i++ {
		if err := os.Remove(exe + ".old"); err == nil || os.IsNotExist(err) {
			return
		}
		time.Sleep(time.Second)
	}
}
