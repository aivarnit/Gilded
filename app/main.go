// Gilded app: keeps the Gilded addon's prices fresh from the shared hourly feed.
package main

import (
	"flag"
	"log"
	"net/http"
	"os"
	"path/filepath"
	"time"
)

func main() {
	tray := flag.Bool("tray", false, "start minimized to the tray (used when starting with Windows)")
	updated := flag.Bool("updated", false, "started by the launcher after it updated itself")
	flag.Parse()

	dir := configDir()
	_ = os.MkdirAll(dir, 0o755)
	if f, err := os.OpenFile(filepath.Join(dir, "gilded.log"), os.O_CREATE|os.O_WRONLY|os.O_TRUNC, 0o644); err == nil {
		log.SetOutput(f)
	}
	first := acquireSingleInstance()
	for i := 0; *updated && !first && i < 60; i++ { // the old version is still closing
		time.Sleep(250 * time.Millisecond)
		first = acquireSingleInstance()
	}
	cfg := LoadConfig(dir)

	// Already running? Ask that copy to show its window and quit.
	if !first {
		if cfg.Port > 0 {
			req, _ := http.NewRequest("GET", "http://127.0.0.1:"+itoa(cfg.Port)+"/api/show", nil)
			req.Header.Set("X-Gilded-Token", cfg.Token)
			c := &http.Client{Timeout: 3 * time.Second}
			if resp, err := c.Do(req); err == nil {
				resp.Body.Close()
			}
		}
		return
	}

	if exe, err := os.Executable(); err == nil {
		go removeOldExe(exe)
	}

	app := NewApp(cfg)
	app.EnsureWow()
	if cfg.StartWithWindows {
		_ = setAutostart(true) // keep the path current if the exe moved
	}
	ln, err := app.Listen()
	if err != nil {
		fatal("Gilded couldn't start its local window server: " + err.Error())
		return
	}
	_ = cfg.Save()
	go func() { _ = http.Serve(ln, app.Handler()) }()
	go app.Scheduler()

	log.Printf("Gilded app %s running at %s", version, "http://127.0.0.1:"+itoa(cfg.Port))
	runShell(app, !*tray || !cfg.FirstRunDone)
}

func itoa(n int) string {
	if n == 0 {
		return "0"
	}
	var b [20]byte
	i := len(b)
	for n > 0 {
		i--
		b[i] = byte('0' + n%10)
		n /= 10
	}
	return string(b[i:])
}
