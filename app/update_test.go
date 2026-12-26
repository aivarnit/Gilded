package main

import (
	"archive/zip"
	"bytes"
	"crypto/sha256"
	"encoding/hex"
	"net/http"
	"net/http/httptest"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strings"
	"testing"
	"time"
)

func zipOf(t *testing.T, files map[string]string) []byte {
	var buf bytes.Buffer
	z := zip.NewWriter(&buf)
	for name, text := range files {
		w, err := z.Create(name)
		if err != nil {
			t.Fatal(err)
		}
		w.Write([]byte(text))
	}
	z.Close()
	return buf.Bytes()
}

func addonServer(t *testing.T, addon *[]byte) *App {
	feedBytes := gz(t, sampleFeed())
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch {
		case r.URL.Path == "/Gilded.zip" && *addon != nil:
			w.Write(*addon)
		case r.URL.Path == "/feed" && r.Header.Get("If-None-Match") == `"v1"`:
			w.WriteHeader(http.StatusNotModified)
		case r.URL.Path == "/feed":
			w.Header().Set("ETag", `"v1"`)
			w.Write(feedBytes)
		default:
			http.NotFound(w, r)
		}
	}))
	feedURLOverride, addonURLOverride = srv.URL+"/feed", srv.URL+"/Gilded.zip"
	t.Cleanup(func() { srv.Close(); feedURLOverride, addonURLOverride = "", "" })
	app, _ := newTestApp(t, srv)
	return app
}

func TestSyncAddon(t *testing.T) {
	var pack []byte
	app := addonServer(t, &pack)
	dir := filepath.Join(app.addonsDir(), "Gilded")
	read := func(name string) string {
		b, _ := os.ReadFile(filepath.Join(dir, name))
		return string(b)
	}
	build := func(version, core string) map[string]string {
		return map[string]string{"Gilded/Gilded.toc": "## Version: " + version + "\n", "Gilded/Core.lua": core,
			"Gilded/New.lua": "new", "Gilded/Data/SyncData.lua": "from the zip"}
	}
	if err := app.Sync(false); err != nil { // installs the bundled addon and prices
		t.Fatal(err)
	}

	pack = zipOf(t, build("99.0.0", "one"))
	if err := app.SyncAddon(); err != nil {
		t.Fatal(err)
	}
	if read("Core.lua") != "one" || read("New.lua") != "new" || InstalledAddonVersion(app.addonsDir()) != "99.0.0" {
		t.Error("new addon not installed")
	}
	if !strings.Contains(read("Data/SyncData.lua"), "GildedSyncData = {") {
		t.Error("prices overwritten by the zip")
	}
	if r := app.Status().LastResult; !strings.Contains(r, "v99.0.0") || strings.Count(r, "/reload") != 1 {
		t.Errorf("result: %q", r)
	}

	// nothing new: no reload asked for
	if err := app.SyncAddon(); err != nil {
		t.Fatal(err)
	}
	if r := app.Status().LastResult; r != "The addon is up to date (v99.0.0). Prices are up to date." {
		t.Errorf("result: %q", r)
	}

	// changed files under the same version still count
	pack = zipOf(t, build("99.0.0", "two"))
	if err := app.SyncAddon(); err != nil || read("Core.lua") != "two" {
		t.Errorf("same-version fix not installed: %v", err)
	}
	if r := app.Status().LastResult; !strings.Contains(r, "newest build") || !strings.Contains(r, "/reload") {
		t.Errorf("result: %q", r)
	}

	// an older published addon never replaces a newer one
	pack = zipOf(t, build("98.0.0", "older"))
	if err := app.SyncAddon(); err != nil || read("Core.lua") != "two" {
		t.Errorf("downgraded: %v", err)
	}

	// bad downloads change nothing
	evil := build("99.1.0", "evil")
	evil["Gilded/../../evil.lua"] = "x"
	for name, b := range map[string][]byte{"junk": []byte("junk"), "missing": nil, "escape": zipOf(t, evil),
		"no toc": zipOf(t, map[string]string{"Gilded/Core.lua": "evil"})} {
		pack = b
		if err := app.SyncAddon(); err == nil || app.Status().LastError == "" {
			t.Errorf("%s: accepted", name)
		}
		if read("Core.lua") != "two" {
			t.Errorf("%s: files changed", name)
		}
	}
}

