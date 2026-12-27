package main

import (
	"bufio"
	"compress/gzip"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"os"
	"path/filepath"
	"regexp"
	"strconv"
	"strings"
	"time"
)

// History is the daily price history published next to the feed. Each item's days are one
// packed string that only the addon unpacks (see gilded_sync.py).
type History struct {
	Format int                     `json:"format"`
	Time   int64                   `json:"time"`
	Houses map[string]HistoryHouse `json:"houses"`
}

type HistoryHouse struct {
	Items map[string]string `json:"items"`
}

const (
	historyEvery     = 20 * time.Hour // it gains one day per day
	historyDaysOne   = 30             // when one auction house is picked
	historyDaysAll   = 14             // all houses: keep the file small
	historyDaysNamed = 7              // all houses, gear by name: there are three times as many
	namedKey         = 1 << 20        // keys from here on are gear by name (see gilded_sync.py)
)

// packedDays is the only text allowed into the Lua file.
var packedDays = regexp.MustCompile(`^[0-9a-z.;]*$`)

func (a *App) historyPath() string {
	return filepath.Join(a.addonsDir(), "Gilded", "Data", "HistoryData.lua")
}

func fileHas(path, text string) bool {
	f, err := os.Open(path)
	if err != nil {
		return false
	}
	defer f.Close()
	buf := make([]byte, 400)
	n, _ := io.ReadFull(f, buf)
	return strings.Contains(string(buf[:n]), text)
}

// syncHistory refreshes HistoryData.lua about once a day. It reports whether it wrote one.
func (a *App) syncHistory(force bool) (bool, error) {
	fresh := time.Since(time.Unix(a.cfg.HistoryAt, 0)) < historyEvery
	if !force && fresh && a.cfg.HistoryHouse == a.cfg.House && fileHas(a.historyPath(), "GildedHistoryData = {") {
		return false, nil
	}
	req, err := http.NewRequest("GET", a.cfg.HistoryURL(), nil)
	if err != nil {
		return false, err
	}
	req.Header.Set("User-Agent", a.userAgent())
	resp, err := httpClient.Do(req)
	if err != nil {
		return false, err
	}
	defer resp.Body.Close()
	if resp.StatusCode == http.StatusNotFound {
		return false, nil // this feed doesn't publish history yet
	}
	if resp.StatusCode != http.StatusOK {
		return false, fmt.Errorf("history download failed: HTTP %d", resp.StatusCode)
	}
	gz, err := gzip.NewReader(resp.Body)
	if err != nil {
		return false, err
	}
	defer gz.Close()
	var h History
	if err := json.NewDecoder(gz).Decode(&h); err != nil {
		return false, err
	}
	if h.Format != 1 {
		return false, fmt.Errorf("history format %d is newer than this app understands", h.Format)
	}
	if err := WriteHistoryData(&h, a.cfg.House, a.historyPath()); err != nil {
		return false, err
	}
	a.cfg.HistoryAt = time.Now().Unix()
	a.cfg.HistoryHouse = a.cfg.House
	return true, nil
}

func lastDays(packed string, keep int) string {
	parts := strings.Split(packed, ";")
	if len(parts) > keep {
		parts = parts[len(parts)-keep:]
	}
	return strings.Join(parts, ";")
}

// WriteHistoryData writes Gilded/Data/HistoryData.lua like write_history_lua in gilded_sync.py.
func WriteHistoryData(h *History, house, path string) error {
	keep := historyDaysOne
	if house == "all" || house == "" {
		house, keep = "all", historyDaysAll
	}
	tmp := path + ".tmp"
	file, err := os.Create(tmp)
	if err != nil {
		return err
	}
	w := bufio.NewWriterSize(file, 1<<20)
	fmt.Fprint(w, "-- Daily price history, written by the Gilded app. Do not edit; it is replaced daily.\n")
	fmt.Fprintf(w, "GildedHistoryData = { version = 1, time = %d, houses = {} }\n", h.Time)
	for _, hid := range sortedKeys(h.Houses) {
		if !isNumericKey(hid) || (house != "all" && house != hid) {
			continue
		}
		// one function per house keeps each under Lua's limit on constants
		fmt.Fprintf(w, "GildedHistoryData.houses[%s] = (function() return {\n", hid)
		items := h.Houses[hid].Items
		for _, id := range sortedKeys(items) {
			if isNumericKey(id) && packedDays.MatchString(items[id]) {
				days := keep
				if n, _ := strconv.ParseInt(id, 10, 64); n >= namedKey && house == "all" {
					days = historyDaysNamed
				}
				fmt.Fprintf(w, "[%s]=\"%s\",\n", id, lastDays(items[id], days))
			}
		}
		fmt.Fprint(w, "} end)()\n")
	}
	if err := w.Flush(); err != nil {
		file.Close()
		return err
	}
	if err := file.Close(); err != nil {
		return err
	}
	return os.Rename(tmp, path)
}
