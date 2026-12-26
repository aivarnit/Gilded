package main

import (
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"os"
	"path/filepath"
	"sync"
)

// Defaults for the shared feed published by the repo's "price feed" GitHub Action.
const (
	defaultRepo = "aivarnit/Gilded"
)

// Config is saved as JSON in the user's config folder (%APPDATA%\Gilded on Windows).
type Config struct {
	WowPath          string `json:"wowPath"`         // the "World of Warcraft" folder
	Region           string `json:"region"`          // us | eu
	Repo             string `json:"repo"`            // owner/name that publishes the feed and app releases
	House            string `json:"house"`           // "all" or one auction house id (smaller file)
	IntervalMinutes  int    `json:"intervalMinutes"` // how often to check for a new feed
	AutoUpdateAddon  bool   `json:"autoUpdateAddon"` // install the bundled addon when it's newer
	StartWithWindows bool   `json:"startWithWindows"`
	FirstRunDone     bool   `json:"firstRunDone"`

	// bookkeeping
	ETag         string `json:"etag"`
	FeedTime     int64  `json:"feedTime"`
	HistoryAt    int64  `json:"historyAt"`    // when price history was last downloaded
	HistoryHouse string `json:"historyHouse"` // the House setting it was written for
	LastCheck    int64  `json:"lastCheck"`
	Port         int    `json:"port"`
	Token        string `json:"token"`

	mu   sync.Mutex
	path string
}

func configDir() string {
	dir, err := os.UserConfigDir()
	if err != nil {
		dir = "."
	}
	return filepath.Join(dir, "Gilded")
}

func LoadConfig(dir string) *Config {
	c := &Config{
		Region:          "us",
		Repo:            defaultRepo,
		House:           "all",
		IntervalMinutes: 15,
		AutoUpdateAddon: true,
		path:            filepath.Join(dir, "config.json"),
	}
	if b, err := os.ReadFile(c.path); err == nil {
		_ = json.Unmarshal(b, c)
	}
	if c.Repo == "" {
		c.Repo = defaultRepo
	}
	if c.IntervalMinutes < 5 {
		c.IntervalMinutes = 5
	}
	if c.Token == "" {
		b := make([]byte, 16)
		_, _ = rand.Read(b)
		c.Token = hex.EncodeToString(b)
	}
	return c
}

func (c *Config) Save() error {
	c.mu.Lock()
	defer c.mu.Unlock()
	if err := os.MkdirAll(filepath.Dir(c.path), 0o755); err != nil {
		return err
	}
	b, err := json.MarshalIndent(c, "", "  ")
	if err != nil {
		return err
	}
	tmp := c.path + ".tmp"
	if err := os.WriteFile(tmp, b, 0o600); err != nil {
		return err
	}
	return os.Rename(tmp, c.path)
}

// feedURLOverride is for tests.
var feedURLOverride string

// historyURLOverride is for tests.
var historyURLOverride string

func (c *Config) HistoryURL() string {
	if historyURLOverride != "" {
		return historyURLOverride
	}
	if feedURLOverride != "" { // tests never touch the real feed
		return feedURLOverride + "-history"
	}
	return "https://github.com/" + c.Repo + "/releases/download/feed/history-" + c.Region + ".json.gz"
}

// addonURLOverride and releaseURLOverride are for tests.
var addonURLOverride, releaseURLOverride string

// AddonURL is the addon the feed workflow rebuilds from the main branch with every price update.
func (c *Config) AddonURL() string {
	if addonURLOverride != "" {
		return addonURLOverride
	}
	return "https://github.com/" + c.Repo + "/releases/download/feed/Gilded.zip"
}

func (c *Config) LatestReleaseURL() string {
	if releaseURLOverride != "" {
		return releaseURLOverride
	}
	return "https://api.github.com/repos/" + c.Repo + "/releases/latest"
}

func (c *Config) FeedURL() string {
	if feedURLOverride != "" {
		return feedURLOverride
	}
	return "https://github.com/" + c.Repo + "/releases/download/feed/feed-" + c.Region + ".json.gz"
}
