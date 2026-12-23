// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

package linuxhost

import (
	"bufio"
	"context"
	"encoding/json"
	"io"
	"sync/atomic"

	"github.com/pepedd864/open-remote/internal/agent"
	"github.com/pepedd864/open-remote/internal/hostio"
)

type activeWorker struct {
	proc   WorkerProcess
	cancel context.CancelFunc
	done   chan struct{}
	// stopping marks an intended exit. Any other one is a crash.
	stopping atomic.Bool
}

func startWorker(ctx context.Context, launchWorker WorkerLauncher, writer *lockedFrameWriter) (*activeWorker, error) {
	wctx, wcancel := context.WithCancel(ctx)
	proc, err := launchWorker(wctx)
	if err != nil {
		wcancel()
		return nil, err
	}
	done := make(chan struct{})
	current := &activeWorker{proc: proc, cancel: wcancel, done: done}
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

	return current, nil
}

// RunGUIAgent leaves registration, approval and session cleanup in the UI.
// The trusted agent emits prepare-video only after validating the local grant.
// Media and input move directly between native processes.
func RunGUIAgent(parent context.Context, cfg agent.Config, ui io.ReadCloser, out io.Writer, launch WorkerLauncher) error {
	ctx, cancel := context.WithCancel(parent)
	defer cancel()
	inR, inW := io.Pipe()
	eventsR, eventsW := io.Pipe()
	writer := &lockedFrameWriter{w: inW}
	defer ui.Close()
	defer eventsR.Close()
	defer inW.Close()
	done := make(chan error, 1)
	go func() {
		err := agent.Run(ctx, cfg, inR, eventsW)
		eventsW.Close()
		done <- err
	}()
	go func() {
		defer cancel()
		defer inW.Close()
		for {
			f, err := hostio.Read(ui)
			if err != nil || f.Kind != hostio.Command || writer.writeFrame(f) != nil {
				return
			}
		}
	}()
	if err := dispatchGUI(ctx, eventsR, out, writer, launch); err != nil {
		return err
	}
	return <-done
}

func dispatchGUI(ctx context.Context, events io.Reader, out io.Writer, writer *lockedFrameWriter, launch WorkerLauncher) error {
	var current *activeWorker
	stop := func() {
		if current == nil {
			return
		}
		current.stopping.Store(true)
		current.proc.Stop()
		current.cancel()
		<-current.done
		current = nil
	}
	defer stop()
	scan := bufio.NewScanner(events)
	scan.Buffer(make([]byte, 16384), 2<<20)
	for scan.Scan() {
		raw := scan.Bytes()
		var ev struct {
			Kind string `json:"kind"`
		}
		if err := json.Unmarshal(raw, &ev); err != nil {
			return err
		}
		ui, native := true, false
		switch ev.Kind {
		case "session-ended", "request":
			stop()
		case "ready", "offline", "heartbeat", "error":
		case "connected", "recovered", "recovering":
			native = true
		default:
			ui, native = false, true
		}
		if ev.Kind == "prepare-video" && current == nil {
			var err error
			current, err = startWorker(ctx, launch, writer)
			if err != nil {
				if err = writer.writeCommand(map[string]string{"kind": "end-session", "error": "Cannot launch desktop capture"}); err != nil {
					return err
				}
				continue
			}
		}
		if native && current != nil {
			if err := current.proc.SendLine(raw); err != nil {
				stop()
				if err = writer.writeCommand(map[string]string{"kind": "end-session", "error": "Desktop capture stopped"}); err != nil {
					return err
				}
			}
		}
		if ui {
			if _, err := out.Write(append(append([]byte(nil), raw...), 10)); err != nil {
				return err
			}
		}
	}
	return scan.Err()
}
