module github.com/aivarnit/gilded

go 1.23

// golang.org/x/sys is fetched from its official GitHub mirror (same code). Builds therefore
// use GOPROXY=direct; see .github/workflows/release.yml.
replace golang.org/x/sys => github.com/golang/sys v0.30.0

require (
	github.com/energye/systray v1.0.3
	github.com/jchv/go-webview2 v0.0.0-20260205173254-56598839c808
	golang.org/x/sys v0.30.0
)

require (
	github.com/godbus/dbus/v5 v5.1.0 // indirect
	github.com/jchv/go-winloader v0.0.0-20250406163304-c1995be93bd1 // indirect
)
