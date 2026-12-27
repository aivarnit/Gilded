package main

import (
	"encoding/json"
	"errors"
	"fmt"
	"log"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"time"
)

// version is set at build time: -ldflags "-X main.version=1.2.0"
var version = "dev"

type HouseInfo struct {
	ID    string `json:"id"`
	Name  string `json:"name"`
	Items int    `json:"items"`
}

type App struct {
	cfg *Config

	mu          sync.Mutex
	syncing     bool
	lastError   string
	lastResult  string
	lastWrite   int64
	houses      []HouseInfo
	latestApp   string
	latestURL   string
	onChange    func() // shell hook (tray tooltip)
	showWindow  func()
	syncTrigger chan bool
}

func NewApp(cfg *Config) *App {
	return &App{cfg: cfg, syncTrigger: make(chan bool, 1)}
}

func (a *App) userAgent() string { return "GildedApp/" + version }

func (a *App) addonsDir() string {
	if a.cfg.WowPath == "" {
		return ""
	}
	return AddonsDir(a.cfg.WowPath)
}

func (a *App) syncDataPath() string {
	return filepath.Join(a.addonsDir(), "Gilded", "Data", "SyncData.lua")
}

func (a *App) changed() {
	if a.onChange != nil {
		a.onChange()
	}
}

// EnsureWow fills in the WoW folder automatically the first time.
func (a *App) EnsureWow() {
	if a.cfg.WowPath != "" && NormalizeWowPath(a.cfg.WowPath) != "" {
		return
	}
	if found := FindWow(); len(found) > 0 {
		a.cfg.WowPath = found[0]
		_ = a.cfg.Save()
	}
}

// Sync downloads the feed (if new) and writes SyncData.lua. force ignores the ETag.
func (a *App) Sync(force bool) error {
	a.mu.Lock()
	if a.syncing {
		a.mu.Unlock()
		return errors.New("a sync is already running")
	}
	a.syncing = true
	a.lastError = ""
	a.mu.Unlock()
	a.changed()

	err := a.doSync(force)

	a.mu.Lock()
	a.syncing = false
	if err != nil {
		a.lastError = err.Error()
	}
	a.mu.Unlock()
	a.cfg.LastCheck = time.Now().Unix()
	_ = a.cfg.Save()
	a.changed()
	return err
}

func (a *App) doSync(force bool) error {
	wow := NormalizeWowPath(a.cfg.WowPath)
	if wow == "" {
		return errors.New("WoW: Forever folder not set. Pick it in Settings")
	}
	addons := AddonsDir(wow)
	if a.cfg.AutoUpdateAddon {
		installed := InstalledAddonVersion(addons)
		if installed == "" || newerVersion(BundledAddonVersion(), installed) {
			if err := InstallAddon(addons); err != nil {
				return fmt.Errorf("couldn't install the addon: %w", err)
			}
			log.Printf("installed addon %s (was %q)", BundledAddonVersion(), installed)
		}
	}
	if InstalledAddonVersion(addons) == "" {
		return errors.New("the Gilded addon isn't installed. Click Install addon")
	}
	// history is a bonus: a problem with it never stops the prices
	gotHistory, err := a.syncHistory(force)
	if err != nil {
		log.Printf("price history: %v", err)
	}
	etag := a.cfg.ETag
	if force {
		etag = ""
	}
	if _, err := os.Stat(a.syncDataPath()); err != nil || !a.syncDataIsOurs() {
		etag = "" // file missing or still the placeholder: always rewrite
	}
	feed, newTag, err := DownloadFeed(a.cfg.FeedURL(), etag, a.userAgent())
	if errors.Is(err, errNotModified) {
		a.mu.Lock()
		a.lastResult = "Prices are up to date."
		if gotHistory {
			a.lastResult = "Price history updated. Type /reload in game to load it."
		}
		a.mu.Unlock()
		return nil
	}
	if err != nil {
		return err
	}
	a.setHouses(feed)
	if err := WriteSyncData(feed, a.cfg.House, a.syncDataPath()); err != nil {
		return fmt.Errorf("couldn't write prices into the addon: %w", err)
	}
	a.cfg.ETag = newTag
	a.cfg.FeedTime = feed.Time
	a.mu.Lock()
	a.lastWrite = time.Now().Unix()
	a.lastResult = "New prices written. Type /reload in game to load them."
	a.mu.Unlock()
	return nil
}

func (a *App) syncDataIsOurs() bool {
	f, err := os.Open(a.syncDataPath())
	if err != nil {
		return false
	}
	defer f.Close()
	buf := make([]byte, 300)
	n, _ := f.Read(buf)
	s := string(buf[:n])
	return strings.Contains(s, "GildedSyncData = {")
}

func (a *App) setHouses(f *Feed) {
	var hs []HouseInfo
	for _, h := range defaultHouses(f.Region) { // known ones first, grouped by ruleset
		if fh, ok := f.Houses[h.ID]; ok {
			h.Items = len(fh.Items)
			hs = append(hs, h)
		}
	}
	for _, id := range sortedKeys(f.Houses) {
		if h := f.Houses[id]; houseName(f.Region, id, "") == "" {
			hs = append(hs, HouseInfo{ID: id, Name: h.Name, Items: len(h.Items)})
		}
	}
	a.mu.Lock()
	a.houses = hs
	a.mu.Unlock()
}

