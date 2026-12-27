package clipboard

import (
	"bytes"
	"encoding/binary"
	"errors"
	"fmt"
	"image"
	"image/color"
	"image/png"
	"math/bits"
)

const (
	biRGB       = 0
	biBitfields = 3
)

func DecodeDIB(dib []byte) (*image.NRGBA, error) {
	if len(dib) < 40 {
		return nil, errors.New("dib: header too short")
	}
	le32 := binary.LittleEndian.Uint32
	headerSize := int(le32(dib[0:4]))
	if headerSize < 40 || headerSize > len(dib) {
		return nil, fmt.Errorf("dib: invalid header size %d", headerSize)
	}
	width, rawHeight := int(int32(le32(dib[4:8]))), int(int32(le32(dib[8:12])))
	bitCount, compression, clrUsed := int(binary.LittleEndian.Uint16(dib[14:16])), le32(dib[16:20]), int(le32(dib[32:36]))
	topDown, height := rawHeight < 0, rawHeight
	if height < 0 {
		height = -height
	}
	if width <= 0 || height <= 0 || width > 16384 || height > 16384 {
		return nil, fmt.Errorf("dib: invalid dimensions %dx%d", width, rawHeight)
	}
	if (bitCount != 24 && bitCount != 32) || (compression != biRGB && compression != biBitfields) {
		return nil, fmt.Errorf("dib: unsupported format bpp=%d comp=%d", bitCount, compression)
	}
	rMask, gMask, bMask, aMask := uint32(0x00FF0000), uint32(0x0000FF00), uint32(0x000000FF), uint32(0xFF000000)
	pixelOffset := headerSize
	if compression == biBitfields {
		if headerSize == 40 {
			if len(dib) < 52 {
				return nil, errors.New("dib: truncated bitfields masks")
			}
			rMask, gMask, bMask, aMask, pixelOffset = le32(dib[40:44]), le32(dib[44:48]), le32(dib[48:52]), 0, pixelOffset+12
		} else if headerSize >= 56 {
			rMask, gMask, bMask, aMask = le32(dib[40:44]), le32(dib[44:48]), le32(dib[48:52]), le32(dib[52:56])
		}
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
	for y := range height {
		srcY := height - 1 - y
		if topDown {
			srcY = y
		}
		rowStart, dstRow := pixelOffset+srcY*stride, y*img.Stride
		for x := range width {
			dst := dstRow + x*4
			if bitCount == 24 {
				p := rowStart + x*3
				img.Pix[dst], img.Pix[dst+1], img.Pix[dst+2], img.Pix[dst+3] = dib[p+2], dib[p+1], dib[p], 255
				continue
			}
			p := rowStart + x*4
			var r, g, b, a uint8
			if compression == biBitfields {
				v := le32(dib[p : p+4])
				r, g, b, a = extractChannel(v, rMask), extractChannel(v, gMask), extractChannel(v, bMask), 255
				if aMask != 0 {
					a = extractChannel(v, aMask)
					hasNonZeroAlpha = hasNonZeroAlpha || a != 0
				}
			} else {
				b, g, r, a = dib[p], dib[p+1], dib[p+2], dib[p+3]
				hasNonZeroAlpha = hasNonZeroAlpha || a != 0
			}
			img.Pix[dst], img.Pix[dst+1], img.Pix[dst+2], img.Pix[dst+3] = r, g, b, a
		}
	}
	if bitCount == 32 && !hasNonZeroAlpha {
		for i := 3; i < len(img.Pix); i += 4 {
			img.Pix[i] = 255
		}
	}
	return img, nil
}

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
	binary.LittleEndian.PutUint32(out[20:24], uint32(stride*h))
	for y := range h {
		dstRow := 40 + (h-1-y)*stride
		for x := range w {
			c := color.NRGBAModel.Convert(src.At(b.Min.X+x, b.Min.Y+y)).(color.NRGBA)
			off := dstRow + x*4
			out[off], out[off+1], out[off+2], out[off+3] = c.B, c.G, c.R, c.A
		}
	}
	return out
}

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
	shift := bits.TrailingZeros32(mask)
	m, val := mask>>shift, (v&mask)>>shift
	if m == 255 {
		return uint8(val)
	}
	return uint8((val * 255) / m)
}
