package main

import (
	"bytes"
	"compress/gzip"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func sampleFeed() *Feed {
	return &Feed{
		Format: 1, Time: 1796150000, Region: "us", Ruleset: 2, RulesetName: `Normal "PvE"`, SalesSince: 1796000000,
		Houses: map[string]FeedHouse{
			"110": {Name: "Alliance", Items: map[string][]float64{"2589": {8, 10, 120, 20, 100, 12.5, 240}, "9999": {300, 300, 1, 1, 200}}},
			"111": {Name: "Horde", Items: map[string][]float64{"2589": {20, 20, 5, 0, 0}}},
		},
		VendorSell: map[string]float64{"2589": 13, "9999": 500},
		Recipes:    map[string]Recipe{"1": {N: "Linen Shirt", P: "Tailoring", O: 2570, OQ: 1, R: []float64{2996, 1, 2320, 1}}},
	}
}

func gz(t *testing.T, v any) []byte {
	var buf bytes.Buffer
	w := gzip.NewWriter(&buf)
	if err := json.NewEncoder(w).Encode(v); err != nil {
		t.Fatal(err)
	}
	w.Close()
	return buf.Bytes()
}

// fakeWow builds G:\World of Warcraft\_forever_\Interface\AddOns in a temp dir.
func fakeWow(t *testing.T) string {
	wow := filepath.Join(t.TempDir(), "World of Warcraft")
	if err := os.MkdirAll(AddonsDir(wow), 0o755); err != nil {
		t.Fatal(err)
	}
	return wow
}

func TestNormalizeWowPath(t *testing.T) {
	wow := fakeWow(t)
	for _, in := range []string{wow, filepath.Join(wow, "_forever_"), AddonsDir(wow), filepath.Join(AddonsDir(wow), "Gilded"), `"` + wow + `"`} {
		if got := NormalizeWowPath(in); got != wow {
			t.Errorf("NormalizeWowPath(%q) = %q, want %q", in, got, wow)
		}
	}
	if NormalizeWowPath(t.TempDir()) != "" {
		t.Error("folder without _forever_ accepted")
	}
}

func TestVersions(t *testing.T) {
	cases := []struct {
		a, b string
		want bool
	}{{"1.2.0", "1.1.3", true}, {"1.10.0", "1.9.9", true}, {"v1.2.0", "1.2.0", false}, {"1.1.3", "1.2", false}}
	for _, c := range cases {
		if newerVersion(c.a, c.b) != c.want {
			t.Errorf("newerVersion(%s,%s) != %v", c.a, c.b, c.want)
		}
	}
	if BundledAddonVersion() == "" {
		t.Error("no bundled addon version")
	}
}

func TestInstallKeepsPrices(t *testing.T) {
	wow := fakeWow(t)
	addons := AddonsDir(wow)
	if err := InstallAddon(addons); err != nil {
		t.Fatal(err)
	}
	if InstalledAddonVersion(addons) != BundledAddonVersion() {
		t.Fatal("installed version mismatch")
	}
	sd := filepath.Join(addons, "Gilded", "Data", "SyncData.lua")
	os.WriteFile(sd, []byte("GildedSyncData = { mine = true }"), 0o644)
	if err := InstallAddon(addons); err != nil {
		t.Fatal(err)
	}
	if b, _ := os.ReadFile(sd); !strings.Contains(string(b), "mine") {
		t.Error("reinstall overwrote existing prices")
	}
	for _, f := range []string{"Core.lua", "UI.lua", "AHTab.lua", "Minimap.lua", "Gilded.toc"} {
		if _, err := os.Stat(filepath.Join(addons, "Gilded", f)); err != nil {
			t.Errorf("missing %s", f)
		}
	}
}

func TestWriteSyncDataHouseFilter(t *testing.T) {
	dir := t.TempDir()
	p := filepath.Join(dir, "SyncData.lua")
	if err := WriteSyncData(sampleFeed(), "110", p); err != nil {
		t.Fatal(err)
	}
	b, _ := os.ReadFile(p)
	s := string(b)
	for _, want := range []string{"[110] = {", "[2589]={8,10,120,20,100,12.5,240},", "salesSince = 1796000000,", `rulesetName = "Normal \"PvE\""`, "[2589]=13,", `[1]={n="Linen Shirt",p="Tailoring",o=2570,oq=1,r={2996,1,2320,1}},`} {
		if !strings.Contains(s, want) {
			t.Errorf("missing %q in:\n%s", want, s)
		}
	}
	if strings.Contains(s, "[111]") {
		t.Error("house filter ignored")
	}
}

func newTestApp(t *testing.T, feedServer *httptest.Server) (*App, string) {
	cfg := LoadConfig(t.TempDir())
	wow := fakeWow(t)
	cfg.WowPath = wow
	cfg.Repo = "test/test"
	return NewApp(cfg), wow
}

func TestSyncEndToEnd(t *testing.T) {
	feedBytes := gz(t, sampleFeed())
	hits, notModified := 0, 0
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		hits++
		if r.Header.Get("If-None-Match") == `"v1"` {
			notModified++
			w.WriteHeader(http.StatusNotModified)
			return
		}
		w.Header().Set("ETag", `"v1"`)
		w.Write(feedBytes)
	}))
	defer srv.Close()
	app, wow := newTestApp(t, srv)
	feedURLOverride = srv.URL
	defer func() { feedURLOverride = "" }()

	// first sync installs the addon and writes prices
	if err := app.Sync(false); err != nil {
		t.Fatal(err)
	}
	sd := filepath.Join(AddonsDir(wow), "Gilded", "Data", "SyncData.lua")
	b, err := os.ReadFile(sd)
	if err != nil || !strings.Contains(string(b), "[2589]={8,10,120,20,100,12.5,240}") {
		t.Fatalf("SyncData not written: %v", err)
	}
	if app.cfg.FeedTime != 1796150000 || app.cfg.ETag != `"v1"` {
		t.Error("feed bookkeeping not saved")
	}
	st := app.Status()
	if len(st.Houses) != 2 || st.AddonInstalled == "" || st.LastError != "" {
		t.Errorf("status wrong: %+v", st)
	}
	// second sync: unchanged feed -> 304, file untouched
	if err := app.Sync(false); err != nil || notModified != 1 {
		t.Fatalf("expected 304 path, err=%v notModified=%d", err, notModified)
	}
	// forced sync ignores etag
	if err := app.Sync(true); err != nil || hits != 3 {
		t.Fatalf("force sync: err=%v hits=%d", err, hits)
	}
}

