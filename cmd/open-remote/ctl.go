// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

package main

import (
	"bytes"
	"encoding/base64"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"net/http"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"time"
	"unicode"

	"github.com/pepedd864/open-remote/internal/hostio"
)

// open-remote ctl drives the running OpenRemote app from the command line.
// The app serves a JSON API on 127.0.0.1 and writes its port and a random
// token to ctlInfoPath.

const ctlUsage = `usage: open-remote ctl <command> [args] [-d device] [-json]

app:
  status                         signed-in user, server, open sessions
  devices                        account devices
  connect <device> [-view] [-nowait] [-timeout 30]
  disconnect [device]

session (-d picks one when several are open):
  info | stats | modes           session state, live numbers, resolutions
  displays                       list host displays and the active one
  display <id|index|name|next>   switch the active host display
  timing WxH@Hz                  switch the host's current display mode
  mode <id>                      switch the remote screen resolution
  format <WxH|original> [fps]    picture size box and frame rate
  bitrate <bps|auto>             bitrate ceiling
  move <x> <y>                   pointer, x/y as 0..1 of the remote screen
  click <x> <y> [-button left|middle|right] [-double]
  drag <x1> <y1> <x2> <y2> [-ms 400]
  scroll <x> <y> <dy> [dx]       wheel, positive dy scrolls down
  key <key>[+<key>...]           e.g. cmd+c, ctrl+shift+Escape, KeyA, Enter
  type <text>                    ASCII text, US layout
  release                        release every held key and button
  screenshot [-o <file.png|->]   capture the latest remote frame as PNG
  fullscreen [on|off]            toggle or set the session window's full screen
  raw <cmd> [json-args]          any API command

global flags (may appear before or after the command):
  -d, --device <device>          target session device (id, name, or unique part)
  -json, --json                  compact single-line JSON output
  -h, --help                     show this help`

type ctlInfo struct {
	Port  int    `json:"port"`
	Token string `json:"token"`
	PID   int    `json:"pid"`
}

func ctlPathOverride() string {
	return os.Getenv("OPENREMOTE_CTL_FILE")
}

func ctlInfoPath() (string, error) {
	if p := ctlPathOverride(); p != "" {
		return p, nil
	}
	dir, err := os.UserConfigDir()
	if err != nil {
		return "", err
	}
	return filepath.Join(dir, "OpenRemote", "ctl.json"), nil
}

type ctlClient struct {
	info ctlInfo
	http *http.Client
}

func newCtlClient() (*ctlClient, error) {
	path, err := ctlInfoPath()
	if err != nil {
		return nil, err
	}
	raw, err := os.ReadFile(path)
	if err != nil {
		return nil, fmt.Errorf("OpenRemote is not running (no %s)", path)
	}
	var info ctlInfo
	if err := json.Unmarshal(raw, &info); err != nil || info.Port == 0 || info.Token == "" {
		return nil, fmt.Errorf("unreadable %s", path)
	}
	return &ctlClient{info: info, http: &http.Client{}}, nil
}

func (c *ctlClient) call(cmd string, args map[string]any, timeout time.Duration) (json.RawMessage, error) {
	body, _ := json.Marshal(map[string]any{"cmd": cmd, "args": args})
	req, err := http.NewRequest(http.MethodPost, fmt.Sprintf("http://127.0.0.1:%d/v1", c.info.Port), bytes.NewReader(body))
	if err != nil {
		return nil, err
	}
	req.Header.Set("Authorization", "Bearer "+c.info.Token)
	req.Header.Set("Content-Type", "application/json")
	c.http.Timeout = timeout
	resp, err := c.http.Do(req)
	if err != nil {
		return nil, fmt.Errorf("OpenRemote is not answering (restarted or quit?): %w", err)
	}
	defer resp.Body.Close()
	data, err := io.ReadAll(resp.Body)
	if err != nil {
		return nil, err
	}
	var reply struct {
		OK     bool            `json:"ok"`
		Result json.RawMessage `json:"result"`
		Error  string          `json:"error"`
	}
	if err := json.Unmarshal(data, &reply); err != nil {
		return nil, fmt.Errorf("bad reply (HTTP %d): %s", resp.StatusCode, strings.TrimSpace(string(data)))
	}
	if !reply.OK {
		return nil, errors.New(reply.Error)
	}
	return reply.Result, nil
}

