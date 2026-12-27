package lan

import (
	"encoding/binary"
	"encoding/json"
	"errors"
	"fmt"
	"io"

	"github.com/hhshii/ClipNest/Packages/ClipNestCoreGo/model"
)

const (
	HeaderByteCount     = 4
	DefaultMaxFrameSize = 20 * 1024 * 1024
)

var (
	ErrEmptyFrame        = errors.New("clipnest/lan: empty frame")
	ErrFrameTooLarge     = errors.New("clipnest/lan: frame exceeds maximum allowed size")
	ErrIncompleteHeader  = errors.New("clipnest/lan: incomplete 4-byte frame header")
	ErrIncompletePayload = errors.New("clipnest/lan: incomplete frame payload")
	ErrInvalidPayload    = errors.New("clipnest/lan: invalid SyncEnvelope JSON payload")
)

func effectiveMaxFrameSize(n int) int {
	if n <= 0 {
		return DefaultMaxFrameSize
	}
	return n
}

func checkFrameLen(n, maxFrameSize int) error {
	if n <= 0 {
		return ErrEmptyFrame
	}
	if limit := effectiveMaxFrameSize(maxFrameSize); n > limit {
		return fmt.Errorf("%w: %d > %d", ErrFrameTooLarge, n, limit)
	}
	return nil
}

func EncodeEnvelope(env model.SyncEnvelope, maxFrameSize int) ([]byte, error) {
	payload, err := json.Marshal(env)
	if err != nil {
		return nil, err
	}
	return EncodePayload(payload, maxFrameSize)
}

func EncodePayload(payload []byte, maxFrameSize int) ([]byte, error) {
	if err := checkFrameLen(len(payload), maxFrameSize); err != nil {
		return nil, err
	}
	framed := make([]byte, HeaderByteCount+len(payload))
	binary.BigEndian.PutUint32(framed[:HeaderByteCount], uint32(len(payload)))
	copy(framed[HeaderByteCount:], payload)
	return framed, nil
}

func DecodeHeader(header []byte, maxFrameSize int) (int, error) {
	if len(header) != HeaderByteCount {
		return 0, fmt.Errorf("%w: got %d bytes", ErrIncompleteHeader, len(header))
	}
	n := int(binary.BigEndian.Uint32(header))
	return n, checkFrameLen(n, maxFrameSize)
}

func DecodePayload(payload []byte, maxFrameSize int) (model.SyncEnvelope, error) {
	if err := checkFrameLen(len(payload), maxFrameSize); err != nil {
		return model.SyncEnvelope{}, err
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

func DecodeFrame(frame []byte, maxFrameSize int) (model.SyncEnvelope, error) {
	if len(frame) < HeaderByteCount {
		return model.SyncEnvelope{}, fmt.Errorf("%w: got %d bytes", ErrIncompleteHeader, len(frame))
	}
	bodyLen, err := DecodeHeader(frame[:HeaderByteCount], maxFrameSize)
	if err != nil {
		return model.SyncEnvelope{}, err
	}
	if avail := len(frame) - HeaderByteCount; avail < bodyLen {
		return model.SyncEnvelope{}, fmt.Errorf("%w: expected %d, got %d", ErrIncompletePayload, bodyLen, avail)
	}
	return DecodePayload(frame[HeaderByteCount:HeaderByteCount+bodyLen], maxFrameSize)
}

func ExtractFrames(buf []byte, maxFrameSize int) ([]model.SyncEnvelope, []byte, error) {
	var envs []model.SyncEnvelope
	off := 0
	for len(buf)-off >= HeaderByteCount {
		bodyLen, err := DecodeHeader(buf[off:off+HeaderByteCount], maxFrameSize)
		if err != nil {
			return envs, buf[off:], err
		}
		if len(buf)-off < HeaderByteCount+bodyLen {
			break
		}
		env, err := DecodePayload(buf[off+HeaderByteCount:off+HeaderByteCount+bodyLen], maxFrameSize)
		if err != nil {
			return envs, buf[off:], err
		}
		envs, off = append(envs, env), off+HeaderByteCount+bodyLen
	}
	return envs, append([]byte(nil), buf[off:]...), nil
}

func WriteFrame(w io.Writer, env model.SyncEnvelope, maxFrameSize int) error {
	framed, err := EncodeEnvelope(env, maxFrameSize)
	if err != nil {
		return err
	}
	_, err = w.Write(framed)
	return err
}

func ReadFrame(r io.Reader, maxFrameSize int) (model.SyncEnvelope, error) {
	var hdr [HeaderByteCount]byte
	if _, err := io.ReadFull(r, hdr[:]); err != nil {
		return model.SyncEnvelope{}, err
	}
	bodyLen, err := DecodeHeader(hdr[:], maxFrameSize)
	if err != nil {
		return model.SyncEnvelope{}, err
	}
	payload := make([]byte, bodyLen)
	if _, err := io.ReadFull(r, payload); err != nil {
		return model.SyncEnvelope{}, err
	}
	return DecodePayload(payload, maxFrameSize)
}