func (a *App) InstallAddonNow() error {
	wow := NormalizeWowPath(a.cfg.WowPath)
	if wow == "" {
		return errors.New("WoW: Forever folder not set. Pick it in Settings")
	}
	if err := InstallAddon(AddonsDir(wow)); err != nil {
		return err
	}
	a.mu.Lock()
	a.lastResult = "Addon " + BundledAddonVersion() + " installed. Restart WoW (or /reload if it was already installed)."
	a.mu.Unlock()
	a.changed()
	return nil
}

// Scheduler checks for a new feed every IntervalMinutes, and on demand.
func (a *App) Scheduler() {
	go a.checkAppUpdate()
	first := time.After(2 * time.Second)
	for {
		interval := time.Duration(a.cfg.IntervalMinutes) * time.Minute
		select {
		case <-first:
			_ = a.Sync(false)
		case force := <-a.syncTrigger:
			_ = a.Sync(force)
		case <-time.After(interval):
			_ = a.Sync(false)
		}
	}
}

func (a *App) TriggerSync(force bool) {
	select {
	case a.syncTrigger <- force:
	default:
	}
}

// checkAppUpdate looks at the repo's latest release (the feed release is a prerelease,
// so it never counts).
func (a *App) checkAppUpdate() {
	for {
		req, _ := http.NewRequest("GET", "https://api.github.com/repos/"+a.cfg.Repo+"/releases/latest", nil)
		req.Header.Set("User-Agent", a.userAgent())
		req.Header.Set("Accept", "application/vnd.github+json")
		if resp, err := httpClient.Do(req); err == nil {
			var rel struct {
				Tag string `json:"tag_name"`
				URL string `json:"html_url"`
			}
			if resp.StatusCode == 200 && json.NewDecoder(resp.Body).Decode(&rel) == nil && rel.Tag != "" {
				a.mu.Lock()
				a.latestApp, a.latestURL = rel.Tag, rel.URL
				a.mu.Unlock()
				a.changed()
			}
			resp.Body.Close()
		}
		time.Sleep(12 * time.Hour)
	}
}

type Status struct {
	Version          string      `json:"version"`
	UpdateAvailable  string      `json:"updateAvailable"`
	UpdateURL        string      `json:"updateUrl"`
	WowPath          string      `json:"wowPath"`
	WowOK            bool        `json:"wowOk"`
	AddonInstalled   string      `json:"addonInstalled"`
	AddonBundled     string      `json:"addonBundled"`
	Region           string      `json:"region"`
	House            string      `json:"house"`
	Houses           []HouseInfo `json:"houses"`
	FeedTime         int64       `json:"feedTime"`
	LastCheck        int64       `json:"lastCheck"`
	LastWrite        int64       `json:"lastWrite"`
	Syncing          bool        `json:"syncing"`
	LastError        string      `json:"lastError"`
	LastResult       string      `json:"lastResult"`
	IntervalMinutes  int         `json:"intervalMinutes"`
	AutoUpdateAddon  bool        `json:"autoUpdateAddon"`
	StartWithWindows bool        `json:"startWithWindows"`
	CanAutostart     bool        `json:"canAutostart"`
	FeedURL          string      `json:"feedUrl"`
	Now              int64       `json:"now"`
}

func (a *App) Status() Status {
	a.mu.Lock()
	defer a.mu.Unlock()
	wow := NormalizeWowPath(a.cfg.WowPath)
	st := Status{
		Version: version, WowPath: a.cfg.WowPath, WowOK: wow != "",
		AddonBundled: BundledAddonVersion(), Region: a.cfg.Region, House: a.cfg.House,
		Houses: a.houses, FeedTime: a.cfg.FeedTime, LastCheck: a.cfg.LastCheck, LastWrite: a.lastWrite,
		Syncing: a.syncing, LastError: a.lastError, LastResult: a.lastResult,
		IntervalMinutes: a.cfg.IntervalMinutes, AutoUpdateAddon: a.cfg.AutoUpdateAddon,
		StartWithWindows: a.cfg.StartWithWindows, CanAutostart: autostartSupported(),
		FeedURL: a.cfg.FeedURL(), Now: time.Now().Unix(),
	}
	if len(st.Houses) == 0 { // nothing downloaded since the app started
		st.Houses = defaultHouses(a.cfg.Region)
	}
	if wow != "" {
		st.AddonInstalled = InstalledAddonVersion(AddonsDir(wow))
	}
	if a.latestApp != "" && version != "dev" && newerVersion(a.latestApp, version) {
		st.UpdateAvailable, st.UpdateURL = a.latestApp, a.latestURL
	}
	return st
}

// TrayText is a one-line summary for the tray tooltip.
func (a *App) TrayText() string {
	st := a.Status()
	switch {
	case st.Syncing:
		return "Gilded: syncing..."
	case st.LastError != "":
		return "Gilded: " + truncate(st.LastError, 100)
	case st.FeedTime > 0:
		return "Gilded: prices from " + ago(st.FeedTime)
	}
	return "Gilded"
}

func truncate(s string, n int) string {
	if len(s) <= n {
		return s
	}
	return s[:n-3] + "..."
}

func ago(t int64) string {
	d := time.Since(time.Unix(t, 0))
	switch {
	case d < time.Minute:
		return "just now"
	case d < time.Hour:
		return fmt.Sprintf("%dm ago", int(d.Minutes()))
	case d < 48*time.Hour:
		return fmt.Sprintf("%dh ago", int(d.Hours()))
	}
	return fmt.Sprintf("%dd ago", int(d.Hours()/24))
}
