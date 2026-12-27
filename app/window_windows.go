//go:build windows

package main

import (
	"errors"
	"log"
	"sync"
	"unsafe"

	"github.com/wailsapp/go-webview2/pkg/edge"
	"github.com/wailsapp/go-webview2/webviewloader"
	"golang.org/x/sys/windows"
)

// The Gilded window: a plain Win32 window filled by the WebView2 runtime that comes with
// Windows. The runtime is found through the registry and loaded from its own folder on disk
// by Windows itself, so the app carries no DLL of its own and never loads code from memory.

var errNoWebView2 = errors.New("the WebView2 runtime isn't installed")

var (
	procRegisterClassEx  = user32.NewProc("RegisterClassExW")
	procCreateWindowEx   = user32.NewProc("CreateWindowExW")
	procDefWindowProc    = user32.NewProc("DefWindowProcW")
	procDestroyWindow    = user32.NewProc("DestroyWindow")
	procPostQuitMessage  = user32.NewProc("PostQuitMessage")
	procPostMessage      = user32.NewProc("PostMessageW")
	procGetMessage       = user32.NewProc("GetMessageW")
	procTranslateMessage = user32.NewProc("TranslateMessage")
	procDispatchMessage  = user32.NewProc("DispatchMessageW")
	procIsDialogMessage  = user32.NewProc("IsDialogMessageW")
	procGetAncestor      = user32.NewProc("GetAncestor")
	procGetSystemMetrics = user32.NewProc("GetSystemMetrics")
	procLoadImage        = user32.NewProc("LoadImageW")
	procUpdateWindow     = user32.NewProc("UpdateWindow")
	procSetFocus         = user32.NewProc("SetFocus")
)

const (
	wmMove          = 0x0003
	wmDestroy       = 0x0002
	wmSize          = 0x0005
	wmActivate      = 0x0006
	wmClose         = 0x0010
	wmGetMinMaxInfo = 0x0024
	wmNCLButtonDown = 0x00A1
	wmMoving        = 0x0216

	wsOverlappedWindow = 0x00CF0000
	swShow             = 5
	gaRoot             = 2
	iconResource       = 2 // the icon in rsrc_windows_amd64.syso
)

type wndClassEx struct {
	size, style            uint32
	wndProc                uintptr
	clsExtra, wndExtra     int32
	instance, icon, cursor windows.Handle
	background             windows.Handle
	menuName, className    *uint16
	iconSm                 windows.Handle
}

type point struct{ x, y int32 }

type winMsg struct {
	hwnd           uintptr
	message        uint32
	wParam, lParam uintptr
	time           uint32
	pt             point
	private        uint32
}

type minMaxInfo struct{ reserved, maxSize, maxPosition, minTrack, maxTrack point }

// appWindow is one open window. Everything but Close and Handle runs on the thread that opened it.
type appWindow struct {
	hwnd     uintptr
	min      point
	chromium *edge.Chromium
	ready    bool // the web view exists; before that, messages must not reach it
}

var (
	windowClass     sync.Once
	windowClassErr  error
	windowClassName = windows.StringToUTF16Ptr("GildedWindow")
	openWindows     sync.Map // hwnd -> *appWindow
)

func registerWindowClass() error {
	windowClass.Do(func() {
		var instance windows.Handle
		_ = windows.GetModuleHandleEx(0, nil, &instance)
		icon, _, _ := procLoadImage.Call(uintptr(instance), iconResource, 1, 0, 0, 0x8040) // default size, shared
		arrow, _, _ := procLoadImage.Call(0, 32512, 2, 0, 0, 0x8040)
		wc := wndClassEx{
			instance: instance, icon: windows.Handle(icon), iconSm: windows.Handle(icon),
			cursor: windows.Handle(arrow), className: windowClassName, wndProc: windows.NewCallback(windowProc),
		}
		wc.size = uint32(unsafe.Sizeof(wc))
		if r, _, err := procRegisterClassEx.Call(uintptr(unsafe.Pointer(&wc))); r == 0 {
			windowClassErr = err
		}
	})
	return windowClassErr
}

