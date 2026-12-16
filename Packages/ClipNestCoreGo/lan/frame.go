package lan

import (
	"encoding/binary"
	"encoding/json"
	"errors"
	"fmt"
	"io"

	"github.com/hhshii/clip-nest/Packages/ClipNestCoreGo/model"
)

const (
	// HeaderByteCount is the 4-byte big-endian uint32 payload length prefix.
	HeaderByteCount = 4
	// DefaultMaxFrameSize is the 20 MiB safety cap for Go LAN frame payloads.
	DefaultMaxFrameSize = 20 * 1024 * 1024
)

var (
	ErrEmptyFrame        = errors.New("clipnest/lan: empty frame")
	ErrFrameTooLarge     = errors.New("clipnest/lan: frame exceeds maximum allowed size")
	ErrIncompleteHeader  = errors.New("clipnest/lan: incomplete 4-byte frame header")
	ErrIncompletePayload = errors.New("clipnest/lan: incomplete frame payload")
	ErrInvalidPayload    = errors.New("clipnest/lan: invalid SyncEnvelope JSON payload")
)

func effectiveMaxFrameSize(maxFrameSize int) int {
	if maxFrameSize <= 0 {
		return DefaultMaxFrameSize
	}
	return maxFrameSize
}

// EncodeEnvelope serializes a SyncEnvelope to JSON and prepends its 4-byte big-endian length header.
func EncodeEnvelope(env model.SyncEnvelope, maxFrameSize int) ([]byte, error) {
	payload, err := json.Marshal(env)
	if err != nil {
		return nil, err
	}
	return EncodePayload(payload, maxFrameSize)
}

// EncodePayload prepends the 4-byte big-endian length header to raw payload bytes.
func EncodePayload(payload []byte, maxFrameSize int) ([]byte, error) {
	limit := effectiveMaxFrameSize(maxFrameSize)
	if len(payload) == 0 {
		return nil, ErrEmptyFrame
	}
	if len(payload) > limit {
		return nil, fmt.Errorf("%w: %d > %d", ErrFrameTooLarge, len(payload), limit)
	}
	framed := make([]byte, HeaderByteCount+len(payload))
	binary.BigEndian.PutUint32(framed[:HeaderByteCount], uint32(len(payload)))
	copy(framed[HeaderByteCount:], payload)
	return framed, nil
}

// DecodeHeader parses and validates the 4-byte big-endian frame length header.
func DecodeHeader(header []byte, maxFrameSize int) (int, error) {
	limit := effectiveMaxFrameSize(maxFrameSize)
	if len(header) != HeaderByteCount {
		return 0, fmt.Errorf("%w: got %d bytes", ErrIncompleteHeader, len(header))
	}
	length := int(binary.BigEndian.Uint32(header))
	if length <= 0 {
		return 0, ErrEmptyFrame
	}
	if length > limit {
		return 0, fmt.Errorf("%w: %d > %d", ErrFrameTooLarge, length, limit)
	}
	return length, nil
}

// DecodePayload decodes a JSON SyncEnvelope payload bounded by maxFrameSize.
func DecodePayload(payload []byte, maxFrameSize int) (model.SyncEnvelope, error) {
	limit := effectiveMaxFrameSize(maxFrameSize)
	if len(payload) == 0 {
		return model.SyncEnvelope{}, ErrEmptyFrame
	}
	if len(payload) > limit {
		return model.SyncEnvelope{}, fmt.Errorf("%w: %d > %d", ErrFrameTooLarge, len(payload), limit)
	}
	var env model.SyncEnvelope
	if err := json.Unmarshal(payload, &env); err != nil {
		return model.SyncEnvelope{}, fmt.Errorf("%w: %v", ErrInvalidPayload, err)
	}
	if env.Version <= 0 || env.RoomID == "" || len(env.Ciphertext) == 0 {
		return model.SyncEnvelope{}, ErrInvalidPayload
	}
	return env, nil
}

// DecodeFrame decodes a single complete length-prefixed frame.
func DecodeFrame(frame []byte, maxFrameSize int) (model.SyncEnvelope, error) {
	if len(frame) < HeaderByteCount {
		return model.SyncEnvelope{}, fmt.Errorf("%w: got %d bytes", ErrIncompleteHeader, len(frame))
	}
	bodyLen, err := DecodeHeader(frame[:HeaderByteCount], maxFrameSize)
	if err != nil {
		return model.SyncEnvelope{}, err
	}
	avail := len(frame) - HeaderByteCount
	if avail < bodyLen {
		return model.SyncEnvelope{}, fmt.Errorf("%w: expected %d, got %d", ErrIncompletePayload, bodyLen, avail)
	}
	return DecodePayload(frame[HeaderByteCount:HeaderByteCount+bodyLen], maxFrameSize)
}

// ExtractFrames consumes all complete frames from buf, returning decoded envelopes and remaining bytes.
func ExtractFrames(buf []byte, maxFrameSize int) ([]model.SyncEnvelope, []byte, error) {
	var envelopes []model.SyncEnvelope
	offset := 0
	for len(buf)-offset >= HeaderByteCount {
		bodyLen, err := DecodeHeader(buf[offset:offset+HeaderByteCount], maxFrameSize)
		if err != nil {
			return envelopes, buf[offset:], err
		}
		totalLen := HeaderByteCount + bodyLen
		if len(buf)-offset < totalLen {
			break
		}
		env, err := DecodePayload(buf[offset+HeaderByteCount:offset+totalLen], maxFrameSize)
		if err != nil {
			return envelopes, buf[offset:], err
		}
		envelopes = append(envelopes, env)
		offset += totalLen
	}
	rem := append([]byte(nil), buf[offset:]...)
	return envelopes, rem, nil
}

// WriteFrame writes a length-prefixed SyncEnvelope frame to w.
func WriteFrame(w io.Writer, env model.SyncEnvelope, maxFrameSize int) error {
	framed, err := EncodeEnvelope(env, maxFrameSize)
	if err != nil {
		return err
	}
	_, err = w.Write(framed)
	return err
}

// ReadFrame reads a single length-prefixed SyncEnvelope frame from r.
func ReadFrame(r io.Reader, maxFrameSize int) (model.SyncEnvelope, error) {
	var header [HeaderByteCount]byte
	if _, err := io.ReadFull(r, header[:]); err != nil {
		return model.SyncEnvelope{}, err
	}
	bodyLen, err := DecodeHeader(header[:], maxFrameSize)
	if err != nil {
		return model.SyncEnvelope{}, err
	}
	payload := make([]byte, bodyLen)
	if _, err := io.ReadFull(r, payload); err != nil {
		return model.SyncEnvelope{}, err
	}
	return DecodePayload(payload, maxFrameSize)
}
