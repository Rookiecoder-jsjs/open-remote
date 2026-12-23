// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

package linuxhost

import (
	"bufio"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"github.com/pepedd864/open-remote/internal/agent"
	"github.com/pepedd864/open-remote/internal/filetransfer"
	"github.com/pepedd864/open-remote/internal/hostio"
	sigproto "github.com/pepedd864/open-remote/internal/signal/proto"
	"github.com/pepedd864/open-remote/internal/terminal"
)

// ProbeReport mirrors the JSON emitted by `open-remote-linux-worker --probe`.
type ProbeReport struct {
	Wayland      bool     `json:"wayland"`
	X11          bool     `json:"x11"`
	Capture      string   `json:"capture"`
	FFmpegLoaded bool     `json:"ffmpegLoaded"`
	FFmpegDir    string   `json:"ffmpegDir"`
	H264Vaapi    bool     `json:"h264Vaapi"`
	H264Nvenc    bool     `json:"h264Nvenc"`
	H264Openh264 bool     `json:"h264Openh264"`
	HevcVaapi    bool     `json:"hevcVaapi"`
	VaapiDevice  string   `json:"vaapiDevice"`
	SelectedH264 string   `json:"selectedH264"`
	H264Hardware bool     `json:"h264Hardware"`
	Codecs       []string `json:"codecs"`
	Audio        bool     `json:"audio"`
}

// WorkerProcess abstracts a running native desktop worker for testability.
type WorkerProcess interface {
	SendLine(raw []byte) error
	ReadFrame() (hostio.Frame, error)
	Stop()
}

type WorkerLauncher func(ctx context.Context) (WorkerProcess, error)

// FindWorkerBinary locates open-remote-linux-worker next to open-remote or in standard install paths.
func FindWorkerBinary(explicit string) (string, error) {
	if explicit != "" {
		if info, err := os.Stat(explicit); err == nil && !info.IsDir() {
			return filepath.Abs(explicit)
		}
		return "", fmt.Errorf("worker binary not found: %s", explicit)
	}
	if env := strings.TrimSpace(os.Getenv("OPENREMOTE_LINUX_WORKER")); env != "" {
		if info, err := os.Stat(env); err == nil && !info.IsDir() {
			return filepath.Abs(env)
		}
	}
	var candidates []string
	if exe, err := os.Executable(); err == nil {
		dir := filepath.Dir(exe)
		candidates = append(candidates,
			filepath.Join(dir, "open-remote-linux-worker"),
			filepath.Join(dir, "..", "lib", "open-remote", "open-remote-linux-worker"),
		)
	}
	candidates = append(candidates,
		"/usr/lib/open-remote/open-remote-linux-worker",
		"/usr/local/lib/open-remote/open-remote-linux-worker",
		"/usr/local/bin/open-remote-linux-worker",
		"/usr/bin/open-remote-linux-worker",
	)
	if found, err := exec.LookPath("open-remote-linux-worker"); err == nil {
		candidates = append(candidates, found)
	}
	for _, c := range candidates {
		if info, err := os.Stat(c); err == nil && !info.IsDir() {
			return filepath.Abs(c)
		}
	}
	return "", errors.New("cannot find open-remote-linux-worker; set OPENREMOTE_LINUX_WORKER or install alongside open-remote")
}

func ProbeWorker(ctx context.Context, workerPath string) (ProbeReport, error) {
	pctx, cancel := context.WithTimeout(ctx, 10*time.Second)
	defer cancel()
	cmd := exec.CommandContext(pctx, workerPath, "--probe")
	cmd.Env = ResolveGraphicalEnv(os.Environ())
	out, err := cmd.Output()
	var report ProbeReport
	if jerr := json.Unmarshal(out, &report); jerr != nil {
		if err != nil {
			return ProbeReport{}, fmt.Errorf("probe worker failed: %w", err)
		}
		return ProbeReport{}, fmt.Errorf("invalid probe output: %w", jerr)
	}
	if (!report.X11 && !report.Wayland) || len(report.Codecs) == 0 {
		return report, fmt.Errorf("worker probe incomplete (x11=%t wayland=%t ffmpeg=%t codecs=%v)", report.X11, report.Wayland, report.FFmpegLoaded, report.Codecs)
	}
	return report, nil
}

type execWorker struct {
	cmd    *exec.Cmd
	stdin  io.WriteCloser
	stdout io.ReadCloser
	mu     sync.Mutex
	once   sync.Once
}

