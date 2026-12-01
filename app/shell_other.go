//go:build !windows

package main

import (
	"fmt"
	"os"
	"os/exec"
	"runtime"
)

// Non-Windows builds are for development: no tray, just print the URL and keep running.
func runShell(app *App, showWindow bool) {
	fmt.Println("Gilded app (dev mode) running. Open:", app.URL())
	app.showWindow = func() { fmt.Println("show window requested:", app.URL()) }
	select {}
}

func acquireSingleInstance() bool { return true }
func autostartSupported() bool    { return false }
func setAutostart(on bool) error  { return nil }

func openPath(p string) {
	cmd := "xdg-open"
	if runtime.GOOS == "darwin" {
		cmd = "open"
	}
	_ = exec.Command(cmd, p).Start()
}

func fatal(msg string) {
	fmt.Fprintln(os.Stderr, msg)
	os.Exit(1)
}