func TestSyncErrors(t *testing.T) {
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) { http.NotFound(w, r) }))
	defer srv.Close()
	app, _ := newTestApp(t, srv)
	feedURLOverride = srv.URL
	defer func() { feedURLOverride = "" }()
	if err := app.Sync(false); err == nil || !strings.Contains(err.Error(), "no price feed") {
		t.Errorf("want friendly 404 error, got %v", err)
	}
	app.cfg.WowPath = t.TempDir()
	if err := app.Sync(false); err == nil || !strings.Contains(err.Error(), "folder not set") {
		t.Errorf("want folder error, got %v", err)
	}
}

func TestServerAuthAndSettings(t *testing.T) {
	app, wow := newTestApp(t, nil)
	h := app.Handler()
	do := func(method, path, token, body string) *httptest.ResponseRecorder {
		req := httptest.NewRequest(method, "http://127.0.0.1:1234"+path, strings.NewReader(body))
		if token != "" {
			req.Header.Set("X-Gilded-Token", token)
		}
		rec := httptest.NewRecorder()
		h.ServeHTTP(rec, req)
		return rec
	}
	if do("GET", "/api/status", "", "").Code != 403 {
		t.Error("no token allowed")
	}
	if do("GET", "/api/status", "wrong", "").Code != 403 {
		t.Error("bad token allowed")
	}
	// another site pointing a hostname at us (DNS rebinding) is refused
	req := httptest.NewRequest("GET", "http://evil.example:1234/api/status", nil)
	req.Header.Set("X-Gilded-Token", app.cfg.Token)
	rec := httptest.NewRecorder()
	h.ServeHTTP(rec, req)
	if rec.Code != 403 {
		t.Error("foreign Host header allowed")
	}
	if rec := do("GET", "/?t="+app.cfg.Token, "", ""); rec.Code != 200 || !strings.Contains(rec.Body.String(), "<title>Gilded</title>") {
		t.Error("UI page not served with token in URL")
	}
	if do("GET", "/api/sync", app.cfg.Token, "").Code != 405 {
		t.Error("sync must be POST")
	}
	// settings: bad folder rejected, good folder (given as AddOns path) normalized
	if rec := do("POST", "/api/settings", app.cfg.Token, `{"wowPath":"C:\\nope"}`); rec.Code != 400 {
		t.Error("bad wow path accepted")
	}
	body, _ := json.Marshal(map[string]any{"wowPath": AddonsDir(wow), "region": "eu", "house": "111", "intervalMinutes": 30})
	if rec := do("POST", "/api/settings", app.cfg.Token, string(body)); rec.Code != 200 {
		t.Fatalf("settings failed: %s", rec.Body.String())
	}
	if app.cfg.WowPath != wow || app.cfg.Region != "eu" || app.cfg.House != "111" || app.cfg.IntervalMinutes != 30 {
		t.Errorf("settings not applied: %+v", app.cfg)
	}
	if rec := do("POST", "/api/settings", app.cfg.Token, `{"house":"x; rm -rf"}`); rec.Code != 200 || app.cfg.House != "111" {
		t.Error("bogus house accepted")
	}
	// saved to disk
	again := LoadConfig(filepath.Dir(app.cfg.path))
	if again.Region != "eu" || again.Token != app.cfg.Token {
		t.Error("config not persisted")
	}
	// open-url only allows known sites
	if rec := do("POST", "/api/open-url?u=file:///C:/Windows/System32/calc.exe", app.cfg.Token, ""); rec.Code != 200 {
		t.Error("open-url should answer ok but do nothing")
	}
}

