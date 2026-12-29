// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

package hostio

import (
	"bytes"
	"encoding/binary"
	"encoding/json"
	"errors"
	"io"
	"time"
)

const (
	Video         byte = 1
	Audio         byte = 2
	Command       byte = 3
	Clipboard     byte = 4
	VideoAV1      byte = 5 // Raw AV1 OBUs from the host, format-prefixed OBUs to the viewer.
	ClipboardRich byte = 6
	VideoColor    byte = 7
	// Viewer-local IPC only, negotiated by receiveTiming on connect. The first
	// eight payload bytes contain the local monotonic first-packet time in ns.
	VideoTimed       byte = 8
	VideoAV1Timed    byte = 9
	VideoMultiScreen byte = 10
	VideoWindow      byte = 11
	WindowControl    byte = 12
	MaxFrame              = 4 << 20
)

type Frame struct {
	Kind byte
	Data []byte
	At   time.Time // When it was read (set by the agent's reader; for tracing).
}

func FrameLimit(kind byte) uint32 {
	switch kind {
	case ClipboardRich:
		return ClipboardIPCMax
	case VideoColor:
		return ColorIPCMax
	case WindowControl:
		return WindowControlMax
	default:
		return MaxFrame
	}
}

func Read(r io.Reader) (Frame, error) {
	var header [5]byte
	if _, err := io.ReadFull(r, header[:]); err != nil {
		return Frame{}, err
	}
	size := binary.BigEndian.Uint32(header[1:])
	limit := FrameLimit(header[0])
	if size == 0 || size > limit || (header[0] < Video || header[0] > WindowControl) {
		return Frame{}, errors.New("invalid host frame")
	}
	if header[0] == Audio && size > 2048 || header[0] == Command && size > 8192 || header[0] == Clipboard && size > ClipboardWireMax {
		return Frame{}, errors.New("oversize host frame")
	}
	payload := make([]byte, size)
	_, err := io.ReadFull(r, payload)
	return Frame{Kind: header[0], Data: payload}, err
}

func Write(w io.Writer, f Frame) error {
	var header [5]byte
	header[0] = f.Kind
	binary.BigEndian.PutUint32(header[1:], uint32(len(f.Data)))
	if n, err := w.Write(header[:]); err != nil {
		return err
	} else if n != len(header) {
		return io.ErrShortWrite
	}
	n, err := w.Write(f.Data)
	if err == nil && n != len(f.Data) {
		return io.ErrShortWrite
	}
	return err
}

type Approval struct {
	Mode          string `json:"mode"`
	Audio         bool   `json:"audio"`
	Microphone    bool   `json:"microphone,omitempty"`
	Gamepad       bool   `json:"gamepad,omitempty"`
	Clipboard     bool   `json:"clipboard"`
	ClipboardV2   bool   `json:"clipboardV2,omitempty"`
	FileDirectory string `json:"fileDirectory"`
	// A Windows host confirms its selected capture backend before the offer.
	// Older workers leave this absent and keep their command-line behavior.
	MultiScreen *bool `json:"multiScreen,omitempty"`
	// Encoders lists what this host can encode with, as "codec:backend".
	// VideoEncoder is its owner's choice from that list; empty is automatic.
	Encoders     []string `json:"encoders,omitempty"`
	VideoEncoder string   `json:"videoEncoder,omitempty"`
}

const (
	MaxTouchContacts = 10
	MaxTouchID       = 63
	MaxTouchCoord    = 65535

	TouchPhaseDown   = 1
	TouchPhaseMove   = 2
	TouchPhaseUp     = 3
	TouchPhaseCancel = 4
)

// TouchPoints stores up to MaxTouchContacts flat [id, phase, x, y] tuples in a
// fixed-size comparable value so hostio.Input remains comparable with ==.
type TouchPoints struct {
	Count uint8
	Data  [MaxTouchContacts * 4]int32
}

func MakeTouchPoints(values ...int) TouchPoints {
	var tp TouchPoints
	limit := min(len(values), len(tp.Data))
	tp.Count = uint8(limit)
	for i := 0; i < limit; i++ {
		tp.Data[i] = int32(values[i])
	}
	return tp
}