func ExecWorkerLauncher(workerPath string) WorkerLauncher {
	return func(ctx context.Context) (WorkerProcess, error) {
		cmd := exec.CommandContext(ctx, workerPath)
		cmd.Env = ResolveGraphicalEnv(os.Environ())
		cmd.Stderr = os.Stderr
		stdin, err := cmd.StdinPipe()
		if err != nil {
			return nil, err
		}
		stdout, err := cmd.StdoutPipe()
		if err != nil {
			_ = stdin.Close()
			return nil, err
		}
		if err := cmd.Start(); err != nil {
			_ = stdin.Close()
			_ = stdout.Close()
			return nil, err
		}
		return &execWorker{cmd: cmd, stdin: stdin, stdout: stdout}, nil
	}
}

func (w *execWorker) SendLine(raw []byte) error {
	w.mu.Lock()
	defer w.mu.Unlock()
	if _, err := w.stdin.Write(raw); err != nil {
		return err
	}
	_, err := w.stdin.Write([]byte{'\n'})
	return err
}

func (w *execWorker) ReadFrame() (hostio.Frame, error) {
	return hostio.Read(w.stdout)
}

func (w *execWorker) Stop() {
	w.once.Do(func() {
		w.mu.Lock()
		_, _ = w.stdin.Write([]byte("{\"kind\":\"end-session\"}\n"))
		_ = w.stdin.Close()
		w.mu.Unlock()
		done := make(chan struct{})
		go func() {
			_ = w.cmd.Wait()
			close(done)
		}()
		select {
		case <-done:
		case <-time.After(1500 * time.Millisecond):
			if w.cmd.Process != nil {
				_ = w.cmd.Process.Kill()
			}
			<-done
		}
		_ = w.stdout.Close()
	})
}

type lockedFrameWriter struct {
	mu sync.Mutex
	w  io.Writer
}

func (l *lockedFrameWriter) writeFrame(f hostio.Frame) error {
	l.mu.Lock()
	defer l.mu.Unlock()
	return hostio.Write(l.w, f)
}

func (l *lockedFrameWriter) writeCommand(v any) error {
	data, err := json.Marshal(v)
	if err != nil {
		return err
	}
	return l.writeFrame(hostio.Frame{Kind: hostio.Command, Data: data})
}

// RunDaemon starts presence (with device-tools / port forwarding), files-host,
// terminal-host, and the resident desktop agent bridged to open-remote-linux-worker.
func RunDaemon(ctx context.Context, cfg Config, workerPath string) error {
	if cfg.Server == "" || cfg.Token == "" || cfg.DeviceID == "" {
		return errors.New("host is not logged in; run `open-remote host login` first")
	}
	worker, err := FindWorkerBinary(workerPath)
	if err != nil {
		return err
	}

	details := CollectDetails()
	var wg sync.WaitGroup

	// 1. Presence + Device Tools + Port Forwarding
	wg.Add(1)
	go func() {
		defer wg.Done()
		_ = RunPresence(ctx, cfg, details)
	}()

	// 2. File Transfer Host
	wg.Add(1)
	go func() {
		defer wg.Done()
		RunFilesHostLoop(ctx, cfg)
	}()

	// 3. Terminal (PTY) Host
	wg.Add(1)
	go func() {
		defer wg.Done()
		RunTerminalHostLoop(ctx, cfg)
	}()

	// 4. Desktop Capture / Control Agent (waits for a graphical session if needed)
	wg.Add(1)
	go func() {
		defer wg.Done()
		for ctx.Err() == nil {
			probe, perr := ProbeWorker(ctx, worker)
			if perr != nil {
				log.Printf("linux-host waiting for desktop/FFmpeg: %v", perr)
				select {
				case <-ctx.Done():
					return
				case <-time.After(3 * time.Second):
				}
				continue
			}
			log.Printf("linux-host desktop ready: capture=%s encoder=%s codecs=%v audio=%t",
				probe.Capture, probe.SelectedH264, probe.Codecs, probe.Audio)
			if err := RunDesktopAgent(ctx, cfg, probe, ExecWorkerLauncher(worker)); err != nil && ctx.Err() == nil {
				log.Printf("linux-host desktop agent exited: %v (restarting in 2s)", err)
				select {
				case <-ctx.Done():
					return
				case <-time.After(2 * time.Second):
				}
			}
		}
	}()

	<-ctx.Done()
	wg.Wait()
	return nil
}

