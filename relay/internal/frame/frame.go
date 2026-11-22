// Package frame defines the relay-visible JSON frame and its validation.
//
// The relay never inspects payload bytes. Validation here is limited to the
// fields the relay needs to route and to bound: identifiers, chunk arithmetic
// and message sizes.
package frame

import (
	"encoding/json"
	"fmt"
)

const (
	Version    = 1
	MaxFrame   = 1 << 20 // 1 MiB of JSON
	ChunkSize  = 64 << 10
	MaxMessage = 8 << 20
	MaxChunks  = MaxMessage / ChunkSize
)

type Type string

const (
	TypeHello Type = "hello"
	TypeReady Type = "ready"
	TypeData  Type = "data"
	TypePing  Type = "ping"
	TypePong  Type = "pong"
	TypeError Type = "error"
)

type Role string

const (
	RoleHost     Role = "host"
	RoleTerminal Role = "terminal"
)

type Frame struct {
	V         int    `json:"v"`
	Type      Type   `json:"type"`
	Room      string `json:"room,omitempty"`
	Role      Role   `json:"role,omitempty"`
	Device    string `json:"device,omitempty"`
	HostToken []byte `json:"hostToken,omitempty"`
	Seq       uint64 `json:"seq,omitempty"`
	MsgID     string `json:"msgId,omitempty"`
	Chunk     int    `json:"chunk,omitempty"`
	Chunks    int    `json:"chunks,omitempty"`
	Total     int    `json:"total,omitempty"`
	Payload   []byte `json:"payload,omitempty"`
	Code      string `json:"code,omitempty"`
	Message   string `json:"message,omitempty"`
}

// Error is a protocol error carrying the relay error code and the WebSocket
// close code that corresponds to it.
type Error struct {
	Code    string
	Message string
}

func (e *Error) Error() string {
	return e.Code + ": " + e.Message
}

func errf(code, format string, args ...any) *Error {
	return &Error{Code: code, Message: fmt.Sprintf(format, args...)}
}

// CloseCode maps a relay error code to the close code in protocol/v1.md §3.4.
func CloseCode(code string) int {
	switch code {
	case "AUTH_FAILED":
		return 4000
	case "BAD_FRAME":
		return 4001
	case "OVERSIZE":
		return 4002
	case "ROOM_FULL":
		return 4003
	case "RATE_LIMITED":
		return 4004
	case "PEER_SLOW":
		return 4006
	case "REPLACED":
		return 4007
	default:
		return 4005
	}
}

// Decode parses one WebSocket text frame.
func Decode(data []byte) (Frame, *Error) {
	var f Frame
	if err := json.Unmarshal(data, &f); err != nil {
		return f, errf("BAD_FRAME", "invalid json: %v", err)
	}
	if f.V != Version {
		return f, errf("BAD_FRAME", "unsupported version %d", f.V)
	}
	switch f.Type {
	case TypeHello, TypeData, TypePing, TypePong:
	default:
		return f, errf("BAD_FRAME", "unexpected type %q", f.Type)
	}
	return f, nil
}

// Encode serializes a frame for the wire.
func Encode(f Frame) ([]byte, error) {
	return json.Marshal(f)
}

// ValidateHello checks a hello frame and returns its token hash input.
func ValidateHello(f Frame) (Role, string, string, *Error) {
	if !validHex(f.Room, 32) {
		return "", "", "", errf("BAD_FRAME", "room must be 32 lowercase hex characters")
	}
	if !validHex(f.Device, 32) {
		return "", "", "", errf("BAD_FRAME", "device must be 32 lowercase hex characters")
	}
	switch f.Role {
	case RoleHost:
		if len(f.HostToken) != 32 {
			return "", "", "", errf("BAD_FRAME", "hostToken must decode to 32 bytes")
		}
	case RoleTerminal:
		if len(f.HostToken) != 0 {
			return "", "", "", errf("BAD_FRAME", "terminal must not send hostToken")
		}
	default:
		return "", "", "", errf("BAD_FRAME", "role must be host or terminal")
	}
	return f.Role, f.Room, f.Device, nil
}

// ValidateData checks a data frame against the sender's room and device.
func ValidateData(f Frame, room, device string) *Error {
	if f.Room != room {
		return errf("BAD_FRAME", "room mismatch")
	}
	if f.Device != device {
		return errf("BAD_FRAME", "device mismatch")
	}
	if !validHex(f.MsgID, 32) {
		return errf("BAD_FRAME", "msgId must be 32 lowercase hex characters")
	}
	if f.Total < 1 || f.Total > MaxMessage {
		return errf("OVERSIZE", "total %d out of range", f.Total)
	}
	wantChunks := (f.Total + ChunkSize - 1) / ChunkSize
	if f.Chunks != wantChunks {
		return errf("BAD_FRAME", "chunks %d, want %d for total %d", f.Chunks, wantChunks, f.Total)
	}
	if f.Chunk < 0 || f.Chunk >= f.Chunks {
		return errf("BAD_FRAME", "chunk %d out of range", f.Chunk)
	}
	wantLen := ChunkSize
	if f.Chunk == f.Chunks-1 {
		wantLen = f.Total - ChunkSize*(f.Chunks-1)
	}
	if len(f.Payload) != wantLen {
		return errf("BAD_FRAME", "chunk payload %d bytes, want %d", len(f.Payload), wantLen)
	}
	return nil
}

func validHex(s string, n int) bool {
	if len(s) != n {
		return false
	}
	for i := 0; i < len(s); i++ {
		c := s[i]
		if !(c >= '0' && c <= '9' || c >= 'a' && c <= 'f') {
			return false
		}
	}
	return true
}

// ErrorFrame builds the relay's error response.
func ErrorFrame(code, message string) Frame {
	return Frame{V: Version, Type: TypeError, Code: code, Message: message}
}

// ReadyFrame builds the response to a successful hello.
func ReadyFrame(room string, role Role, device string) Frame {
	return Frame{V: Version, Type: TypeReady, Room: room, Role: role, Device: device}
}
