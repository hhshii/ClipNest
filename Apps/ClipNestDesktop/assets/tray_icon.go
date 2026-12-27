package assets

import (
	"bytes"
	_ "embed"
	"runtime"
)

//go:embed tray_icon_color.png
var trayIconColorPNG []byte

//go:embed tray_icon_template.png
var trayIconTemplatePNG []byte

func TrayIconPNG() []byte { return BuildTrayIconPNG(runtime.GOOS == "darwin") }

func BuildTrayIconPNG(template bool) []byte {
	if template {
		return bytes.Clone(trayIconTemplatePNG)
	}
	return bytes.Clone(trayIconColorPNG)
}
