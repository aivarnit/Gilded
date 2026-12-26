package main

import (
	"archive/zip"
	"bytes"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"log"
	"net/http"
	"strings"
	"time"
)

const maxAddonBytes = 64 << 20 // far above the real size; stops a broken download filling the disk

// download GETs a whole file, up to limit bytes.
func download(url, userAgent string, limit int64) ([]byte, error) {
	req, err := http.NewRequest("GET", url, nil)
	if err != nil {
		return nil, err
	}
	req.Header.Set("User-Agent", userAgent)
	resp, err := httpClient.Do(req)
	if err != nil {
		return nil, fmt.Errorf("couldn't reach GitHub: %w", err)
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return nil, fmt.Errorf("download failed: HTTP %d", resp.StatusCode)
	}
	b, err := io.ReadAll(io.LimitReader(resp.Body, limit+1))
	if err != nil {
		return nil, fmt.Errorf("download was cut off: %w", err)
	}
	if int64(len(b)) > limit {
		return nil, errors.New("download is larger than expected")
	}
	return b, nil
}

// readAddonZip unpacks Gilded.zip in memory. Only paths inside Gilded/ are accepted, and the
// whole archive is read before anything is written, so a bad download changes nothing.
func readAddonZip(b []byte) (addonFiles, error) {
	zr, err := zip.NewReader(bytes.NewReader(b), int64(len(b)))
	if err != nil {
		return nil, fmt.Errorf("the downloaded addon is not a valid zip: %w", err)
	}
	files, left := addonFiles{}, int64(maxAddonBytes)
	for _, f := range zr.File {
		if f.FileInfo().IsDir() {
			continue
		}
		if !fs.ValidPath(f.Name) || !strings.HasPrefix(f.Name, "Gilded/") || strings.ContainsAny(f.Name, `\:`) {
			return nil, fmt.Errorf("the downloaded addon has an unexpected file: %q", f.Name)
		}
		r, err := f.Open()
		if err != nil {
			return nil, err
		}
		data, err := io.ReadAll(io.LimitReader(r, left+1))
		r.Close()
		if err != nil {
			return nil, fmt.Errorf("the downloaded addon is damaged: %w", err)
		}
		if left -= int64(len(data)); left < 0 {
			return nil, errors.New("the downloaded addon is larger than expected")
		}
		files[f.Name] = data
	}
	if files.version() == "" {
		return nil, errors.New("the downloaded addon has no version")
	}
	return files, nil
}

// SyncAddon installs the newest published addon (no new launcher needed), then the newest
// prices, so one /reload in game loads everything.
func (a *App) SyncAddon() error {
	return a.run(func() error {
		wow := NormalizeWowPath(a.cfg.WowPath)
		if wow == "" {
			return errNoWow
		}
		addonMsg, reload, err := a.updateAddon(AddonsDir(wow))
		if err != nil {
			return fmt.Errorf("couldn't update the addon: %w", err)
		}
		err = a.doSync(false)
		a.cfg.LastCheck = time.Now().Unix()
		_ = a.cfg.Save()
		if err != nil {
			return fmt.Errorf("%s But prices didn't update: %w", addonMsg, err)
		}
		a.mu.Lock()
		prices, _, newPrices := strings.Cut(a.lastResult, " Type /reload")
		a.lastResult = addonMsg + " " + prices
		if reload || newPrices {
			a.lastResult += " Type /reload in game to load it all."
		}
		a.mu.Unlock()
		return nil
	})
}

// updateAddon reports what it did and whether the game needs a /reload to see it.
func (a *App) updateAddon(addons string) (msg string, reload bool, err error) {
	b, err := download(a.cfg.AddonURL(), a.userAgent(), maxAddonBytes)
	if err != nil {
		return "", false, err
	}
	files, err := readAddonZip(b)
	if err != nil {
		return "", false, err
	}
	// Right after a release the published zip can lag behind the copy inside this app
	if newerVersion(BundledAddonVersion(), files.version()) {
		if files, err = bundledAddon(); err != nil {
			return "", false, err
		}
	}
	installed, latest := InstalledAddonVersion(addons), files.version()
	if installed != "" && installed != "unknown" && newerVersion(installed, latest) {
		return "The addon is up to date (v" + installed + ").", false, nil
	}
	// Compare the files, not just the version: fixes are often published under the same version
	changed, err := files.install(addons)
	if err != nil {
		return "", false, err
	}
	log.Printf("addon sync: %s (was %q), %d files changed", latest, installed, changed)
	switch {
	case installed == "":
		return "Addon v" + latest + " installed. (Restart WoW if Gilded doesn't show up after a reload.)", true, nil
	case changed == 0:
		return "The addon is up to date (v" + latest + ").", false, nil
	case installed == latest:
		return "Addon updated to the newest build of v" + latest + ".", true, nil
	}
	return "Addon updated to v" + latest + ".", true, nil
}
