// Package gilded embeds the addon so the desktop app can install and update it.
package gilded

import "embed"

// AddonFS holds the Gilded addon folder (Gilded/...).
//
//go:embed Gilded
var AddonFS embed.FS