// RunDesktopAgent runs agent.Run in resident account mode and bridges it with
// per-session native workers launched by launchWorker.
func RunDesktopAgent(ctx context.Context, cfg Config, probe ProbeReport, launchWorker WorkerLauncher) error {
	ctx, cancel := context.WithCancel(ctx)
	defer cancel()

	agentInR, agentInW := io.Pipe()
	agentOutR, agentOutW := io.Pipe()
	writer := &lockedFrameWriter{w: agentInW}

	codecs := probe.Codecs
	if len(codecs) == 0 {
		codecs = []string{hostio.CodecH264}
	}
	agentCfg := agent.Config{
		Resident:        true,
		Origin:          cfg.Server,
		Account:         true,
		IncludeLoopback: IsLocalOrigin(cfg.Server),
		Codecs:          codecs,
		PrepareVideo:    true,
		HardwareH264:    probe.H264Hardware,
	}

	agentDone := make(chan error, 1)
	go func() {
		err := agent.Run(ctx, agentCfg, agentInR, agentOutW)
		_ = agentOutW.Close()
		agentDone <- err
	}()
	defer func() {
		_ = agentInW.Close()
		_ = agentOutR.Close()
	}()

	reg := agent.Registration{
		Token: cfg.Token,
		Device: sigproto.Device{
			ID:       cfg.DeviceID,
			Name:     cfg.DeviceName,
			Platform: "linux",
			Accepts:  cfg.Accepts,
		},
	}
	if err := writer.writeCommand(reg); err != nil {
		cancel()
		return err
	}

	type activeWorker struct {
		proc   WorkerProcess
		cancel context.CancelFunc
		done   chan struct{}
		// stopping marks an intended exit. Any other one is a crash.
		stopping atomic.Bool
	}
	var current *activeWorker

	stopCurrent := func() {
		if current == nil {
			return
		}
		current.stopping.Store(true)
		current.proc.Stop()
		current.cancel()
		<-current.done
		current = nil
	}
	defer stopCurrent()

	scanner := bufio.NewScanner(agentOutR)
	scanner.Buffer(make([]byte, 16<<10), 2<<20)
	for scanner.Scan() {
		raw := append([]byte(nil), scanner.Bytes()...)
		var ev agent.Event
		if json.Unmarshal(raw, &ev) != nil {
			continue
		}
		switch ev.Kind {
		case "heartbeat", "bitrate-applied", "bitrate-error", "bitrate-unconfirmed":
			continue
		case "ready":
			log.Printf("linux-host desktop: registered and ready")
		case "offline":
			log.Printf("linux-host desktop: signaling offline, waiting to reconnect")
		case "error":
			log.Printf("linux-host desktop error: %s", ev.Error)
		case "request":
			stopCurrent()
			allowed := (ev.Account && !ev.Assist) || (ev.Assist && ev.Verified)
			if !allowed || !cfg.Accepts {
				_ = writer.writeCommand(hostio.Approval{Mode: "deny"})
				continue
			}
			wctx, wcancel := context.WithCancel(ctx)
			proc, err := launchWorker(wctx)
			if err != nil {
				wcancel()
				log.Printf("linux-host desktop: launch worker failed: %v", err)
				_ = writer.writeCommand(hostio.Approval{Mode: "deny"})
				continue
			}
			done := make(chan struct{})
			current = &activeWorker{proc: proc, cancel: wcancel, done: done}
			go func(p WorkerProcess, d chan struct{}, active *activeWorker) {
				defer close(d)
				for {
					frame, err := p.ReadFrame()
					if err != nil {
						if !active.stopping.Load() {
							_ = writer.writeCommand(map[string]string{"kind": "end-session", "error": "The desktop capture process stopped"})
						}
						return
					}
					if err := writer.writeFrame(frame); err != nil {
						return
					}
				}
			}(proc, done, current)
			fileDir := cfg.FileDirectory
			if fileDir == "" {
				fileDir = DefaultFileDirectory()
			}
			approval := hostio.Approval{
				Mode:          ev.Mode,
				Audio:         probe.Audio,
				Clipboard:     probe.X11,
				ClipboardV2:   probe.X11,
				FileDirectory: fileDir,
			}
			if err := writer.writeCommand(approval); err != nil {
				stopCurrent()
				cancel()
				return err
			}
		case "session-ended":
			stopCurrent()
			if err := writer.writeCommand(map[string]string{"kind": "host-clean"}); err != nil {
				cancel()
				return err
			}
		default:
			if current != nil {
				_ = current.proc.SendLine(raw)
			}
		}
	}

	stopCurrent()
	cancel()
	return <-agentDone
}