func runCtl(args []string) error {
	return runCtlWith(args, newCtlClient, os.Stdout)
}

// parseCtlArgs extracts global flags (-d/--device, -json/--json, -h/--help)
// regardless of whether they appear before or after the subcommand. Tokens
// after "--" are passed through untouched as positional arguments.
func parseCtlArgs(args []string) (command string, rest []string, device string, asJSON bool, showHelp bool, err error) {
	var filtered []string
	stopGlobal := false
	for i := 0; i < len(args); i++ {
		a := args[i]
		if stopGlobal {
			filtered = append(filtered, a)
			continue
		}
		if a == "--" {
			stopGlobal = true
			continue
		}
		switch {
		case a == "-h" || a == "--help":
			showHelp = true
			continue
		case a == "-json" || a == "--json":
			asJSON = true
			continue
		case strings.HasPrefix(a, "-json=") || strings.HasPrefix(a, "--json="):
			val := a[strings.IndexByte(a, '=')+1:]
			b, parseErr := strconv.ParseBool(val)
			if parseErr != nil {
				return "", nil, "", false, false, fmt.Errorf("invalid value %q for -json", val)
			}
			asJSON = b
			continue
		case a == "-d" || a == "--d" || a == "-device" || a == "--device":
			if i+1 >= len(args) {
				return "", nil, "", false, false, fmt.Errorf("flag %s requires a device argument", a)
			}
			device = args[i+1]
			i++
			continue
		case strings.HasPrefix(a, "-d=") || strings.HasPrefix(a, "--d=") ||
			strings.HasPrefix(a, "-device=") || strings.HasPrefix(a, "--device="):
			device = a[strings.IndexByte(a, '=')+1:]
			continue
		default:
			filtered = append(filtered, a)
		}
	}
	if showHelp || (len(filtered) > 0 && filtered[0] == "help") {
		return "", nil, device, asJSON, true, nil
	}
	if len(filtered) == 0 {
		return "", nil, device, asJSON, false, errors.New(ctlUsage)
	}
	return filtered[0], filtered[1:], device, asJSON, false, nil
}

// runCtlWith is runCtl with the client and output injectable for tests.
func runCtlWith(args []string, connect func() (*ctlClient, error), out io.Writer) error {
	command, rest, device, asJSON, showHelp, err := parseCtlArgs(args)
	if err != nil {
		return err
	}
	if showHelp {
		_, err := fmt.Fprintln(out, ctlUsage)
		return err
	}

	req, err := buildCtlRequest(command, rest, device)
	if err != nil {
		return err
	}
	client, err := connect()
	if err != nil {
		return err
	}
	var result json.RawMessage
	for i, step := range req.steps {
		if i > 0 && step.delay > 0 {
			time.Sleep(step.delay)
		}
		result, err = client.call(step.cmd, step.args, req.timeout)
		if err != nil {
			return err
		}
	}
	if req.screenshot {
		return writeCtlScreenshot(out, result, req.screenshotPath, asJSON)
	}
	return printCtlResult(out, result, asJSON)
}

type ctlStep struct {
	cmd   string
	args  map[string]any
	delay time.Duration // before this step
}

type ctlRequest struct {
	steps          []ctlStep
	timeout        time.Duration
	screenshot     bool
	screenshotPath string
}

