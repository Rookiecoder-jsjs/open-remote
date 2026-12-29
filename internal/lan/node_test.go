// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

package lan

import (
	"context"
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"

	"github.com/pepedd864/open-remote/internal/rtc"
	sig "github.com/pepedd864/open-remote/internal/signal/client"
	"github.com/pepedd864/open-remote/internal/signal/proto"
	"github.com/pion/webrtc/v4"
)

type fixture struct {
	*node
	events  chan event
	origin  string
	address string
}

func fixtureFor(t testing.TB, id string) fixture {
	t.Helper()
	return fixtureOn(t, id, net.IP.IsLoopback, routable)
}
func fixtureOn(t testing.TB, id string, allowed, routed func(net.IP) bool, internet ...func(net.IP) bool) fixture {
	t.Helper()
	events := make(chan event, 64)
	n, err := newNode(t.Context(), command{Device: Device{ID: strings.Repeat(id, 32), Name: "desktop " + id, Platform: "windows"}, Seed: hex.EncodeToString(randBytes()), Visible: true}, func(e event) { events <- e })
	if err != nil {
		t.Fatal(err)
	}
	n.allowed, n.routable = allowed, routed
	for _, f := range internet {
		n.internet = f
	}
	server := httptest.NewServer(http.HandlerFunc(n.bridge))
	t.Cleanup(server.Close)
	ln, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { ln.Close(); n.close() })
	go func() {
		for {
			c, err := ln.Accept()
			if err != nil {
				return
			}
			go n.serve(c)
		}
	}()
	return fixture{n, events, server.URL, ln.Addr().String()}
}
func randBytes() []byte { b := make([]byte, 32); rand.Read(b); return b }
func (f fixture) event(t *testing.T, k string) event {
	t.Helper()
	deadline := time.After(4 * time.Second)
	for {
		select {
		case e := <-f.events:
			if e["kind"] == k {
				return e
			}
		case <-deadline:
			t.Fatal("missing", k)
		}
	}
}
func pairFixtures(t *testing.T, a, b fixture, approve bool) {
	t.Helper()
	result := make(chan error, 1)
	go func() { result <- a.discover(command{Kind: "pair", Device: b.self, Address: b.address}) }()
	x, y := a.event(t, "confirm"), b.event(t, "confirm")
	if x["code"] != y["code"] || len(x["code"].(string)) != 6 {
		t.Fatal("comparison mismatch")
	}
	for f, e := range map[fixture]event{a: x, b: y} {
		f.mu.Lock()
		if pending := f.pending[e["id"].(string)]; pending != nil {
			pending <- approve
		}
		f.mu.Unlock()
	}
	if (<-result == nil) != approve {
		t.Fatal("pair result")
	}
	if approve {
		b.event(t, "paired")
	}
}
func TestSingleRefusalDismissesBothDialogs(t *testing.T) {
	for _, initiator := range []bool{false, true} {
		a, b := fixtureFor(t, "a"), fixtureFor(t, "b")
		done := make(chan error, 1)
		go func() { done <- a.discover(command{Kind: "pair", Device: b.self, Address: b.address}) }()
		x, y := a.event(t, "confirm"), b.event(t, "confirm")
		reject, request := b, y
		if initiator {
			reject, request = a, x
		}
		reject.mu.Lock()
		reject.pending[request["id"].(string)] <- false
		reject.mu.Unlock()
		a.event(t, "dismiss")
		b.event(t, "dismiss")
		if <-done == nil {
			t.Fatal("refusal succeeded")
		}
		if _, ok := a.peer(b.self.ID); ok {
			t.Fatal("initiator kept peer")
		}
		if _, ok := b.peer(a.self.ID); ok {
			t.Fatal("recipient kept peer")
		}
	}
}