// openWindow shows a window and loads url in it. Call it on a locked OS thread, then call Run.
func openWindow(title, url, dataDir string, width, height int, min point) (*appWindow, error) {
	// ask first: the web view library ends the whole app if the runtime is missing
	version, err := webviewloader.GetAvailableCoreWebView2BrowserVersionString("")
	if err != nil {
		return nil, err
	}
	if version == "" {
		return nil, errNoWebView2
	}
	if err := registerWindowClass(); err != nil {
		return nil, err
	}
	if err := windows.CoInitializeEx(0, windows.COINIT_APARTMENTTHREADED); err != nil && err != windows.Errno(1) { // 1: already done
		log.Printf("CoInitializeEx: %v", err)
	}

	screenW, _, _ := procGetSystemMetrics.Call(0)
	screenH, _, _ := procGetSystemMetrics.Call(1)
	x, y := max((int(screenW)-width)/2, 0), max((int(screenH)-height)/2, 0)
	var instance windows.Handle
	_ = windows.GetModuleHandleEx(0, nil, &instance)
	name, _ := windows.UTF16PtrFromString(title)
	hwnd, _, err := procCreateWindowEx.Call(0, uintptr(unsafe.Pointer(windowClassName)), uintptr(unsafe.Pointer(name)),
		wsOverlappedWindow, uintptr(x), uintptr(y), uintptr(width), uintptr(height), 0, 0, uintptr(instance), 0)
	if hwnd == 0 {
		return nil, err
	}

	c := edge.NewChromium()
	c.DataPath = dataDir
	c.SetErrorCallback(func(err error) { log.Printf("WebView2: %v", err) })
	c.NavigationCompletedCallback = func(*edge.ICoreWebView2, *edge.ICoreWebView2NavigationCompletedEventArgs) {
		log.Printf("window loaded (WebView2 %s)", version)
	}
	w := &appWindow{hwnd: hwnd, min: min, chromium: c}
	openWindows.Store(hwnd, w)
	_, _, _ = procShowWindow.Call(hwnd, swShow)
	_, _, _ = procUpdateWindow.Call(hwnd)
	_, _, _ = procSetFocus.Call(hwnd)

	c.Embed(hwnd)
	if s, err := c.GetSettings(); err == nil {
		_ = s.PutAreDefaultContextMenusEnabled(false)
		_ = s.PutAreDevToolsEnabled(false)
	}
	// keep text the right size when the window moves to a screen with another scale
	if c3 := c.GetController().GetICoreWebView2Controller3(); c3 != nil {
		_ = c3.PutShouldDetectMonitorScaleChanges(true)
	}
	w.ready = true
	c.Resize()
	c.Navigate(url)
	return w, nil
}

func windowProc(hwnd, msg, wParam, lParam uintptr) uintptr {
	v, ok := openWindows.Load(hwnd)
	if !ok {
		r, _, _ := procDefWindowProc.Call(hwnd, msg, wParam, lParam)
		return r
	}
	w := v.(*appWindow)
	switch msg {
	case wmMove, wmMoving:
		if w.ready {
			_ = w.chromium.NotifyParentWindowPositionChanged()
		}
	case wmSize:
		if w.ready {
			w.chromium.Resize()
		}
	case wmActivate:
		if w.ready && wParam&0xFFFF != 0 && wParam>>16 == 0 { // activated, not minimized
			w.chromium.Focus()
		}
	case wmNCLButtonDown:
		_, _, _ = procSetFocus.Call(hwnd)
		r, _, _ := procDefWindowProc.Call(hwnd, msg, wParam, lParam)
		return r
	case wmGetMinMaxInfo:
		(*minMaxInfo)(unsafe.Pointer(lParam)).minTrack = w.min
	case wmClose:
		_, _, _ = procDestroyWindow.Call(hwnd)
	case wmDestroy:
		w.ready = false
		w.chromium.ShuttingDown()
		openWindows.Delete(hwnd)
		_, _, _ = procPostQuitMessage.Call(0)
	default:
		r, _, _ := procDefWindowProc.Call(hwnd, msg, wParam, lParam)
		return r
	}
	return 0
}

// Run handles the window's messages until it is closed.
func (w *appWindow) Run() {
	var m winMsg
	for {
		r, _, _ := procGetMessage.Call(uintptr(unsafe.Pointer(&m)), 0, 0, 0)
		if int32(r) <= 0 {
			return
		}
		root, _, _ := procGetAncestor.Call(m.hwnd, gaRoot)
		if r, _, _ := procIsDialogMessage.Call(root, uintptr(unsafe.Pointer(&m))); r != 0 {
			continue
		}
		_, _, _ = procTranslateMessage.Call(uintptr(unsafe.Pointer(&m)))
		_, _, _ = procDispatchMessage.Call(uintptr(unsafe.Pointer(&m)))
	}
}

// Close asks the window to close; it is safe from any thread.
func (w *appWindow) Close() { _, _, _ = procPostMessage.Call(w.hwnd, wmClose, 0, 0) }