func buildCtlRequest(command string, args []string, device string) (ctlRequest, error) {
	one := func(cmd string, a map[string]any) ctlRequest {
		if a == nil {
			a = map[string]any{}
		}
		if device != "" && strings.HasPrefix(cmd, "session.") {
			a["device"] = device
		}
		return ctlRequest{steps: []ctlStep{{cmd: cmd, args: a}}, timeout: 30 * time.Second}
	}
	input := func(events ...[]map[string]any) ctlRequest {
		r := ctlRequest{timeout: 10 * time.Second}
		for i, batch := range events {
			a := map[string]any{"events": batch}
			if device != "" {
				a["device"] = device
			}
			step := ctlStep{cmd: "session.input", args: a}
			if i > 0 {
				step.delay = 16 * time.Millisecond
			}
			r.steps = append(r.steps, step)
		}
		return r
	}
	need := func(n int, what string) error {
		if len(args) < n {
			return fmt.Errorf("usage: open-remote ctl %s %s", command, what)
		}
		return nil
	}

	switch command {
	case "status", "devices":
		return one(command, nil), nil
	case "connect":
		fs := flag.NewFlagSet("connect", flag.ContinueOnError)
		fs.SetOutput(io.Discard)
		view := fs.Bool("view", false, "view only")
		nowait := fs.Bool("nowait", false, "return at once")
		timeout := fs.Int("timeout", 30, "seconds to wait for the picture")
		target, flags := splitPositional(args)
		if err := fs.Parse(flags); err != nil || len(target) != 1 {
			return ctlRequest{}, errors.New("usage: open-remote ctl connect <device> [-view] [-nowait] [-timeout 30]")
		}
		r := one("connect", map[string]any{"device": target[0], "view": *view, "wait": !*nowait, "timeout": *timeout})
		r.timeout = time.Duration(*timeout+10) * time.Second
		return r, nil
	case "disconnect":
		a := map[string]any{}
		if len(args) > 0 {
			a["device"] = args[0]
		} else if device != "" {
			a["device"] = device
		}
		return one("disconnect", a), nil
	case "info", "stats", "modes", "displays":
		return one("session."+command, nil), nil
	case "display":
		if err := need(1, "<id|index|name|next>"); err != nil {
			return ctlRequest{}, err
		}
		r := one("session.display", map[string]any{"display": args[0]})
		r.timeout = 25 * time.Second
		return r, nil
	case "mode":
		if err := need(1, "<id>"); err != nil {
			return ctlRequest{}, err
		}
		r := one("session.mode", map[string]any{"mode": args[0]})
		r.timeout = 30 * time.Second
		return r, nil
	case "timing":
		// timing 3840x2160@120: the host's current display mode.
		if err := need(1, "<WxH@Hz>"); err != nil {
			return ctlRequest{}, err
		}
		var w, h, hz int
		if n, _ := fmt.Sscanf(strings.ReplaceAll(args[0], "@", "x"), "%dx%dx%d", &w, &h, &hz); n != 3 {
			return ctlRequest{}, errors.New("usage: open-remote ctl timing 3840x2160@120")
		}
		r := one("session.timing", map[string]any{"width": w, "height": h, "hz": hz})
		r.timeout = 40 * time.Second
		return r, nil
	case "format":
		if err := need(1, "<WxH|original> [fps]"); err != nil {
			return ctlRequest{}, err
		}
		w, h := 7680, 4320
		if args[0] != "original" {
			var err error
			if w, h, err = parseSize(args[0]); err != nil {
				return ctlRequest{}, err
			}
		}
		fps := 60
		if len(args) > 1 {
			v, err := strconv.Atoi(args[1])
			if err != nil || v < 1 || v > 240 {
				return ctlRequest{}, fmt.Errorf("bad fps %q", args[1])
			}
			fps = v
		}
		return one("session.format", map[string]any{"width": w, "height": h, "fps": fps}), nil
	case "bitrate":
		if err := need(1, "<bps|auto>"); err != nil {
			return ctlRequest{}, err
		}
		if args[0] == "auto" {
			return one("session.bitrate", map[string]any{"bps": nil}), nil
		}
		bps, err := parseBitrate(args[0])
		if err != nil {
			return ctlRequest{}, err
		}
		return one("session.bitrate", map[string]any{"bps": bps}), nil
	case "move":
		if err := need(2, "<x> <y>"); err != nil {
			return ctlRequest{}, err
		}
		x, y, err := parsePoint(args[0], args[1])
		if err != nil {
			return ctlRequest{}, err
		}
		return input([]map[string]any{{"kind": "move", "x": x, "y": y}}), nil
	case "click":
		fs := flag.NewFlagSet("click", flag.ContinueOnError)
		fs.SetOutput(io.Discard)
		buttonName := fs.String("button", "left", "left|middle|right")
		double := fs.Bool("double", false, "double click")
		pos, flags := splitPositional(args)
		if err := fs.Parse(flags); err != nil || len(pos) != 2 {
			return ctlRequest{}, errors.New("usage: open-remote ctl click <x> <y> [-button left|middle|right] [-double]")
		}
		x, y, err := parsePoint(pos[0], pos[1])
		if err != nil {
			return ctlRequest{}, err
		}
		button, ok := map[string]int{"left": 0, "middle": 1, "right": 2}[*buttonName]
		if !ok {
			return ctlRequest{}, fmt.Errorf("bad button %q", *buttonName)
		}
		clicks := 1
		if *double {
			clicks = 2
		}
		batch := []map[string]any{{"kind": "move", "x": x, "y": y}}
		for i := 0; i < clicks; i++ {
			batch = append(batch,
				map[string]any{"kind": "click", "x": x, "y": y, "button": button, "down": true},
				map[string]any{"kind": "click", "x": x, "y": y, "button": button, "down": false})
		}
		return input(batch), nil
	case "drag":
		fs := flag.NewFlagSet("drag", flag.ContinueOnError)
		fs.SetOutput(io.Discard)
		ms := fs.Int("ms", 400, "duration")
		pos, flags := splitPositional(args)
		if err := fs.Parse(flags); err != nil || len(pos) != 4 {
			return ctlRequest{}, errors.New("usage: open-remote ctl drag <x1> <y1> <x2> <y2> [-ms 400]")
		}
		x1, y1, err := parsePoint(pos[0], pos[1])
		if err != nil {
			return ctlRequest{}, err
		}
		x2, y2, err := parsePoint(pos[2], pos[3])
		if err != nil {
			return ctlRequest{}, err
		}
		steps := max(*ms/16, 1)
		batches := [][]map[string]any{{
			{"kind": "move", "x": x1, "y": y1},
			{"kind": "click", "x": x1, "y": y1, "button": 0, "down": true},
		}}
		for i := 1; i <= steps; i++ {
			t := float64(i) / float64(steps)
			batches = append(batches, []map[string]any{{"kind": "move", "x": x1 + (x2-x1)*t, "y": y1 + (y2-y1)*t}})
		}
		batches = append(batches, []map[string]any{{"kind": "click", "x": x2, "y": y2, "button": 0, "down": false}})
		return input(batches...), nil
	case "scroll":
		if err := need(3, "<x> <y> <dy> [dx]"); err != nil {
			return ctlRequest{}, err
		}
		x, y, err := parsePoint(args[0], args[1])
		if err != nil {
			return ctlRequest{}, err
		}
		dy, err := strconv.Atoi(args[2])
		if err != nil {
			return ctlRequest{}, fmt.Errorf("bad dy %q", args[2])
		}
		dx := 0
		if len(args) > 3 {
			if dx, err = strconv.Atoi(args[3]); err != nil {
				return ctlRequest{}, fmt.Errorf("bad dx %q", args[3])
			}
		}
		return input([]map[string]any{{"kind": "wheel", "x": x, "y": y, "dx": clamp(dx, -1200, 1200), "dy": clamp(dy, -1200, 1200)}}), nil
	case "key":
		if err := need(1, "<Code>[+<Code>...]"); err != nil {
			return ctlRequest{}, err
		}
		var codes []string
		for _, k := range strings.Split(args[0], "+") {
			codes = append(codes, keyCode(k))
		}
		return input(chord(codes)), nil
	case "type":
		if err := need(1, "<text>"); err != nil {
			return ctlRequest{}, err
		}
		var batches [][]map[string]any
		for _, r := range strings.Join(args, " ") {
			codes, err := keysForRune(r)
			if err != nil {
				return ctlRequest{}, err
			}
			batches = append(batches, chord(codes))
		}
		return input(batches...), nil
	case "release":
		return input([]map[string]any{{"kind": "release"}}), nil
	case "screenshot":
		fs := flag.NewFlagSet("screenshot", flag.ContinueOnError)
		fs.SetOutput(io.Discard)
		outPath := fs.String("o", "", "output PNG path (default: temp file; - for raw stdout)")
		pos, flags := splitPositional(args)
		if err := fs.Parse(flags); err != nil || len(pos) > 1 {
			return ctlRequest{}, errors.New("usage: open-remote ctl screenshot [-o <file.png|->]")
		}
		targetPath := *outPath
		if targetPath == "" && len(pos) == 1 {
			targetPath = pos[0]
		}
		r := one("session.screenshot", nil)
		r.timeout = 15 * time.Second
		r.screenshot = true
		r.screenshotPath = targetPath
		return r, nil
	case "fullscreen":
		a := map[string]any{}
		if len(args) > 0 {
			switch args[0] {
			case "on":
				a["on"] = true
			case "off":
				a["on"] = false
			default:
				return ctlRequest{}, errors.New("usage: open-remote ctl fullscreen [on|off]")
			}
		}
		return one("session.fullscreen", a), nil
	case "raw":
		if err := need(1, "<cmd> [json-args]"); err != nil {
			return ctlRequest{}, err
		}
		a := map[string]any{}
		if len(args) > 1 {
			if err := json.Unmarshal([]byte(args[1]), &a); err != nil {
				return ctlRequest{}, fmt.Errorf("args must be a JSON object: %w", err)
			}
		}
		r := one(args[0], a)
		r.timeout = 10 * time.Minute
		return r, nil
	}
	return ctlRequest{}, fmt.Errorf("unknown command %q\n\n%s", command, ctlUsage)
}