func TestReject(t *testing.T) {
	a, b := fixtureFor(t, "a"), fixtureFor(t, "b")
	pairFixtures(t, a, b, false)
	if _, ok := a.peer(b.self.ID); ok {
		t.Fatal("denied pairing persisted")
	}
	if onLink(net.IPv4(8, 8, 8, 8)) || onLink(net.IPv4(127, 0, 0, 1)) {
		t.Fatal("off-link accepted")
	}
	if _, err := sig.DialAuthorized(t.Context(), a.origin, "controller", b.hostToken); err == nil {
		t.Fatal("wrong capability")
	}
}
func TestPairedSession(t *testing.T) {
	a, b := fixtureFor(t, "a"), fixtureFor(t, "b")
	if err := a.discover(command{Kind: "probe", Address: b.address}); err != nil || a.event(t, "seen")["trusted"] != false {
		t.Fatal("probe")
	}
	pairFixtures(t, a, b, true)
	other := fixtureFor(t, "b")
	if err := a.discover(command{Kind: "probe", Address: other.address}); err == nil {
		t.Fatal("key replacement")
	}
	if err := a.discover(command{Kind: "probe", Address: b.address}); err != nil || a.event(t, "seen")["trusted"] != true {
		t.Fatal("trusted probe")
	}
	p, _ := a.peer(b.self.ID)
	ctx, cancel := context.WithTimeout(t.Context(), 12*time.Second)
	defer cancel()
	host, e := sig.DialAuthorized(ctx, b.origin, "account/host", b.hostToken)
	if e != nil {
		t.Fatal(e)
	}
	defer host.CloseNow()
	viewer, e := sig.DialAuthorized(ctx, a.origin, "controller", p.token)
	if e != nil {
		t.Fatal(e)
	}
	defer viewer.CloseNow()
	if e = sig.Write(ctx, host, message{Kind: "register", Device: &proto.Device{ID: b.self.ID, Accepts: true}}); e != nil {
		t.Fatal(e)
	}
	must := func(which, kind string) message {
		t.Helper()
		ws := host
		if which == "viewer" {
			ws = viewer
		}
		m, err := sig.Read(ctx, ws)
		if err != nil || m.Kind != kind {
			t.Fatalf("%s waiting for %s got %s %v", which, kind, m.Kind, err)
		}
		return m
	}
	must("host", "ready")
	if e = sig.Write(ctx, viewer, message{Kind: "join", Mode: proto.ModeControl, Target: b.self.ID, Source: a.self.ID, Profile: "balanced"}); e != nil {
		t.Fatal(e)
	}
	must("viewer", "waiting")
	req := must("host", "request")
	if req.Account || req.Verified || !req.LAN || req.Source != a.self.ID {
		t.Fatal("wrong trust scope")
	}
	if e = sig.Write(ctx, host, message{Kind: "approval", Mode: proto.ModeView, Audio: true}); e != nil {
		t.Fatal(e)
	}
	pc := func(m message) *webrtc.PeerConnection {
		t.Helper()
		if m.Mode != proto.ModeView || !m.LAN || m.LANIP != "127.0.0.1" || m.Account || m.RelayOnly || len(m.ICEServers) != 0 {
			t.Fatal("grant")
		}
		se := webrtc.SettingEngine{}
		rtc.RestrictLAN(&se, m)
		conn, err := webrtc.NewAPI(webrtc.WithSettingEngine(se)).NewPeerConnection(rtc.PeerConfig(m))
		if err != nil {
			t.Fatal(err)
		}
		t.Cleanup(func() { conn.Close() })
		return conn
	}
	h, v := pc(must("host", "accepted")), pc(must("viewer", "accepted"))
	opened := make(chan struct{})
	dc, err := h.CreateDataChannel("check", nil)
	if err != nil {
		t.Fatal(err)
	}
	dc.OnOpen(func() { close(opened) })
	offer, err := h.CreateOffer(nil)
	if err != nil {
		t.Fatal(err)
	}
	if err = rtc.Gather(ctx, h, offer, 3*time.Second); err != nil {
		t.Fatal(err)
	}
	if err = sig.Write(ctx, host, message{Kind: "offer", SDP: h.LocalDescription().SDP}); err != nil {
		t.Fatal(err)
	}
	if err = v.SetRemoteDescription(webrtc.SessionDescription{Type: webrtc.SDPTypeOffer, SDP: must("viewer", "offer").SDP}); err != nil {
		t.Fatal(err)
	}
	answer, err := v.CreateAnswer(nil)
	if err != nil {
		t.Fatal(err)
	}
	if err = rtc.Gather(ctx, v, answer, 3*time.Second); err != nil {
		t.Fatal(err)
	}
	if err = sig.Write(ctx, viewer, message{Kind: "answer", SDP: v.LocalDescription().SDP}); err != nil {
		t.Fatal(err)
	}
	if err = h.SetRemoteDescription(webrtc.SessionDescription{Type: webrtc.SDPTypeAnswer, SDP: must("host", "answer").SDP}); err != nil {
		t.Fatal(err)
	}
	select {
	case <-opened:
	case <-ctx.Done():
		t.Fatal("no direct channel")
	}
	b.forget(a.self.ID)
	must("viewer", "end")
	if _, ok := b.peer(a.self.ID); ok {
		t.Fatal("revocation failed")
	}
}
func TestPairedServiceRequests(t *testing.T) {
	t.Run("automatic", func(t *testing.T) { testPairedServiceRequests(t, true) })
	t.Run("ask", func(t *testing.T) { testPairedServiceRequests(t, false) })
}

