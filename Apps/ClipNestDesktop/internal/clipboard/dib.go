package clipboard

import (
	"bytes"
	"encoding/binary"
	"errors"
	"fmt"
	"image"
	"image/color"
	"image/png"
)

const (
	biRGB       = 0
	biBitfields = 3
)

// DecodeDIB decodes a Windows CF_DIB / CF_DIBV5 memory block (BITMAPINFOHEADER
// followed by optional color masks and pixel data) into a standard RGBA image.
// Supports 24-bit BGR, 32-bit BGRA/BGRX (BI_RGB and BI_BITFIELDS), both
// bottom-up (positive height) and top-down (negative height) layouts.
func DecodeDIB(dib []byte) (*image.NRGBA, error) {
	if len(dib) < 40 {
		return nil, errors.New("dib: header too short")
	}

	headerSize := int(binary.LittleEndian.Uint32(dib[0:4]))
	if headerSize < 40 || headerSize > len(dib) {
		return nil, fmt.Errorf("dib: invalid header size %d", headerSize)
	}
	width := int(int32(binary.LittleEndian.Uint32(dib[4:8])))
	rawHeight := int(int32(binary.LittleEndian.Uint32(dib[8:12])))
	bitCount := int(binary.LittleEndian.Uint16(dib[14:16]))
	compression := binary.LittleEndian.Uint32(dib[16:20])
	clrUsed := int(binary.LittleEndian.Uint32(dib[32:36]))

	if width <= 0 || rawHeight == 0 {
		return nil, fmt.Errorf("dib: invalid dimensions %dx%d", width, rawHeight)
	}
	topDown := rawHeight < 0
	height := rawHeight
	if height < 0 {
		height = -height
	}
	if width > 16384 || height > 16384 {
		return nil, fmt.Errorf("dib: dimensions %dx%d exceed safety limit", width, height)
	}
	if bitCount != 24 && bitCount != 32 {
		return nil, fmt.Errorf("dib: unsupported bit depth %d", bitCount)
	}
	if compression != biRGB && compression != biBitfields {
		return nil, fmt.Errorf("dib: unsupported compression %d", compression)
	}

	rMask := uint32(0x00FF0000)
	gMask := uint32(0x0000FF00)
	bMask := uint32(0x000000FF)
	aMask := uint32(0xFF000000)

	pixelOffset := headerSize
	if compression == biBitfields && headerSize == 40 {
		if len(dib) < headerSize+12 {
			return nil, errors.New("dib: truncated bitfields masks")
		}
		rMask = binary.LittleEndian.Uint32(dib[40:44])
		gMask = binary.LittleEndian.Uint32(dib[44:48])
		bMask = binary.LittleEndian.Uint32(dib[48:52])
		aMask = 0
		pixelOffset += 12
	} else if headerSize >= 56 && compression == biBitfields {
		rMask = binary.LittleEndian.Uint32(dib[40:44])
		gMask = binary.LittleEndian.Uint32(dib[44:48])
		bMask = binary.LittleEndian.Uint32(dib[48:52])
		aMask = binary.LittleEndian.Uint32(dib[52:56])
	}
	if clrUsed > 0 {
		pixelOffset += clrUsed * 4
	}

	stride := ((width*bitCount + 31) / 32) * 4
	if pixelOffset+stride*height > len(dib) {
		return nil, fmt.Errorf("dib: pixel buffer truncated (need %d, have %d)", pixelOffset+stride*height, len(dib))
	}

	img := image.NewNRGBA(image.Rect(0, 0, width, height))
	hasNonZeroAlpha := false

	for y := 0; y < height; y++ {
		srcY := y
		if !topDown {
			srcY = height - 1 - y
		}
		rowStart := pixelOffset + srcY*stride
		for x := 0; x < width; x++ {
			if bitCount == 24 {
				p := rowStart + x*3
				img.SetNRGBA(x, y, color.NRGBA{
					R: dib[p+2],
					G: dib[p+1],
					B: dib[p],
					A: 255,
				})
				continue
			}

			p := rowStart + x*4
			v := binary.LittleEndian.Uint32(dib[p : p+4])
			if compression == biBitfields {
				r := extractChannel(v, rMask)
				g := extractChannel(v, gMask)
				b := extractChannel(v, bMask)
				a := uint8(255)
				if aMask != 0 {
					a = extractChannel(v, aMask)
					if a != 0 {
						hasNonZeroAlpha = true
					}
				}
				img.SetNRGBA(x, y, color.NRGBA{R: r, G: g, B: b, A: a})
			} else {
				a := dib[p+3]
				if a != 0 {
					hasNonZeroAlpha = true
				}
				img.SetNRGBA(x, y, color.NRGBA{
					R: dib[p+2],
					G: dib[p+1],
					B: dib[p],
					A: a,
				})
			}
		}
	}

	// Many Windows apps place 32-bit BGRX in CF_DIB with alpha=0 for every pixel.
	// When no pixel carries non-zero alpha, treat the image as fully opaque.
	if bitCount == 32 && !hasNonZeroAlpha {
		for i := 3; i < len(img.Pix); i += 4 {
			img.Pix[i] = 255
		}
	}

	return img, nil
}

// EncodeDIB encodes any image.Image (or PNG bytes via EncodePNGToDIB) as a
// standard 32-bit bottom-up BGRA CF_DIB payload compatible with every Win32 app.
func EncodeDIB(src image.Image) []byte {
	b := src.Bounds()
	w, h := b.Dx(), b.Dy()
	stride := w * 4
	out := make([]byte, 40+stride*h)

	binary.LittleEndian.PutUint32(out[0:4], 40)
	binary.LittleEndian.PutUint32(out[4:8], uint32(int32(w)))
	binary.LittleEndian.PutUint32(out[8:12], uint32(int32(h)))
	binary.LittleEndian.PutUint16(out[12:14], 1)
	binary.LittleEndian.PutUint16(out[14:16], 32)
	binary.LittleEndian.PutUint32(out[16:20], biRGB)
	binary.LittleEndian.PutUint32(out[20:24], uint32(stride*h))

	for y := 0; y < h; y++ {
		dstRow := 40 + (h-1-y)*stride
		for x := 0; x < w; x++ {
			c := color.NRGBAModel.Convert(src.At(b.Min.X+x, b.Min.Y+y)).(color.NRGBA)
			off := dstRow + x*4
			out[off] = c.B
			out[off+1] = c.G
			out[off+2] = c.R
			out[off+3] = c.A
		}
	}
	return out
}

// EncodePNGToDIB decodes PNG bytes and converts them to a Win32 CF_DIB buffer.
func EncodePNGToDIB(pngBytes []byte) ([]byte, error) {
	img, err := png.Decode(bytes.NewReader(pngBytes))
	if err != nil {
		return nil, err
	}
	return EncodeDIB(img), nil
}

func extractChannel(v, mask uint32) uint8 {
	if mask == 0 {
		return 0
	}
	shift := 0
	m := mask
	for (m & 1) == 0 {
		m >>= 1
		shift++
	}
	val := (v & mask) >> shift
	if m == 255 {
		return uint8(val)
	}
	return uint8((val * 255) / m)
}