// splitPositional separates leading positional arguments (which may be
// negative numbers) from the flags after them.
func splitPositional(args []string) (pos, flags []string) {
	for i, a := range args {
		if strings.HasPrefix(a, "-") && len(a) > 1 && !unicode.IsDigit(rune(a[1])) && a[1] != '.' {
			return args[:i], args[i:]
		}
	}
	return args, nil
}

func parsePoint(xs, ys string) (float64, float64, error) {
	x, err1 := strconv.ParseFloat(xs, 64)
	y, err2 := strconv.ParseFloat(ys, 64)
	if err1 != nil || err2 != nil || x < 0 || x > 1 || y < 0 || y > 1 {
		return 0, 0, fmt.Errorf("x and y are fractions of the remote screen, 0..1 (got %s %s)", xs, ys)
	}
	return x, y, nil
}

func parseSize(s string) (int, int, error) {
	w, h, ok := strings.Cut(strings.ToLower(s), "x")
	wi, err1 := strconv.Atoi(w)
	hi, err2 := strconv.Atoi(h)
	if !ok || err1 != nil || err2 != nil || wi < 160 || hi < 120 {
		return 0, 0, fmt.Errorf("bad size %q, want e.g. 1920x1080", s)
	}
	return wi, hi, nil
}

func parseBitrate(s string) (int, error) {
	mult := 1.0
	lower := strings.ToLower(s)
	switch {
	case strings.HasSuffix(lower, "m"):
		mult, lower = 1e6, strings.TrimSuffix(lower, "m")
	case strings.HasSuffix(lower, "k"):
		mult, lower = 1e3, strings.TrimSuffix(lower, "k")
	}
	v, err := strconv.ParseFloat(lower, 64)
	bps := v * mult
	// A positive range check also rejects NaN and both infinities.
	if err != nil || !(bps >= hostio.MinVideoBitrate && bps <= hostio.MaxVideoBitrate) {
		return 0, fmt.Errorf("bad bitrate %q, want %d..%d bps (e.g. 8m) or auto", s, hostio.MinVideoBitrate, hostio.MaxVideoBitrate)
	}
	return int(bps), nil
}