func (t TouchPoints) IsZero() bool  { return t.Count == 0 }
func (t TouchPoints) Len() int      { return int(t.Count) }
func (t TouchPoints) Contacts() int { return int(t.Count) / 4 }

func (t TouchPoints) MarshalJSON() ([]byte, error) {
	if t.Count == 0 {
		return []byte("[]"), nil
	}
	return json.Marshal(t.Data[:t.Count])
}

func (t *TouchPoints) UnmarshalJSON(data []byte) error {
	if bytes.Equal(bytes.TrimSpace(data), []byte("null")) {
		*t = TouchPoints{}
		return nil
	}
	var values []int32
	if err := json.Unmarshal(data, &values); err != nil {
		return err
	}
	if len(values) > len(t.Data) {
		return errors.New("too many touch elements")
	}
	*t = TouchPoints{Count: uint8(len(values))}
	copy(t.Data[:], values)
	return nil
}

// Input is a user gesture in the viewer. Native hosts map browser key names to platform key codes.
type Input struct {
	Kind         string  `json:"kind"`
	X            float64 `json:"x,omitempty"`
	Y            float64 `json:"y,omitempty"`
	AtPointer    bool    `json:"atPointer,omitempty"`
	Button       int     `json:"button,omitempty"`
	Down         bool    `json:"down,omitempty"`
	Key          string  `json:"key,omitempty"`
	Text         string  `json:"text,omitempty"`
	DX           int     `json:"dx,omitempty"`
	DY           int     `json:"dy,omitempty"`
	DisplayEpoch string  `json:"displayEpoch,omitempty"`
	RouteEpoch   string  `json:"routeEpoch,omitempty"`

	TargetDisplay    string `json:"targetDisplay,omitempty"`
	MultiScreenEpoch uint32 `json:"multiScreenEpoch,omitempty"`
	TargetWindow     uint64 `json:"targetWindow,omitempty"`
	WindowEpoch      uint32 `json:"windowEpoch,omitempty"`

	// Compact multi-touch frame (kind == "touch"): flat [id, phase, x, y, ...]
	// tuples (up to 10 contacts) keeping the encoded packet strictly <= 384 bytes
	// even with max-length epochs and target metadata.
	Touch       TouchPoints `json:"t,omitzero"`
	TouchCancel bool        `json:"tc,omitempty"`
}

// ForSecondDisplay permits only gestures anchored to the captured display.
func (input Input) ForSecondDisplay() bool {
	return !input.AtPointer && (input.Kind == "move" || input.Kind == "wheel" ||
		input.Kind == "click" && input.Button == 0 || input.Kind == "release")
}

func (input Input) IsMotion() bool {
	return input.Kind == "move" || input.Kind == "move-relative"
}

// IsTouchEnd reports whether this touch frame cancels all touches or ends at
// least one active contact (up/cancel), so transport rate limits never drop it.
func (input Input) IsTouchEnd() bool {
	if input.Kind != "touch" {
		return false
	}
	if input.TouchCancel {
		return true
	}
	for i := 1; i < int(input.Touch.Count); i += 4 {
		if input.Touch.Data[i] == TouchPhaseUp || input.Touch.Data[i] == TouchPhaseCancel {
			return true
		}
	}
	return false
}

// IsTouchMoveOnly reports whether this touch frame carries only contact motion
// updates (no down/up/cancel transitions), so extreme send backlogs can shed it
// without corrupting active contact lifecycles.
func (input Input) IsTouchMoveOnly() bool {
	n := int(input.Touch.Count)
	if input.Kind != "touch" || input.TouchCancel || n == 0 || n%4 != 0 {
		return false
	}
	for i := 1; i < n; i += 4 {
		if input.Touch.Data[i] != TouchPhaseMove {
			return false
		}
	}
	return true
}

