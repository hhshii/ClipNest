package assets

import (
	"bytes"
	"image"
	"image/color"
	"image/png"
	"math"
	"runtime"
	"sync"
)

var (
	trayIconOnce sync.Once
	trayIconPNG  []byte
)

// TrayIconPNG returns a crisp 32x32 clipboard-nest icon encoded as PNG.
// On macOS it renders monochrome black on transparent so AppKit can tint it
// automatically as a template icon; on Windows/Linux it renders ClipNest's
// vivid indigo-blue clipboard glyph with a white inner accent so it remains
// legible on both light and dark taskbars.
func TrayIconPNG() []byte {
	trayIconOnce.Do(func() {
		trayIconPNG = BuildTrayIconPNG(runtime.GOOS == "darwin")
	})
	return trayIconPNG
}

// BuildTrayIconPNG renders a 32x32 PNG icon (template monochrome or colored).
func BuildTrayIconPNG(template bool) []byte {
	const size = 32
	img := image.NewNRGBA(image.Rect(0, 0, size, size))

	ink := color.NRGBA{R: 59, G: 118, B: 246, A: 255}
	accent := color.NRGBA{R: 255, G: 255, B: 255, A: 255}
	if template {
		ink = color.NRGBA{R: 0, G: 0, B: 0, A: 255}
		accent = color.NRGBA{R: 0, G: 0, B: 0, A: 0}
	}

	fillRoundedRect := func(x0, y0, x1, y1, r float64, c color.NRGBA) {
		for y := 0; y < size; y++ {
			for x := 0; x < size; x++ {
				px := float64(x) + 0.5
				py := float64(y) + 0.5
				if insideRoundedRect(px, py, x0, y0, x1, y1, r) {
					img.SetNRGBA(x, y, c)
				}
			}
		}
	}

	// Clipboard body
	fillRoundedRect(5, 6, 27, 29, 4.0, ink)
	// Inner paper cutout
	fillRoundedRect(8.5, 10.5, 23.5, 25.5, 2.0, accent)
	// Top clipboard clasp
	fillRoundedRect(11, 3, 21, 9, 2.5, ink)
	// Sync lines inside paper
	fillRoundedRect(11, 14, 21, 16.5, 1.0, ink)
	fillRoundedRect(11, 19, 18.5, 21.5, 1.0, ink)

	var buf bytes.Buffer
	_ = png.Encode(&buf, img)
	return buf.Bytes()
}

func insideRoundedRect(x, y, x0, y0, x1, y1, r float64) bool {
	if x < x0 || x > x1 || y < y0 || y > y1 {
		return false
	}
	cx := math.Max(x0+r, math.Min(x, x1-r))
	cy := math.Max(y0+r, math.Min(y, y1-r))
	dx := x - cx
	dy := y - cy
	return dx*dx+dy*dy <= r*r
}