func testPairedServiceRequests(t *testing.T, automatic bool) {
	for _, mode := range []string{proto.ModeControl, proto.ModeView, proto.ModeFiles, proto.ModeTerminal} {
		t.Run(mode, func(t *testing.T) {
			a, b := fixtureFor(t, "a"), fixtureFor(t, "b")
			pairFixtures(t, a, b, true)
			b.mu.Lock()
			b.automatic[a.self.ID] = automatic
			b.mu.Unlock()
			ctx, cancel := context.WithTimeout(t.Context(), 8*time.Second)
			defer cancel()
			host, err := sig.DialAuthorized(ctx, b.origin, "account/"+roleFor(mode), b.hostToken)
			if err != nil {
				t.Fatal(err)
			}
			defer host.CloseNow()
			if err = sig.Write(ctx, host, message{Kind: "register", Source: a.self.ID, Device: &proto.Device{ID: b.self.ID, Accepts: true}}); err != nil {
				t.Fatal(err)
			}
			if ready, err := sig.Read(ctx, host); err != nil || ready.Kind != "ready" {
				t.Fatal(ready, err)
			}
			pair, _ := a.peer(b.self.ID)
			viewer, err := sig.DialAuthorized(ctx, a.origin, "controller", pair.token)
			if err != nil {
				t.Fatal(err)
			}
			defer viewer.CloseNow()
			if err = sig.Write(ctx, viewer, message{Kind: "join", Source: a.self.ID, Target: b.self.ID, Mode: mode, Profile: "balanced"}); err != nil {
				t.Fatal(err)
			}
			if waiting, err := sig.Read(ctx, viewer); err != nil || waiting.Kind != "waiting" {
				t.Fatal(waiting, err)
			}
			req, err := sig.Read(ctx, host)
			if err != nil || req.Kind != "request" || req.Mode != mode || req.Source != a.self.ID || !req.LAN || req.Verified != automatic || req.Account || req.Assist {
				t.Fatalf("wrong pairing or mode: %+v, %v", req, err)
			}
			if err = sig.Write(ctx, host, message{Kind: "approval", Mode: mode, Files: mode == proto.ModeFiles}); err != nil {
				t.Fatal(err)
			}
			if accepted, err := sig.Read(ctx, viewer); err != nil || accepted.Kind != "accepted" || accepted.Mode != mode || accepted.Files != (mode == proto.ModeFiles) {
				t.Fatal(accepted, err)
			}
			if accepted, err := sig.Read(ctx, host); err != nil || accepted.Kind != "accepted" || accepted.Mode != mode {
				t.Fatal(accepted, err)
			}
		})
	}
}