// Right after a release the published zip can be older than the addon inside the app.
func TestSyncAddonPrefersNewerBundled(t *testing.T) {
	pack := zipOf(t, map[string]string{"Gilded/Gilded.toc": "## Version: 0.1.0\n", "Gilded/Core.lua": "old"})
	app := addonServer(t, &pack)
	if err := app.SyncAddon(); err != nil {
		t.Fatal(err)
	}
	if v := InstalledAddonVersion(app.addonsDir()); v != BundledAddonVersion() {
		t.Errorf("installed %q", v)
	}
}

func TestSyncLauncher(t *testing.T) {
	newExe := []byte("new launcher")
	sum := sha256.Sum256(newExe)
	tag, sums := "v2.0.0", hex.EncodeToString(sum[:])+"  Gilded.exe\n"
	var srv *httptest.Server
	srv = httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/latest":
			w.Write([]byte(`{"tag_name":"` + tag + `","assets":[{"name":"Gilded.exe","browser_download_url":"` + srv.URL +
				`/exe"},{"name":"SHA256SUMS.txt","browser_download_url":"` + srv.URL + `/sums"}]}`))
		case "/exe":
			w.Write(newExe)
		case "/sums":
			w.Write([]byte(sums))
		}
	}))
	defer srv.Close()
	oldVersion, oldDelay := version, restartDelay
	version, restartDelay, releaseURLOverride = "1.0.0", 0, srv.URL+"/latest"
	defer func() { version, restartDelay, releaseURLOverride = oldVersion, oldDelay, "" }()

	app, _ := newTestApp(t, srv)
	exe := filepath.Join(t.TempDir(), "Gilded.exe")
	os.WriteFile(exe, []byte("old launcher"), 0o755)
	restarted := make(chan string, 1)
	app.exePath = func() (string, error) { return exe, nil }
	contents := func() string { b, _ := os.ReadFile(exe); return string(b) }

	if err := app.SyncLauncher(); err == nil {
		t.Error("updated without a way to restart")
	}
	app.restart = func(p string) { restarted <- p }

	good := sums
	sums = strings.Repeat("0", 64) + "  Gilded.exe\n"
	if err := app.SyncLauncher(); err == nil || contents() != "old launcher" {
		t.Errorf("bad checksum installed: %v", err)
	}
	sums = ""
	if err := app.SyncLauncher(); err == nil || contents() != "old launcher" {
		t.Errorf("missing checksum installed: %v", err)
	}
	sums, tag = good, "v1.0.0"
	if err := app.SyncLauncher(); err != nil || contents() != "old launcher" || !strings.Contains(app.Status().LastResult, "up to date") {
		t.Errorf("same version: %v %q", err, app.Status().LastResult)
	}
	tag = "v2.0.0"
	if err := app.SyncLauncher(); err != nil || contents() != "new launcher" {
		t.Fatalf("not updated: %v", err)
	}
	select {
	case p := <-restarted:
		if p != exe {
			t.Errorf("restarted %q", p)
		}
	case <-time.After(5 * time.Second):
		t.Error("never restarted")
	}
	removeOldExe(exe)
	if _, err := os.Stat(exe + ".old"); !os.IsNotExist(err) {
		t.Error("old launcher left behind")
	}
}

// Replaces a program while it is running, which Windows only allows by renaming it first.
func TestSwapRunningExe(t *testing.T) {
	if os.Getenv("GILDED_TEST_CHILD") == "1" {
		time.Sleep(time.Minute)
		return
	}
	self, err := os.Executable()
	if err != nil {
		t.Fatal(err)
	}
	b, err := os.ReadFile(self)
	if err != nil {
		t.Fatal(err)
	}
	name := "child"
	if runtime.GOOS == "windows" {
		name += ".exe"
	}
	exe := filepath.Join(t.TempDir(), name)
	if err := os.WriteFile(exe, b, 0o755); err != nil {
		t.Fatal(err)
	}
	cmd := exec.Command(exe, "-test.run=^TestSwapRunningExe$")
	cmd.Env = append(os.Environ(), "GILDED_TEST_CHILD=1")
	if err := cmd.Start(); err != nil {
		t.Fatal(err)
	}
	err = swapExe(exe, []byte("new"))
	cmd.Process.Kill()
	cmd.Wait()
	if err != nil {
		t.Fatal(err)
	}
	if got, _ := os.ReadFile(exe); string(got) != "new" {
		t.Error("not replaced")
	}
	removeOldExe(exe)
	if _, err := os.Stat(exe + ".old"); !os.IsNotExist(err) {
		t.Error("old program left behind")
	}
}
