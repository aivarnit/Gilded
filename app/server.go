package main

import (
	"crypto/subtle"
	_ "embed"
	"encoding/json"
	"net"
	"net/http"
	"strconv"
	"strings"
)

//go:embed ui.html
var uiHTML []byte

// The window is a web page served on 127.0.0.1 only. Every request needs the random
// token, so other websites in your browser can't poke the app.
func (a *App) authorized(r *http.Request) bool {
	tok := r.Header.Get("X-Gilded-Token")
	if tok == "" {
		tok = r.URL.Query().Get("t")
	}
	if tok == "" {
		if c, err := r.Cookie("gilded"); err == nil {
			tok = c.Value
		}
	}
	return subtle.ConstantTimeCompare([]byte(tok), []byte(a.cfg.Token)) == 1
}

func (a *App) Handler() http.Handler {
	mux := http.NewServeMux()
	writeJSON := func(w http.ResponseWriter, v any) {
		w.Header().Set("Content-Type", "application/json")
		w.Header().Set("Cache-Control", "no-store")
		_ = json.NewEncoder(w).Encode(v)
	}
	result := func(w http.ResponseWriter, err error) {
		if err != nil {
			w.WriteHeader(http.StatusBadRequest)
			writeJSON(w, map[string]any{"ok": false, "error": err.Error(), "status": a.Status()})
			return
		}
		writeJSON(w, map[string]any{"ok": true, "status": a.Status()})
	}
	post := func(path string, fn func(w http.ResponseWriter, r *http.Request)) {
		mux.HandleFunc(path, func(w http.ResponseWriter, r *http.Request) {
			if r.Method != http.MethodPost {
				http.Error(w, "POST only", http.StatusMethodNotAllowed)
				return
			}
			fn(w, r)
		})
	}

	mux.HandleFunc("/", func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path != "/" {
			http.NotFound(w, r)
			return
		}
		http.SetCookie(w, &http.Cookie{Name: "gilded", Value: a.cfg.Token, Path: "/", HttpOnly: true, SameSite: http.SameSiteStrictMode})
		w.Header().Set("Content-Type", "text/html; charset=utf-8")
		w.Header().Set("Cache-Control", "no-store")
		w.Header().Set("Content-Security-Policy", "default-src 'self'; style-src 'unsafe-inline'; script-src 'unsafe-inline'; img-src 'self' data:")
		_, _ = w.Write(uiHTML)
	})
	mux.HandleFunc("/api/status", func(w http.ResponseWriter, r *http.Request) { writeJSON(w, a.Status()) })
	mux.HandleFunc("/api/show", func(w http.ResponseWriter, r *http.Request) {
		if a.showWindow != nil {
			go a.showWindow()
		}
		writeJSON(w, map[string]bool{"ok": true})
	})
	post("/api/sync", func(w http.ResponseWriter, r *http.Request) {
		result(w, a.Sync(r.URL.Query().Get("force") == "1"))
	})
	post("/api/sync-addon", func(w http.ResponseWriter, r *http.Request) { result(w, a.SyncAddon()) })
	post("/api/sync-launcher", func(w http.ResponseWriter, r *http.Request) { result(w, a.SyncLauncher()) })
	post("/api/install", func(w http.ResponseWriter, r *http.Request) { result(w, a.InstallAddonNow()) })
	post("/api/detect", func(w http.ResponseWriter, r *http.Request) {
		writeJSON(w, map[string]any{"found": FindWow()})
	})
	post("/api/open-addons", func(w http.ResponseWriter, r *http.Request) {
		if d := a.addonsDir(); d != "" {
			openPath(d)
		}
		result(w, nil)
	})
	post("/api/open-url", func(w http.ResponseWriter, r *http.Request) {
		u := r.URL.Query().Get("u")
		if strings.HasPrefix(u, "https://github.com/") || strings.HasPrefix(u, "https://develop.battle.net/") {
			openPath(u)
		}
		result(w, nil)
	})
	post("/api/settings", func(w http.ResponseWriter, r *http.Request) {
		var in struct {
			WowPath          *string `json:"wowPath"`
			Region           *string `json:"region"`
			House            *string `json:"house"`
			IntervalMinutes  *int    `json:"intervalMinutes"`
			AutoUpdateAddon  *bool   `json:"autoUpdateAddon"`
			StartWithWindows *bool   `json:"startWithWindows"`
		}
		if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 1<<16)).Decode(&in); err != nil {
			result(w, err)
			return
		}
		resync := false
		if in.WowPath != nil {
			p := NormalizeWowPath(*in.WowPath)
			if p == "" {
				result(w, errString("That folder doesn't contain WoW: Forever (no _forever_ folder found). Pick the \"World of Warcraft\" folder."))
				return
			}
			a.cfg.WowPath, resync = p, true
		}
		if in.Region != nil && (*in.Region == "us" || *in.Region == "eu") && *in.Region != a.cfg.Region {
			a.cfg.Region, a.cfg.ETag, resync = *in.Region, "", true
		}
		if in.House != nil && *in.House != a.cfg.House {
			if *in.House == "all" {
				a.cfg.House = "all"
			} else if _, err := strconv.Atoi(*in.House); err == nil {
				a.cfg.House = *in.House
			}
			a.cfg.ETag, resync = "", true
		}
		if in.IntervalMinutes != nil && *in.IntervalMinutes >= 5 && *in.IntervalMinutes <= 240 {
			a.cfg.IntervalMinutes = *in.IntervalMinutes
		}
		if in.AutoUpdateAddon != nil {
			a.cfg.AutoUpdateAddon = *in.AutoUpdateAddon
		}
		if in.StartWithWindows != nil {
			if err := setAutostart(*in.StartWithWindows); err != nil {
				result(w, err)
				return
			}
			a.cfg.StartWithWindows = *in.StartWithWindows
		}
		a.cfg.FirstRunDone = true
		err := a.cfg.Save()
		if resync {
			a.TriggerSync(true)
		}
		a.changed()
		result(w, err)
	})

	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		// only this machine, and only with the token
		host, _, _ := net.SplitHostPort(r.Host)
		if host != "127.0.0.1" && host != "localhost" {
			http.Error(w, "forbidden", http.StatusForbidden)
			return
		}
		if !a.authorized(r) {
			http.Error(w, "forbidden", http.StatusForbidden)
			return
		}
		mux.ServeHTTP(w, r)
	})
}

type errString string

func (e errString) Error() string { return string(e) }

// Listen binds 127.0.0.1, reusing the last port when free so a second launch can find us.
func (a *App) Listen() (net.Listener, error) {
	if a.cfg.Port > 0 {
		if ln, err := net.Listen("tcp", "127.0.0.1:"+strconv.Itoa(a.cfg.Port)); err == nil {
			return ln, nil
		}
	}
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		return nil, err
	}
	a.cfg.Port = ln.Addr().(*net.TCPAddr).Port
	_ = a.cfg.Save()
	return ln, nil
}

func (a *App) URL() string {
	return "http://127.0.0.1:" + strconv.Itoa(a.cfg.Port) + "/?t=" + a.cfg.Token
}
