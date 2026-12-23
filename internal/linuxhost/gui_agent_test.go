// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

package linuxhost

import (
	"bytes"
	"context"
	"io"
	"strings"
	"testing"

	"github.com/pepedd864/open-remote/internal/hostio"
)

type testGUIWorker struct {
	commands []string
	stopped  chan struct{}
	sent     bool
}

func (w *testGUIWorker) SendLine(line []byte) error {
	w.commands = append(w.commands, string(line))
	return nil
}
func (w *testGUIWorker) Stop() { close(w.stopped) }
func (w *testGUIWorker) ReadFrame() (hostio.Frame, error) {
	if !w.sent {
		w.sent = true
		return hostio.Frame{Kind: hostio.Video, Data: []byte("test-picture")}, nil
	}
	<-w.stopped
	return hostio.Frame{}, io.EOF
}

func TestGUIBridge(t *testing.T) {
	for _, approved := range []bool{false, true} {
		var ui, agent bytes.Buffer
		calls := 0
		w := &testGUIWorker{stopped: make(chan struct{})}
		launch := func(context.Context) (WorkerProcess, error) { calls++; return w, nil }
		events := "{\"kind\":\"request\"}\n"
		if approved {
			events += "{\"kind\":\"prepare-video\"}\n{\"kind\":\"connected\"}\n{\"kind\":\"keyframe\"}\n"
		}
		events += "{\"kind\":\"session-ended\"}\n"
		if err := dispatchGUI(t.Context(), strings.NewReader(events), &ui, &lockedFrameWriter{w: &agent}, launch); err != nil {
			t.Fatal(err)
		}
		if !strings.Contains(ui.String(), "request") || !strings.Contains(ui.String(), "session-ended") ||
			strings.Contains(ui.String(), "keyframe") || strings.Contains(ui.String(), "test-picture") {
			t.Fatalf("unexpected UI messages: %s", ui.String())
		}
		if approved {
			f, err := hostio.Read(&agent)
			if calls != 1 || len(w.commands) != 3 || !strings.Contains(ui.String(), "connected") || err != nil ||
				f.Kind != hostio.Video || string(f.Data) != "test-picture" || agent.Len() != 0 {
				t.Fatal("media routing", calls, w.commands, err)
			}
		} else if calls != 0 || agent.Len() != 0 {
			t.Fatal("worker or approval without prepare-video")
		}
	}
}
