package main

import (
	"compress/gzip"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"time"
)

// Feed is the shared auction data published hourly by the "price feed" GitHub Action.
type Feed struct {
	Format      int                  `json:"format"`
	Time        int64                `json:"time"`
	Region      string               `json:"region"`
	Ruleset     int                  `json:"ruleset"`
	RulesetName string               `json:"rulesetName"`
	SalesSince  int64                `json:"salesSince"` // when sales tracking started (0 = not tracked)
	NamedSince  int64                `json:"namedSince"` // the same for gear by name
	Houses      map[string]FeedHouse `json:"houses"`
	VendorSell  map[string]float64   `json:"vendorSell"`
	Recipes     map[string]Recipe    `json:"recipes"`
}

type FeedHouse struct {
	Name  string               `json:"name"`
	Items map[string][]float64 `json:"items"` // min, market, qty, flipQty, flipProfit[, soldLastHour, soldLast24h]
	Named map[string][]float64 `json:"named"` // gear by name ("of the Bear"): the same columns, then the second cheapest price
}

type Recipe struct {
	N  string    `json:"n"`
	P  string    `json:"p"`
	O  int64     `json:"o"`
	OQ float64   `json:"oq"`
	R  []float64 `json:"r"`
}

var errNotModified = errors.New("not modified")

var httpClient = &http.Client{Timeout: 3 * time.Minute}

// DownloadFeed fetches the feed. With a matching etag it returns errNotModified.
func DownloadFeed(url, etag, userAgent string) (*Feed, string, error) {
	req, err := http.NewRequest("GET", url, nil)
	if err != nil {
		return nil, "", err
	}
	req.Header.Set("User-Agent", userAgent)
	if etag != "" {
		req.Header.Set("If-None-Match", etag)
	}
	resp, err := httpClient.Do(req)
	if err != nil {
		return nil, "", fmt.Errorf("couldn't reach GitHub: %w", err)
	}
	defer resp.Body.Close()
	switch {
	case resp.StatusCode == http.StatusNotModified:
		return nil, etag, errNotModified
	case resp.StatusCode == http.StatusNotFound:
		return nil, "", errors.New("no price feed has been published for this region yet. If you run this Gilded repo yourself, set up the price feed (see the README)")
	case resp.StatusCode != http.StatusOK:
		return nil, "", fmt.Errorf("feed download failed: HTTP %d", resp.StatusCode)
	}
	feed, err := ParseFeed(resp.Body)
	if err != nil {
		return nil, "", err
	}
	return feed, resp.Header.Get("ETag"), nil
}

func ParseFeed(r io.Reader) (*Feed, error) {
	gz, err := gzip.NewReader(r)
	if err != nil {
		return nil, fmt.Errorf("feed is not valid gzip: %w", err)
	}
	defer gz.Close()
	var f Feed
	if err := json.NewDecoder(gz).Decode(&f); err != nil {
		return nil, fmt.Errorf("feed is not valid JSON: %w", err)
	}
	if f.Format != 1 {
		return nil, fmt.Errorf("feed format %d is newer than this app understands; please update the Gilded app", f.Format)
	}
	if len(f.Houses) == 0 {
		return nil, errors.New("feed has no auction houses")
	}
	return &f, nil
}