func validTouchInput(input Input) bool {
	if input.AtPointer {
		return false
	}
	n := int(input.Touch.Count)
	if input.TouchCancel {
		return n == 0
	}
	if n < 4 || n%4 != 0 || n/4 > MaxTouchContacts {
		return false
	}
	var seen uint64
	for i := 0; i < n; i += 4 {
		id, phase, x, y := int(input.Touch.Data[i]), int(input.Touch.Data[i+1]), int(input.Touch.Data[i+2]), int(input.Touch.Data[i+3])
		if id < 0 || id > MaxTouchID ||
			phase < TouchPhaseDown || phase > TouchPhaseCancel ||
			x < 0 || x > MaxTouchCoord ||
			y < 0 || y > MaxTouchCoord {
			return false
		}
		bit := uint64(1) << uint(id)
		if seen&bit != 0 {
			return false
		}
		seen |= bit
	}
	return true
}

func ParseInput(data []byte) (Input, bool) {
	var input Input
	if len(data) == 0 || len(data) > 384 || json.Unmarshal(data, &input) != nil {
		return input, false
	}
	if (input.TargetDisplay == "") != (input.MultiScreenEpoch == 0) || input.TargetDisplay != "" && !ValidDisplayID(input.TargetDisplay) {
		return input, false
	}
	if (input.TargetWindow == 0) != (input.WindowEpoch == 0) {
		return input, false
	}
	if input.TargetDisplay != "" && input.TargetWindow != 0 {
		return input, false
	}
	validPosition := input.X >= 0 && input.X <= 1 && input.Y >= 0 && input.Y <= 1
	if input.DisplayEpoch != "" && !ValidDisplayID(input.DisplayEpoch) {
		return input, false
	}
	if input.RouteEpoch != "" && !ValidDisplayID(input.RouteEpoch) {
		return input, false
	}
	validDelta := input.DX >= -1200 && input.DX <= 1200 && input.DY >= -1200 && input.DY <= 1200
	switch input.Kind {
	case "move-relative":
		return input, input.TargetDisplay == "" && input.TargetWindow == 0 && validDelta && (input.DX != 0 || input.DY != 0)
	case "move":
		return input, validPosition
	case "click":
		return input, validPosition && input.Button >= 0 && input.Button <= 4
	case "wheel":
		return input, validPosition && validDelta
	case "touch":
		return input, validTouchInput(input)
	case "key":
		return input, len(input.Key) > 0 && len(input.Key) <= 24
	case "text":
		return input, len(input.Text) > 0 && len(input.Text) <= 96
	case "release", "lock-now":
		return input, true
	case "sas":
		// Ctrl+Alt+Del: a Windows host asks its OpenRemote service for SendSAS.
		return input, true
	case "cursor":
		// Down: draw the host's cursor into the picture (the viewer hides its
		// own); otherwise the viewer shows its own cursor.
		return input, true
	}
	return input, false
}

// EncodeInput retains ordinary text verbatim and leaves room for the optional
// display epoch without inflating harmless '<', '>' and '&' characters.
func EncodeInput(input Input) ([]byte, error) {
	var buffer bytes.Buffer
	encoder := json.NewEncoder(&buffer)
	encoder.SetEscapeHTML(false)
	if err := encoder.Encode(input); err != nil {
		return nil, err
	}
	return bytes.TrimSuffix(buffer.Bytes(), []byte{'\n'}), nil
}

const ClipboardTextMax = 4096
const ClipboardWireMax = 26 << 10

type ClipboardMessage struct {
	Action string `json:"action"`
	Text   string `json:"text,omitempty"`
}

func ParseClipboard(data []byte, reply bool) (ClipboardMessage, bool) {
	var msg ClipboardMessage
	if len(data) == 0 || len(data) > ClipboardWireMax || json.Unmarshal(data, &msg) != nil || len(msg.Text) > ClipboardTextMax {
		return msg, false
	}
	if reply {
		return msg, msg.Action == "text" || msg.Action == "written" || msg.Action == "unavailable"
	}
	return msg, msg.Action == "write" || msg.Action == "read" && msg.Text == ""
}