func clamp(v, lo, hi int) int { return min(max(v, lo), hi) }

var keyAliases = map[string]string{
	"cmd": "MetaLeft", "command": "MetaLeft", "meta": "MetaLeft", "win": "MetaLeft",
	"ctrl": "ControlLeft", "control": "ControlLeft", "shift": "ShiftLeft",
	"alt": "AltLeft", "option": "AltLeft", "opt": "AltLeft",
	"enter": "Enter", "return": "Enter", "esc": "Escape", "escape": "Escape", "tab": "Tab",
	"space": "Space", "backspace": "Backspace", "delete": "Delete", "del": "Delete",
	"up": "ArrowUp", "down": "ArrowDown", "left": "ArrowLeft", "right": "ArrowRight",
	"home": "Home", "end": "End", "pageup": "PageUp", "pagedown": "PageDown",
}

// keyCode accepts KeyboardEvent.code names as is, plus short aliases
// (cmd, ctrl, enter ...) and single letters or digits.
func keyCode(k string) string {
	if c, ok := keyAliases[strings.ToLower(k)]; ok {
		return c
	}
	if len(k) == 1 {
		if codes, err := keysForRune(unicode.ToLower(rune(k[0]))); err == nil && len(codes) == 1 {
			return codes[0]
		}
	}
	return k
}