func TestParseFeedRejects(t *testing.T) {
	if _, err := ParseFeed(bytes.NewReader([]byte("not gzip"))); err == nil {
		t.Error("garbage accepted")
	}
	f := sampleFeed()
	f.Format = 99
	if _, err := ParseFeed(bytes.NewReader(gz(t, f))); err == nil || !strings.Contains(err.Error(), "update the Gilded app") {
		t.Error("future format accepted")
	}
}

// Cross-check hook: GILDED_FEED_JSON=<feed.json> GILDED_LUA_OUT=<path> go test -run TestWriteFromJSON
func TestWriteFromJSON(t *testing.T) {
	in, out := os.Getenv("GILDED_FEED_JSON"), os.Getenv("GILDED_LUA_OUT")
	if in == "" || out == "" {
		t.Skip("cross-check only")
	}
	b, err := os.ReadFile(in)
	if err != nil {
		t.Fatal(err)
	}
	var f Feed
	if err := json.Unmarshal(b, &f); err != nil {
		t.Fatal(err)
	}
	if err := WriteSyncData(&f, "all", out); err != nil {
		t.Fatal(err)
	}
}

func TestHistory(t *testing.T) {
	wow := fakeWow(t)
	hist := History{Format: 1, Time: 5, Houses: map[string]HistoryHouse{
		"110": {Items: map[string]string{"2589": "g1s.2s.2i.5;g1t.3c..7", "66": `x"] os.execute("`}},
		"111": {Items: map[string]string{"2589": "g1s.1..1"}},
	}}
	hits := 0
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if strings.Contains(r.URL.Path, "history") {
			hits++
			w.Write(gz(t, hist))
			return
		}
		w.Write(gz(t, sampleFeed()))
	}))
	defer srv.Close()
	feedURLOverride, historyURLOverride = srv.URL+"/feed", srv.URL+"/history"
	defer func() { feedURLOverride, historyURLOverride = "", "" }()
	cfg := LoadConfig(t.TempDir())
	cfg.WowPath = wow
	a := NewApp(cfg)
	if err := a.Sync(false); err != nil {
		t.Fatal(err)
	}
	b, _ := os.ReadFile(a.historyPath())
	s := string(b)
	if !strings.Contains(s, `[2589]="g1s.2s.2i.5;g1t.3c..7",`) || !strings.Contains(s, "houses[111]") {
		t.Fatalf("history not written:\n%s", s)
	}
	if strings.Contains(s, "os.execute") {
		t.Fatal("unexpected text let into the Lua file")
	}
	_ = a.Sync(false)
	if hits != 1 {
		t.Fatalf("history downloaded %d times, want once a day", hits)
	}
	cfg.House = "111"
	_ = a.Sync(false)
	b, _ = os.ReadFile(a.historyPath())
	if hits != 2 || strings.Contains(string(b), "houses[110]") {
		t.Fatal("changing the house must rewrite history for it")
	}
	if err := InstallAddon(AddonsDir(wow)); err != nil {
		t.Fatal(err)
	}
	if !fileHas(a.historyPath(), "GildedHistoryData = {") {
		t.Fatal("installing the addon wiped the history")
	}
	if lastDays("a;b;c", 2) != "b;c" {
		t.Fatal("lastDays")
	}
}

func TestHouseNames(t *testing.T) {
	app := NewApp(LoadConfig(t.TempDir()))
	st := app.Status()
	if len(st.Houses) != 12 || st.Houses[0].Name != "US PvP Alliance" {
		t.Errorf("houses before the first download: %+v", st.Houses)
	}
	f := sampleFeed()
	f.Houses["999"] = FeedHouse{Name: "New House"}
	app.setHouses(f)
	st = app.Status()
	if len(st.Houses) != 3 || st.Houses[0].Name != "US PvP Alliance" || st.Houses[1].Name != "US PvE Alliance" || st.Houses[1].Items != 1 || st.Houses[2].Name != "New House" {
		t.Errorf("houses from the feed: %+v", st.Houses)
	}
}

func TestNamedGear(t *testing.T) {
	f := sampleFeed()
	h := f.Houses["110"]
	h.Named = map[string][]float64{"55316585787": {700, 700, 2, 0, 0, 0.5, 2, 900}}
	f.Houses["110"], f.NamedSince = h, 1796100000
	path := filepath.Join(t.TempDir(), "s.lua")
	if err := WriteSyncData(f, "all", path); err != nil {
		t.Fatal(err)
	}
	b, _ := os.ReadFile(path)
	if s := string(b); !strings.Contains(s, "}, named = {\n      [55316585787]={700,700,2,0,0,0.5,2,900},\n    } },") || !strings.Contains(s, "namedSince = 1796100000") {
		t.Errorf("named gear missing:\n%s", s)
	}
}