func TestServicesBoundToPair(t *testing.T) {
	a, b := fixtureFor(t, "a"), fixtureFor(t, "b")
	request := command{ID: b.self.ID, Operation: "profile", Ref: "1"}
	if a.call(request)["data"] != nil {
		t.Fatal("unpaired profile")
	}
	pairFixtures(t, a, b, true)
	done := make(chan event, 1)
	go func() { done <- a.call(request) }()
	e := b.event(t, "request")
	if e["id"] != a.self.ID || e["operation"] != "profile" {
		t.Fatal("wrong peer or operation")
	}
	b.mu.Lock()
	ch := b.replies[e["ref"].(string)]
	b.mu.Unlock()
	raw, _ := json.Marshal(event{"wallpaper": strings.Repeat("w", 128<<10)})
	ch <- raw
	if len((<-done)["data"].(json.RawMessage)) != len(raw) {
		t.Fatal("profile truncated")
	}
	request.Operation = "map"
	if a.call(request)["data"] != nil {
		t.Fatal("port mapping should not be forwarded")
	}
	b.forget(a.self.ID)
	request.Operation = "profile"
	if a.call(request)["data"] != nil {
		t.Fatal("revoked peer")
	}
}

func TestRun(t *testing.T) {
	in, src := io.Pipe()
	out, dst := io.Pipe()
	done := make(chan error, 1)
	go func() { done <- RunController(t.Context(), in, dst) }()
	enc := json.NewEncoder(src)
	enc.Encode(command{Kind: "init", Host: true, Device: Device{ID: strings.Repeat("a", 32), Name: "mobile", Platform: "ios"}, Seed: hex.EncodeToString(randBytes())})
	var e event
	if json.NewDecoder(out).Decode(&e) != nil || e["port"] != float64(0) || e["kind"] != "ready" {
		t.Fatal("expected controller only")
	}
	enc.Encode(command{Kind: "resume"})
	enc.Encode(command{Kind: "stop"})
	if err := <-done; err != nil {
		t.Fatal(err)
	}
}

func TestLocalBridgeRebindsAfterSocketReclaim(t *testing.T) {
	ctx, cancel := context.WithCancel(t.Context())
	defer cancel()

	origins := make(chan string, 4)
	handler := http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.WriteHeader(http.StatusOK)
	})
	b, initial, err := startLocalBridge(ctx, handler, func(next string) {
		origins <- next
	})
	if err != nil {
		t.Fatal(err)
	}
	defer b.close()

	client := &http.Client{Timeout: 2 * time.Second}
	resp, err := client.Get(initial)
	if err != nil {
		t.Fatalf("initial request failed: %v", err)
	}
	resp.Body.Close()

	// Simulate iOS background suspension reclaiming the listening TCP socket,
	// while another process temporarily occupies the previous port so rebind
	// must move to a new ephemeral port and emit the updated origin.
	b.mu.Lock()
	oldLn := b.ln
	oldAddr := b.addr
	b.mu.Unlock()
	_ = oldLn.Close()
	blocker, err := net.Listen("tcp4", oldAddr)
	if err == nil {
		defer blocker.Close()
	}

	var rebound string
	select {
	case rebound = <-origins:
	case <-time.After(3 * time.Second):
		t.Fatal("timed out waiting for localBridge rebind")
	}
	if blocker != nil && rebound == initial {
		t.Fatalf("expected new port while old port was busy, got %s", rebound)
	}

	resp, err = client.Get(rebound)
	if err != nil {
		t.Fatalf("rebound request to %s failed: %v", rebound, err)
	}
	resp.Body.Close()

	// ensureAlive on a healthy listener must not disrupt or rebind it.
	b.ensureAlive()
	select {
	case extra := <-origins:
		t.Fatalf("unexpected rebind on healthy listener: %s", extra)
	case <-time.After(150 * time.Millisecond):
	}
}
