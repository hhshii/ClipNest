package assets

import (
	_ "embed"
	"runtime"
	"sync"
)

//go:embed tray_icon_color.png
var trayIconColorPNG []byte

//go:embed tray_icon_template.png
var trayIconTemplatePNG []byte

var (
	trayIconOnce sync.Once
	trayIconPNG  []byte
)

// TrayIconPNG returns the ClipNest Origami Swift icon encoded as PNG.
// On macOS it returns the monochrome M1 template PNG on transparent so AppKit
// can tint it automatically; on Windows/Linux it returns the 5A Sky Classic
// colored icon so it remains legible on both light and dark taskbars.
func TrayIconPNG() []byte {
	trayIconOnce.Do(func() {
		trayIconPNG = BuildTrayIconPNG(runtime.GOOS == "darwin")
	})
	return trayIconPNG
}

// BuildTrayIconPNG returns the embedded PNG icon bytes (template monochrome or colored).
func BuildTrayIconPNG(template bool) []byte {
	src := trayIconColorPNG
	if template {
		src = trayIconTemplatePNG
	}
	out := make([]byte, len(src))
	copy(out, src)
	return out
}