// chord presses codes in order and releases them in reverse.
func chord(codes []string) []map[string]any {
	var batch []map[string]any
	for _, c := range codes {
		batch = append(batch, map[string]any{"kind": "key", "key": c, "down": true})
	}
	for i := len(codes) - 1; i >= 0; i-- {
		batch = append(batch, map[string]any{"kind": "key", "key": codes[i], "down": false})
	}
	return batch
}

var plainKeys = map[rune]string{
	' ': "Space", '\n': "Enter", '\t': "Tab", '-': "Minus", '=': "Equal", '[': "BracketLeft", ']': "BracketRight",
	'\\': "Backslash", ';': "Semicolon", '\'': "Quote", '`': "Backquote", ',': "Comma", '.': "Period", '/': "Slash",
}

var shiftedKeys = map[rune]string{
	'!': "Digit1", '@': "Digit2", '#': "Digit3", '$': "Digit4", '%': "Digit5", '^': "Digit6", '&': "Digit7",
	'*': "Digit8", '(': "Digit9", ')': "Digit0", '_': "Minus", '+': "Equal", '{': "BracketLeft", '}': "BracketRight",
	'|': "Backslash", ':': "Semicolon", '"': "Quote", '~': "Backquote", '<': "Comma", '>': "Period", '?': "Slash",
}

// keysForRune is the US-layout chord typing r.
func keysForRune(r rune) ([]string, error) {
	switch {
	case r >= 'a' && r <= 'z':
		return []string{"Key" + string(unicode.ToUpper(r))}, nil
	case r >= 'A' && r <= 'Z':
		return []string{"ShiftLeft", "Key" + string(r)}, nil
	case r >= '0' && r <= '9':
		return []string{"Digit" + string(r)}, nil
	}
	if c, ok := plainKeys[r]; ok {
		return []string{c}, nil
	}
	if c, ok := shiftedKeys[r]; ok {
		return []string{"ShiftLeft", c}, nil
	}
	return nil, fmt.Errorf("cannot type %q (ASCII only; use the remote's clipboard for other text)", r)
}

func writeCtlScreenshot(out io.Writer, result json.RawMessage, targetPath string, compact bool) error {
	var payload struct {
		PNG    string `json:"png"`
		Width  int    `json:"width"`
		Height int    `json:"height"`
	}
	if err := json.Unmarshal(result, &payload); err != nil || payload.PNG == "" {
		return errors.New("bad screenshot reply from OpenRemote")
	}
	pngBytes, err := base64.StdEncoding.DecodeString(payload.PNG)
	if err != nil {
		return fmt.Errorf("decode screenshot PNG: %w", err)
	}
	if targetPath == "-" {
		_, err := out.Write(pngBytes)
		return err
	}
	var savedPath string
	if targetPath == "" {
		f, err := os.CreateTemp("", "openremote-screenshot-*.png")
		if err != nil {
			return err
		}
		savedPath = f.Name()
		_, werr := f.Write(pngBytes)
		cerr := f.Close()
		if werr != nil {
			return werr
		}
		if cerr != nil {
			return cerr
		}
	} else {
		if dir := filepath.Dir(targetPath); dir != "" && dir != "." {
			if err := os.MkdirAll(dir, 0o755); err != nil {
				return err
			}
		}
		if err := os.WriteFile(targetPath, pngBytes, 0o600); err != nil {
			return err
		}
		savedPath = targetPath
	}
	summary, _ := json.Marshal(map[string]any{
		"path":   savedPath,
		"width":  payload.Width,
		"height": payload.Height,
		"bytes":  len(pngBytes),
	})
	return printCtlResult(out, summary, compact)
}

func printCtlResult(out io.Writer, result json.RawMessage, compact bool) error {
	if compact {
		_, err := fmt.Fprintln(out, string(result))
		return err
	}
	var buf bytes.Buffer
	if err := json.Indent(&buf, result, "", "  "); err != nil {
		_, err = fmt.Fprintln(out, string(result))
		return err
	}
	_, err := fmt.Fprintln(out, buf.String())
	return err
}