// RunFilesHostLoop serves file-transfer sessions continuously for the Linux host.
func RunFilesHostLoop(ctx context.Context, cfg Config) {
	backoff := 500 * time.Millisecond
	for ctx.Err() == nil {
		start := time.Now()
		err := runFilesHostOnce(ctx, cfg)
		if ctx.Err() != nil {
			return
		}
		if err == nil || time.Since(start) > 10*time.Second {
			backoff = 500 * time.Millisecond
		} else {
			log.Printf("linux-host files: %v (retrying in %s)", err, backoff)
			select {
			case <-ctx.Done():
				return
			case <-time.After(backoff):
			}
			backoff = min(15*time.Second, backoff*2)
		}
	}
}

func runFilesHostOnce(ctx context.Context, cfg Config) error {
	inR, inW := io.Pipe()
	outR, outW := io.Pipe()
	done := make(chan error, 1)
	go func() {
		err := filetransfer.RunFilesHost(ctx, filetransfer.SessionConfig{
			Origin:          cfg.Server,
			IncludeLoopback: IsLocalOrigin(cfg.Server),
		}, inR, outW)
		_ = outW.Close()
		done <- err
	}()
	defer func() {
		_ = inW.Close()
		_ = outR.Close()
	}()

	enc := json.NewEncoder(inW)
	if err := enc.Encode(filetransfer.HostRegistration{
		Token: cfg.Token,
		Device: sigproto.Device{
			ID:       cfg.DeviceID,
			Name:     cfg.DeviceName,
			Platform: "linux",
			Accepts:  cfg.Accepts,
		},
	}); err != nil {
		return err
	}

	scan := bufio.NewScanner(outR)
	scan.Buffer(make([]byte, 4096), 256<<10)
	for scan.Scan() {
		var ev filetransfer.HostEvent
		if json.Unmarshal(scan.Bytes(), &ev) != nil {
			continue
		}
		switch ev.Kind {
		case "ready":
			log.Printf("linux-host files: ready")
		case "request":
			mode := "deny"
			if cfg.Accepts && ((ev.Account && !ev.Assist) || (ev.Assist && ev.Verified)) {
				mode = sigproto.ModeFiles
			}
			_ = enc.Encode(filetransfer.HostCommand{Kind: "approval", Mode: mode})
		case "connected":
			log.Printf("linux-host files: session connected (%s)", ev.Route)
		case "ended":
			_ = inW.Close()
			return <-done
		}
	}
	_ = inW.Close()
	return <-done
}

// RunTerminalHostLoop serves remote PTY terminal sessions continuously for the Linux host.
func RunTerminalHostLoop(ctx context.Context, cfg Config) {
	backoff := 500 * time.Millisecond
	for ctx.Err() == nil {
		start := time.Now()
		err := runTerminalHostOnce(ctx, cfg)
		if ctx.Err() != nil {
			return
		}
		if err == nil || time.Since(start) > 10*time.Second {
			backoff = 500 * time.Millisecond
		} else {
			log.Printf("linux-host terminal: %v (retrying in %s)", err, backoff)
			select {
			case <-ctx.Done():
				return
			case <-time.After(backoff):
			}
			backoff = min(15*time.Second, backoff*2)
		}
	}
}

func runTerminalHostOnce(ctx context.Context, cfg Config) error {
	inR, inW := io.Pipe()
	outR, outW := io.Pipe()
	done := make(chan error, 1)
	go func() {
		err := terminal.Run(ctx, cfg.Server, true, IsLocalOrigin(cfg.Server), inR, outW)
		_ = outW.Close()
		done <- err
	}()
	defer func() {
		_ = inW.Close()
		_ = outR.Close()
	}()

	enc := json.NewEncoder(inW)
	if err := enc.Encode(map[string]any{
		"token": cfg.Token,
		"user":  cfg.User,
		"device": sigproto.Device{
			ID:       cfg.DeviceID,
			Name:     cfg.DeviceName,
			Platform: "linux",
			Accepts:  cfg.Accepts,
		},
	}); err != nil {
		return err
	}

	scan := bufio.NewScanner(outR)
	scan.Buffer(make([]byte, 4096), 256<<10)
	for scan.Scan() {
		var ev struct {
			Kind string `json:"kind"`
			ID   string `json:"id"`
		}
		if json.Unmarshal(scan.Bytes(), &ev) != nil {
			continue
		}
		switch ev.Kind {
		case "ready":
			log.Printf("linux-host terminal: ready")
		case "request":
			_ = enc.Encode(map[string]any{
				"kind":  "decision",
				"id":    ev.ID,
				"allow": cfg.Accepts,
			})
		}
	}
	_ = inW.Close()
	return <-done
}
