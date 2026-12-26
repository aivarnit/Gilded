//go:build windows

package main

import (
	_ "embed"
	"log"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"sync"
	"unsafe"

	"github.com/energye/systray"
	webview2 "github.com/jchv/go-webview2"
	"golang.org/x/sys/windows"
	"golang.org/x/sys/windows/registry"
)

//go:embed icon.ico
var iconICO []byte

var (
	user32              = windows.NewLazySystemDLL("user32.dll")
	procSetForeground   = user32.NewProc("SetForegroundWindow")
	procShowWindow      = user32.NewProc("ShowWindow")
	procMessageBoxW     = user32.NewProc("MessageBoxW")
	shell32             = windows.NewLazySystemDLL("shell32.dll")
	procShellExecuteW   = shell32.NewProc("ShellExecuteW")
	instanceMutex       windows.Handle
	windowMu            sync.Mutex
	currentWindow       webview2.WebView
)

const runKey = `Software\Microsoft\Windows\CurrentVersion\Run`

func acquireSingleInstance() bool {
	name, _ := windows.UTF16PtrFromString(`Local\GildedApp`)
	h, err := windows.CreateMutex(nil, false, name)
	if err == windows.ERROR_ALREADY_EXISTS {
		if h != 0 {
			windows.CloseHandle(h)
		}
		return false
	}
	instanceMutex = h
	return true
}

func autostartSupported() bool { return true }

func setAutostart(on bool) error {
	k, _, err := registry.CreateKey(registry.CURRENT_USER, runKey, registry.SET_VALUE)
	if err != nil {
		return err
	}
	defer k.Close()
	if !on {
		err := k.DeleteValue("Gilded")
		if err == registry.ErrNotExist {
			return nil
		}
		return err
	}
	exe, err := os.Executable()
	if err != nil {
		return err
	}
	return k.SetStringValue("Gilded", `"`+exe+`" --tray`)
}

func openPath(p string) {
	verb, _ := windows.UTF16PtrFromString("open")
	target, _ := windows.UTF16PtrFromString(p)
	_, _, _ = procShellExecuteW.Call(0, uintptr(unsafe.Pointer(verb)), uintptr(unsafe.Pointer(target)), 0, 0, 1)
}

func fatal(msg string) {
	text, _ := windows.UTF16PtrFromString(msg)
	title, _ := windows.UTF16PtrFromString("Gilded")
	_, _, _ = procMessageBoxW.Call(0, uintptr(unsafe.Pointer(text)), uintptr(unsafe.Pointer(title)), 0x10)
}

// showWindow opens the Gilded window, or brings it to the front if it's already open.
// The window lives on its own OS thread with its own message loop.
func showWindow(app *App) {
	windowMu.Lock()
	if currentWindow != nil {
		hwnd := uintptr(currentWindow.Window())
		windowMu.Unlock()
		_, _, _ = procShowWindow.Call(hwnd, 9) // SW_RESTORE
		_, _, _ = procSetForeground.Call(hwnd)
		return
	}
	windowMu.Unlock()

	go func() {
		runtime.LockOSThread()
		defer runtime.UnlockOSThread()
		dataDir := filepath.Join(os.Getenv("LOCALAPPDATA"), "Gilded", "WebView2")
		w := webview2.NewWithOptions(webview2.WebViewOptions{
			Debug:     false,
			AutoFocus: true,
			DataPath:  dataDir,
			WindowOptions: webview2.WindowOptions{
				Title: "Gilded", Width: 820, Height: 680, IconId: 2, Center: true,
			},
		})
		if w == nil {
			// WebView2 runtime missing (very old Windows 10): use the default browser instead
			log.Print("WebView2 unavailable, opening in browser")
			openPath(app.URL())
			return
		}
		windowMu.Lock()
		currentWindow = w
		windowMu.Unlock()
		w.SetSize(640, 560, webview2.HintMin)
		w.Navigate(app.URL())
		w.Run() // returns when the window is closed
		windowMu.Lock()
		currentWindow = nil
		windowMu.Unlock()
	}()
}

func closeWindow() {
	windowMu.Lock()
	w := currentWindow
	windowMu.Unlock()
	if w != nil {
		w.Destroy() // posts WM_CLOSE to the window's own thread
	}
}

func runShell(app *App, show bool) {
	app.showWindow = func() { showWindow(app) }
	app.restart = func(exe string) {
		if err := exec.Command(exe, "--updated").Start(); err != nil {
			// the new version is in place, so opening Gilded by hand works too
			log.Printf("restart after update: %v", err)
			fatal("The launcher was updated but couldn't restart itself. Quit Gilded from the tray and open it again.")
			return
		}
		closeWindow()
		systray.Quit()
	}
	systray.Run(func() {
		systray.SetIcon(iconICO)
		systray.SetTitle("Gilded")
		systray.SetTooltip("Gilded")

		mOpen := systray.AddMenuItem("Open Gilded", "Show the Gilded window")
		mSync := systray.AddMenuItem("Sync prices now", "Download the latest prices")
		mAddon := systray.AddMenuItem("Sync addon", "Get the newest addon and prices, then /reload in game")
		mFolder := systray.AddMenuItem("Open AddOns folder", "")
		systray.AddSeparator()
		mQuit := systray.AddMenuItem("Quit", "Stop Gilded (prices stop updating)")

		mOpen.Click(func() { showWindow(app) })
		mSync.Click(func() { app.TriggerSync(true) })
		mAddon.Click(func() { go func() { _ = app.SyncAddon() }() })
		mFolder.Click(func() {
			if d := app.addonsDir(); d != "" {
				openPath(d)
			}
		})
		mQuit.Click(func() {
			closeWindow()
			systray.Quit()
		})
		systray.SetOnClick(func(menu systray.IMenu) { showWindow(app) })
		systray.SetOnRClick(func(menu systray.IMenu) { _ = menu.ShowMenu() })

		app.onChange = func() { systray.SetTooltip(app.TrayText()) }
		if show {
			showWindow(app)
		}
	}, func() {
		if instanceMutex != 0 {
			windows.CloseHandle(instanceMutex)
		}
		os.Exit(0)
	})
}

