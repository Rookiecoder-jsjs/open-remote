// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

// Package viewer negotiates remote sessions for native user interfaces. The UI
// handles platform video/audio rendering and local input capture.
package viewer

import (
	"bufio"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http/httptrace"
	"net/url"
	"sync"
	"sync/atomic"
	"time"

	"github.com/coder/websocket"
	"github.com/pepedd864/open-remote/internal/filetransfer"
	"github.com/pepedd864/open-remote/internal/hostio"
	"github.com/pepedd864/open-remote/internal/logging"
	"github.com/pepedd864/open-remote/internal/rtc"
	sigclient "github.com/pepedd864/open-remote/internal/signal/client"
	sigproto "github.com/pepedd864/open-remote/internal/signal/proto"
	"github.com/pion/webrtc/v4"
	"github.com/wlynxg/anet"
)

type Command struct {
	NativePixels     bool                `json:"nativePixels,omitempty"`
	StreamModes      []hostio.StreamMode `json:"streamModes,omitempty"`
	Handoff          bool                `json:"handoff,omitempty"`
	ResumeHandoff    bool                `json:"resumeHandoff,omitempty"`
	NetworkHandle    uint64              `json:"networkHandle,omitempty"`
	AWDLRisk         *bool               `json:"awdlRisk,omitempty"`
	MultiScreenEpoch uint32              `json:"multiScreenEpoch,omitempty"`

	MultiScreen      bool            `json:"multiscreen,omitempty"`
	WindowRemote     bool            `json:"windowRemote,omitempty"`
	Paused           bool            `json:"paused,omitempty"`
	Slot             uint8           `json:"slot,omitempty"`
	WindowID         uint64          `json:"windowId,omitempty"`
	KnownIcons       []string        `json:"knownIcons,omitempty"`
	Codec            string          `json:"codec,omitempty"`
	Kind             string          `json:"kind"`
	Code             string          `json:"code,omitempty"`
	Target           string          `json:"target,omitempty"`
	DisplayID        string          `json:"displayId,omitempty"`
	AssistTarget     string          `json:"assistTarget,omitempty"`
	VerifyCode       string          `json:"verifyCode,omitempty"`
	UseFavoriteCode  bool            `json:"useFavoriteCode,omitempty"`
	SaveFavoriteCode bool            `json:"saveFavoriteCode,omitempty"`
	Token            string          `json:"token,omitempty"`
	Source           string          `json:"source,omitempty"`
	Mode             string          `json:"mode,omitempty"`
	Profile          string          `json:"profile,omitempty"`
	RelayOnly        bool            `json:"relayOnly,omitempty"`
	ObserveStartup   bool            `json:"observeStartup,omitempty"`
	Input            json.RawMessage `json:"input,omitempty"`
	Clip             json.RawMessage `json:"clip,omitempty"`
	Path             string          `json:"path,omitempty"`
	ID               string          `json:"id,omitempty"`
	Bitrate          int             `json:"bitrate,omitempty"`
	AutoBitrate      bool            `json:"autoBitrate,omitempty"`
	FixedSize        bool            `json:"fixedSize,omitempty"`
	LimitWidth       int             `json:"limitWidth,omitempty"`
	LimitHeight      int             `json:"limitHeight,omitempty"`
	FPS              int             `json:"fps,omitempty"`
	Display          string          `json:"display,omitempty"`
	Width            int             `json:"width,omitempty"`
	Height           int             `json:"height,omitempty"`
	SystemScale      int             `json:"systemScale,omitempty"`
	Scale            int             `json:"scale,omitempty"`
	RefreshMilliHz   int             `json:"refreshMilliHz,omitempty"`
	Phase            string          `json:"phase,omitempty"`
	AppID            string          `json:"appId,omitempty"`
	Epoch            uint32          `json:"epoch,omitempty"`
	InstallDriver    bool            `json:"installDriver,omitempty"`
	Packet           []byte          `json:"packet,omitempty"`
	Enabled          bool            `json:"enabled,omitempty"`
	// session-set: the host's privacy, lock and sound settings.
	Session *hostio.SessionSettings `json:"session,omitempty"`

	PadType string               `json:"padType,omitempty"`
	Gamepad *hostio.GamepadState `json:"gamepad,omitempty"`

	Unlock *hostio.UnlockRequest `json:"unlock,omitempty"`

	ObserveStreamHealth bool `json:"observeStreamHealth,omitempty"`
	ReceiveTiming       bool `json:"receiveTiming,omitempty"`
}

type Event struct {
	StreamBlocks      []hostio.StreamBlock `json:"streamBlocks,omitempty"`
	StreamModes       []hostio.StreamMode  `json:"streamModes,omitempty"`
	StreamCapsVersion int                  `json:"streamCapsVersion,omitempty"`
	NativePixels      bool                 `json:"nativePixels,omitempty"`
	AdaptationNotice  bool                 `json:"adaptationNotice,omitempty"`
	AWDLRisk          *bool                `json:"awdlRisk,omitempty"`
	ScreenSlot        uint8                `json:"slot,omitempty"`

	MultiScreenStats *hostio.MultiScreenStats `json:"multiscreenStats,omitempty"`

	MultiScreen     *hostio.MultiScreenLayout      `json:"multiscreen,omitempty"`
	Codec           string                         `json:"codec,omitempty"`
	CodecPreference string                         `json:"codecPreference,omitempty"`
	Codecs          []hostio.VideoCodecOption      `json:"codecs,omitempty"`
	Cursor          *hostio.CursorState            `json:"cursor,omitempty"`
	Kind            string                         `json:"kind"`
	State           string                         `json:"state,omitempty"`
	Stage           string                         `json:"stage,omitempty"`
	ElapsedMs       *int64                         `json:"elapsedMs,omitempty"`
	Startup         *hostio.StartupTiming          `json:"startup,omitempty"`
	ViewerInput     *hostio.ViewerInputDiagnostics `json:"viewerInput,omitempty"`
	HostInput       *hostio.HostInputDiagnostics   `json:"hostInput,omitempty"`
	StreamHealth    *hostio.StreamHealth           `json:"streamHealth,omitempty"`
	Mode            string                         `json:"mode,omitempty"`
	ViewOnly        *bool                          `json:"viewOnly,omitempty"`
	Profile         string                         `json:"profile,omitempty"`
	Route           string                         `json:"route,omitempty"`
	// RouteProtocol describes the ICE candidate pair, not the connection
	// from either endpoint to a TURN server. Retained for existing clients.
	RouteProtocol         string                  `json:"routeProtocol,omitempty"`
	LocalCandidateType    string                  `json:"localCandidateType,omitempty"`
	RemoteCandidateType   string                  `json:"remoteCandidateType,omitempty"`
	RelayID               string                  `json:"relayId,omitempty"`
	LocalRelayProtocol    string                  `json:"localRelayProtocol,omitempty"`
	RTT                   *int                    `json:"rtt,omitempty"`
	VideoFPS              *float64                `json:"videoFps,omitempty"`
	VideoKbps             *float64                `json:"videoKbps,omitempty"`
	Loss                  *float64                `json:"loss,omitempty"`
	LocalAddress          string                  `json:"localAddress,omitempty"`
	RemoteAddress         string                  `json:"remoteAddress,omitempty"`
	HostEnv               *hostio.HostEnvironment  `json:"hostEnv,omitempty"`
	ColorDiagnostics      *hostio.ColorDiagnostics `json:"colorDiagnostics,omitempty"`
	Modes                 []hostio.DisplayMode    `json:"modes,omitempty"`
	Encoder               string                  `json:"encoder,omitempty"`
	Capture               string                  `json:"capture,omitempty"`
	EncoderBackend        string                  `json:"encoderBackend,omitempty"`
	EncoderFallback       bool                    `json:"encoderFallback,omitempty"`
	EncoderFallbackReason string                  `json:"encoderFallbackReason,omitempty"`
	GPUName               string                  `json:"gpuName,omitempty"`
	GPUDriverVersion      string                  `json:"gpuDriverVersion,omitempty"`
	// frame-stats: per-frame milliseconds on the host (capture, encode,
	// send) and here (assemble: first packet to a complete frame).
	CaptureMs        *float64                 `json:"captureMs,omitempty"`
	CaptureSource    string                   `json:"captureSource,omitempty"`
	EncodeMs         float64                  `json:"encodeMs,omitempty"`
	SendMs           float64                  `json:"sendMs,omitempty"`
	PresentFPS       *float64                 `json:"presentFps,omitempty"`
	AssembleMs       float64                  `json:"assembleMs,omitempty"`
	SenderIntervalMs *float64                 `json:"senderIntervalMs,omitempty"`
	Channel          string                   `json:"channel,omitempty"`
	Clip             *hostio.ClipboardMessage `json:"clip,omitempty"`
	RichClip         *hostio.RichClipboard    `json:"richClip,omitempty"`
	Audio            bool                     `json:"audio,omitempty"`
	Epoch            uint32                   `json:"epoch,omitempty"`
	Low              uint8                    `json:"low,omitempty"`
	High             uint8                    `json:"high,omitempty"`
	Files            bool                     `json:"files,omitempty"`
	Clipboard        bool                     `json:"clipboard,omitempty"`
	Progress         *float64                 `json:"progress,omitempty"`
	Name             string                   `json:"name,omitempty"`
	Error            string                   `json:"error,omitempty"`
	ErrorCode        string                   `json:"errorCode,omitempty"`
	ID               string                   `json:"id,omitempty"`
	Bitrate          int                      `json:"bitrate,omitempty"`
	MaxBitrate       int                      `json:"maxBitrate,omitempty"`
	ExtendedSizes    bool                     `json:"extendedSizes,omitempty"`
	VideoFormat      bool                     `json:"videoFormat,omitempty"`
	NativeTouch      bool                     `json:"nativeTouch,omitempty"`
	LimitWidth       int                      `json:"limitWidth,omitempty"`
	LimitHeight      int                      `json:"limitHeight,omitempty"`
	Width            int                      `json:"width,omitempty"`
	Height           int                      `json:"height,omitempty"`
	FPS              int                      `json:"fps,omitempty"`
	Target           int                      `json:"target,omitempty"`
	Display          string                   `json:"display,omitempty"`
	Current          string                   `json:"current,omitempty"`
	Displays         []hostio.DisplayInfo     `json:"displays,omitempty"`
	MaxVirtual       int                      `json:"maxVirtual,omitempty"`
	Fatal            bool                     `json:"fatal,omitempty"`
	Retryable        bool                     `json:"retryable,omitempty"`
	AppID            string                   `json:"appId,omitempty"`
	OK               bool                     `json:"ok,omitempty"`
	Status           string                   `json:"status,omitempty"`
	// session-state: the host's privacy, lock and sound settings in effect.
	Session *hostio.SessionSettings `json:"session,omitempty"`

	Unlock *hostio.UnlockReply `json:"unlock,omitempty"`
}

type output struct {
	mu     sync.Mutex
	writer io.Writer
}

type signalingError struct {
	message string
	code    string
}

func (e *signalingError) Error() string { return e.message }

type videoCounters struct {
	frames atomic.Uint64
	bytes  atomic.Uint64
}

type peerChannel struct {
	peer    *webrtc.PeerConnection
	channel *webrtc.DataChannel
}

type viewerPeerState struct {
	peer  *webrtc.PeerConnection
	state webrtc.PeerConnectionState
}

func (o *output) write(kind byte, body []byte) error {
	o.mu.Lock()
	defer o.mu.Unlock()
	return hostio.Write(o.writer, hostio.Frame{Kind: kind, Data: body})
}

func (o *output) event(event Event) {
	logging.Event(event.Kind)
	if data, err := json.Marshal(event); err == nil {
		kind := hostio.Command
		if event.Kind == hostio.ClipboardChannel {
			kind = hostio.ClipboardRich
		}
		o.write(kind, data)
	}
}

// DecodableCodecs are the video codecs the native viewer can decode, told
// to the host in the answer (see hostio.AdvertiseCodecs).
var DecodableCodecs = []string{hostio.CodecH264}

// SoftwareCodecs are the DecodableCodecs without GPU decoding on this machine
// (see hostio.AdvertiseSoftCodecs).
var SoftwareCodecs []string

// Run speaks line-delimited JSON on stdin and framed binary media/events on stdout.
func Run(ctx context.Context, origin string, includeLoopback bool, input io.Reader, out io.Writer) error {
	return RunWithCodecs(ctx, origin, includeLoopback, DecodableCodecs, input, out)
}

// RunWithCodecs runs a viewer session advertising the given decodable video codecs.
func RunWithCodecs(ctx context.Context, origin string, includeLoopback bool, codecs []string, input io.Reader, out io.Writer) error {
	writer := &output{writer: out}
	err := runWithCodecs(ctx, origin, includeLoopback, codecs, input, writer, false)
	if err != nil && !errors.Is(err, context.Canceled) {
		event := Event{Kind: "error", Error: err.Error()}
		var remote *signalingError
		if errors.As(err, &remote) {
			event.ErrorCode = remote.code
		} else if errors.Is(err, rtc.ErrSignaling) {
			event.ErrorCode = sigproto.ErrSignalDisconnected
		} else if errors.Is(err, rtc.ErrRecovery) {
			event.ErrorCode = sigproto.ErrRecoveryFailed
		}
		writer.event(event)
	}
	return err
}

// RunLoopback limits signaling, relay and ICE candidates to local endpoints.
func RunLoopback(ctx context.Context, origin string, input io.Reader, out io.Writer) error {
	u, err := url.Parse(origin)
	if err != nil || u.Scheme != "http" || u.Hostname() != "127.0.0.1" || u.Port() == "" || u.User != nil || u.Path != "" || u.RawQuery != "" || u.Fragment != "" {
		return fmt.Errorf("本地查看器仅允许 IPv4 回环信令")
	}
	writer := &output{writer: out}
	err = runWithCodecs(ctx, origin, true, DecodableCodecs, input, writer, true)
	if err != nil && !errors.Is(err, context.Canceled) {
		writer.event(Event{Kind: "error", Error: err.Error()})
	}
	return err
}

type viewerSession struct {
	origin              string
	multiScreen         multiScreenViewer
	windowRemote        windowRemoteViewer
	observeStreamHealth bool
	receiveTiming       bool

	ctx             context.Context
	includeLoopback bool
	loopbackOnly    bool
	out             *output
	accepted        sigproto.Message

	commands    <-chan Command
	signals     <-chan sigproto.Message
	remoteEnded atomic.Bool
	endReason   atomic.Pointer[signalingError]
	recovery    rtc.Recovery
	mobile      *mobileHandoff
	watchPath   <-chan time.Time
	initial     initialCandidates
	pc          *webrtc.PeerConnection
	peers       []*webrtc.PeerConnection
	states      chan viewerPeerState
	opens       chan peerChannel
	fileReplies chan filetransfer.Message
	meters      *videoCounters
	mediaOutput *routeMedia
	frameClock  frameClock

	displayMu            sync.Mutex
	displayList          hostio.DisplayMessage
	displayPendingID     string
	displayPendingSlot   uint8
	displayPendingTarget string
	displayEpoch         string
	displaySeen          bool

	color            colorViewer
	fec              *fecReceiver
	nativeCodecs     []string
	channels         map[string]*webrtc.DataChannel
	cursorWanted     bool
	richClipboard    *hostio.ClipboardSender
	launchReadySent  bool
	unlockReadySent  bool
	micAvailableSent bool
	gamepad          *gamepadSender
	stats            *time.Ticker
	deadline         *time.Timer
	isConnected      bool
	startupStage     func(string)
	awdlRisk         *bool
	mediaPaused      bool
	mediaPauseDirty  bool
	observeStartup   bool
	inputDiagnostics hostio.ViewerInputDiagnostics
	startupConnected bool
	canRejoin        bool
	legacyRejoin     <-chan time.Time
	measured         time.Time
	previousFrames   uint64
	previousBytes    uint64
	previousReceived int64
	previousLost     int64
	uploading        bool
	uploadDone       chan error
}

func (s *viewerSession) close() {
	if s.gamepad != nil {
		s.gamepad.close()
	}
	if s.deadline != nil {
		s.deadline.Stop()
	}
	if s.stats != nil {
		s.stats.Stop()
	}
	for i := len(s.peers) - 1; i >= 0; i-- {
		viewerFECs.Delete(s.peers[i])
		_ = s.peers[i].Close()
	}
}

func runWithCodecs(ctx context.Context, origin string, includeLoopback bool, codecs []string, input io.Reader, out *output, loopbackOnly bool) error {
	if len(codecs) == 0 {
		codecs = DecodableCodecs
	}
	ctx, cancel := context.WithCancel(ctx)
	defer cancel()
	commands := make(chan Command, 32)
	go func() {
		defer close(commands)
		scan := bufio.NewScanner(input)
		scan.Buffer(make([]byte, 4096), hostio.ClipboardIPCMax)
		for scan.Scan() {
			var cmd Command
			if json.Unmarshal(scan.Bytes(), &cmd) != nil {
				continue
			}
			if len(scan.Bytes()) > 48<<10 && cmd.Kind != hostio.ClipboardChannel {
				continue
			}
			select {
			case commands <- cmd:
			case <-ctx.Done():
				return
			}
		}
	}()
	var join Command
	select {
	case join = <-commands:
	case <-ctx.Done():
		return ctx.Err()
	case <-time.After(5 * time.Second):
		return fmt.Errorf("缺少连接信息")
	}
	guest := len(join.Code) == 10 && join.Target == "" && join.AssistTarget == "" && join.Token == ""
	account := join.Code == "" && len(join.Target) == 32 && join.AssistTarget == "" && len(join.Token) == 64
	assist := join.Code == "" && join.Target == "" && len(join.AssistTarget) == 9 && len(join.Token) == 64
	display := join.Mode == sigproto.ModeDisplay
	if join.Kind != "connect" || (!guest && !account && !assist) ||
		(display && (!account || len(join.DisplayID) != 32)) ||
		(!display && join.Mode != sigproto.ModeView && join.Mode != sigproto.ModeControl) {
		return fmt.Errorf("连接信息无效")
	}
	if _, ok := sigproto.VideoProfile(join.Profile); !ok {
		return fmt.Errorf("画质设置无效")
	}
	setup, stop := context.WithTimeout(ctx, 90*time.Second)
	defer stop()
	started := time.Now()
	startupStage := func(stage string) {
		if !join.ObserveStartup && !join.ObserveStreamHealth {
			return
		}
		elapsed := time.Since(started).Milliseconds()
		out.event(Event{Kind: "startup-stage", Stage: stage, ElapsedMs: &elapsed})
	}
	out.event(Event{Kind: "state", State: "connecting"})
	startupStage("signal_start")
	// Resolve through the chosen transport (including proxy DNS) before
	// connecting. Bound a black-holed TCP handshake independently of approval.
	dial := setup
	cancelDial := func() {}
	lan := sigclient.LocalCapability(origin, join.Token)
	mobileAccount := account && !display && !loopbackOnly && !lan
	handoff := mobileAccount && join.Handoff
	resumeHandoff := mobileAccount && join.ResumeHandoff
	if account && !display && !handoff {
		dial, cancelDial = context.WithTimeout(setup, 5*time.Second)
	}
	if !handoff && (join.ObserveStartup || join.ObserveStreamHealth) {
		if originURL, e := url.Parse(origin); e == nil && net.ParseIP(originURL.Hostname()) != nil {
			startupStage("dns_literal")
		}
		dial = httptrace.WithClientTrace(dial, &httptrace.ClientTrace{
			DNSStart: func(httptrace.DNSStartInfo) { startupStage("dns_start") },
			DNSDone: func(info httptrace.DNSDoneInfo) {
				if info.Err == nil {
					startupStage("dns_ready")
				} else {
					startupStage("dns_failed")
				}
			},
		})
	}
	connect := func() (*websocket.Conn, error) {
		if handoff {
			return sigclient.DialHandoff(setup, origin, join.Token, join.NetworkHandle, startupStage)
		}
		if account && !display && !loopbackOnly && !lan && join.NetworkHandle != 0 {
			return sigclient.DialInitial(dial, origin, join.Token, join.NetworkHandle, startupStage)
		}
		return sigclient.DialAuthorized(dial, origin, "controller", join.Token)
	}
	ws, err := connect()
	cancelDial()
	if err != nil {
		startupStage("signal_failed")
		var server *sigclient.ServerError
		if errors.As(err, &server) {
			return &signalingError{code: server.Code, message: server.Error()}
		}
		var network net.Error
		if account && !display && (errors.As(err, &network) || errors.Is(err, context.DeadlineExceeded)) {
			return &signalingError{code: "network_unavailable", message: err.Error()}
		}
		return fmt.Errorf("无法连接服务器：%w", err)
	}
	defer ws.CloseNow()
	startupStage("signal_ready")
	if err = sigclient.Write(setup, ws, sigproto.Message{
		Kind:             "join",
		Trickle:          mobileAccount,
		Handoff:          resumeHandoff,
		ICERestart:       !loopbackOnly && !display,
		Code:             join.Code,
		Target:           join.Target,
		DisplayID:        join.DisplayID,
		AssistTarget:     join.AssistTarget,
		VerifyCode:       join.VerifyCode,
		UseFavoriteCode:  join.UseFavoriteCode,
		SaveFavoriteCode: join.SaveFavoriteCode,
		Source:           join.Source,
		Mode:             join.Mode,
		Profile:          join.Profile,
		RelayOnly:        join.RelayOnly,
	}); err != nil {
		return err
	}
	startupStage("request_sent")
	read := func(want string) (sigproto.Message, error) {
		msg, err := sigclient.Read(setup, ws)
		if err != nil {
			return msg, &signalingError{code: sigproto.ErrSessionTimeout, message: "连接已结束或等待超时"}
		}
		if msg.Kind == "error" {
			if msg.ErrorCode == "account_host_unavailable" {
				startupStage("host_registering")
			}
			return msg, &signalingError{message: msg.Error, code: msg.ErrorCode}
		}
		if msg.Kind == "end" {
			if reason := endError(msg); reason != nil {
				return msg, reason
			}
			return msg, fmt.Errorf("被控端在连接建立前结束了会话")
		}
		if msg.Kind != want {
			return msg, fmt.Errorf("连接状态有误")
		}
		return msg, nil
	}
	if _, err = read("waiting"); err != nil {
		return err
	}
	startupStage("waiting")
	out.event(Event{Kind: "state", State: "waiting"})
	accepted, err := read("accepted")
	if err != nil {
		return err
	}
	if accepted.LAN != lan {
		return fmt.Errorf("局域网授权不匹配")
	}
	if join.RelayOnly && !accepted.RelayOnly {
		return fmt.Errorf("信令服务器不支持指定安全中转")
	}
	if loopbackOnly && !sigproto.OnlyLoopbackTURN(accepted.ICEServers) {
		return fmt.Errorf("本地查看器仅允许回环中继")
	}
	if (display && (accepted.Mode != sigproto.ModeDisplay || accepted.Audio || accepted.Clipboard || accepted.Files)) ||
		(!display && accepted.Mode != sigproto.ModeView && (accepted.Mode != sigproto.ModeControl || join.Mode != sigproto.ModeControl)) {
		return fmt.Errorf("返回的控制权限无效")
	}
	accepted.Trickle = accepted.Trickle && mobileAccount && accepted.ICERestart
	accepted.Handoff = resumeHandoff && accepted.ICERestart && accepted.Handoff && accepted.ResumeID != ""
	startupStage("accepted")
	out.event(Event{Kind: "accepted", State: "negotiating", Mode: accepted.Mode, Profile: accepted.Profile, Audio: accepted.Audio, Files: accepted.Files, Clipboard: accepted.Clipboard})
	s := &viewerSession{
		origin:              origin,
		multiScreen:         multiScreenViewer{enabled: join.MultiScreen && !loopbackOnly && (accepted.Mode == sigproto.ModeControl || accepted.Mode == sigproto.ModeView)},
		windowRemote:        windowRemoteViewer{enabled: join.WindowRemote && !loopbackOnly && (accepted.Mode == sigproto.ModeControl || accepted.Mode == sigproto.ModeView)},
		observeStreamHealth: join.ObserveStreamHealth && (accepted.Mode == sigproto.ModeControl || accepted.Mode == sigproto.ModeView),
		receiveTiming:       join.ReceiveTiming,

		canRejoin:       account && !display && !loopbackOnly && !lan,
		nativeCodecs:    codecs,
		ctx:             ctx,
		startupStage:    startupStage,
		observeStartup:  join.ObserveStartup,
		includeLoopback: includeLoopback,
		loopbackOnly:    loopbackOnly,
		out:             out,
		accepted:        accepted,
		commands:        commands,
		states:          make(chan viewerPeerState, 16),
		opens:           make(chan peerChannel, 16),
		fileReplies:     make(chan filetransfer.Message, 4),
		meters:          &videoCounters{},
		channels:        make(map[string]*webrtc.DataChannel),
		uploadDone:      make(chan error, 1),
	}
	defer rtc.BeginWirelessMedia()()
	defer s.close()
	// The accepted message already contains the approved ICE servers. Gather
	// concurrently with the host, before waiting for its SDP.
	if err := s.createInitialPeer(); err != nil {
		return err
	}
	offer, err := read("offer")
	if err != nil {
		return err
	}
	startupStage("offer_received")
	if loopbackOnly && !hostio.LoopbackRouteSDP(offer.SDP) {
		return fmt.Errorf("本地连接仅允许回环候选")
	}

	s.multiScreen.enabled = s.multiScreen.enabled && hostio.SupportsMultiScreen(offer.SDP)
	s.windowRemote.enabled = s.windowRemote.enabled && hostio.SupportsWindowRemote(offer.SDP)
	if offer.GatherMs != nil && (join.ObserveStartup || join.ObserveStreamHealth) {
		out.event(Event{Kind: "startup-stage", Stage: "host_gather_duration", ElapsedMs: offer.GatherMs})
		if offer.RelayMs != nil {
			out.event(Event{Kind: "startup-stage", Stage: "host_relay_duration", ElapsedMs: offer.RelayMs})
		}
	}
	if err := s.answerInitialPeer(setup, offer.SDP); err != nil {
		return err
	}
	answerSDP := hostio.AdvertiseCodecs(s.pc.LocalDescription().SDP, codecs)
	answerSDP = hostio.AdvertiseSoftCodecs(answerSDP, SoftwareCodecs)
	answerSDP = hostio.AdvertiseFEC(answerSDP, hostio.FECXOR1)
	if s.multiScreen.enabled {
		answerSDP = hostio.AdvertiseMultiScreen(answerSDP)
	}
	if s.windowRemote.enabled {
		answerSDP = hostio.AdvertiseWindowRemote(answerSDP)
	}
	if err = sigclient.Write(setup, ws, sigproto.Message{Kind: "answer", SDP: answerSDP}); err != nil {
		return err
	}
	startupStage("answer_sent")
	if !s.accepted.RelayOnly {
		if err := s.initial.apply(s.pc, false); err != nil {
			return fmt.Errorf("无法添加初始网络路径：%w", err)
		}
	}
	if accepted.Handoff {
		s.mobile = &mobileHandoff{socket: ws, token: join.Token, source: join.Source, target: join.Target, network: join.NetworkHandle}
		defer s.closeMobile()
	}
	s.recovery.Mobile = accepted.Handoff
	s.recovery.Init(ctx, accepted.ICERestart && !loopbackOnly && !display, func(msg sigproto.Message) error {
		writeCtx, stop := context.WithTimeout(ctx, 3*time.Second)
		defer stop()
		if s.mobile != nil {
			return sigclient.Write(writeCtx, s.mobile.socket, msg)
		}
		return sigclient.Write(writeCtx, ws, msg)
	})
	if s.canRejoin && !s.recovery.Enabled {
		s.recovery.Network = rtc.NetworkChanges(ctx)
	}
	s.listen(ws)
	s.stats = time.NewTicker(1500 * time.Millisecond)
	s.deadline = time.NewTimer(rtc.InitialPeerTimeout(s.accepted, 24*time.Second))
	return s.run()
}

func (s *viewerSession) createInitialPeer() error {
	se := webrtc.SettingEngine{}
	rtc.ConfigureSettings(&se, s.includeLoopback, s.loopbackOnly, hostio.ClipboardWireMax)
	rtc.ConfigureRestartChecks(&se, s.accepted.ICERestart)
	rtc.ConfigureNomination(&se, s.accepted, s.canRejoin)
	if s.accepted.Handoff {
		rtc.ConfigureHandoff(&se, s.accepted.RelayOnly)
	}
	rtc.RestrictLAN(&se, s.accepted)
	config := rtc.PeerConfig(s.accepted)
	if s.canRejoin {
		config.ICECandidatePoolSize = 1
	}
	s.stage("gather_start")
	pc, err := newAPI(se).NewPeerConnection(config)
	if err != nil {
		return err
	}
	s.pc = pc
	s.peers = append(s.peers, pc)
	s.fec = newFECReceiver()
	viewerFECs.Store(pc, s.fec)
	var relay, gathered atomic.Bool
	observe := func(c *webrtc.ICECandidate) {
		if c != nil && c.Typ == webrtc.ICECandidateTypeRelay && relay.CompareAndSwap(false, true) {
			s.stage("relay_candidate")
		}
	}
	if s.accepted.Trickle {
		s.recovery.Initial.Arm(pc, observe)
		s.stage("trickle_enabled")
	} else {
		pc.OnICECandidate(observe)
	}
	gatherDone := func() {
		if gathered.CompareAndSwap(false, true) {
			s.stage("gather_complete")
		}
	}
	pc.OnICEGatheringStateChange(func(state webrtc.ICEGatheringState) {
		if state == webrtc.ICEGatheringStateComplete {
			gatherDone()
		}
	})
	if pc.ICEGatheringState() == webrtc.ICEGatheringStateComplete {
		gatherDone()
	}
	pc.OnICEConnectionStateChange(func(state webrtc.ICEConnectionState) {
		switch state {
		case webrtc.ICEConnectionStateChecking:
			s.stage("ice_checking")
		case webrtc.ICEConnectionStateConnected:
			s.stage("ice_connected")
		}
	})
	pc.SCTP().Transport().OnStateChange(func(state webrtc.DTLSTransportState) {
		switch state {
		case webrtc.DTLSTransportStateConnecting:
			s.stage("dtls_start")
		case webrtc.DTLSTransportStateConnected:
			s.stage("dtls_ready")
		}
	})
	initialPeer := pc
	pc.OnConnectionStateChange(func(state webrtc.PeerConnectionState) {
		select {
		case s.states <- viewerPeerState{peer: initialPeer, state: state}:
		case <-s.ctx.Done():
		}
	})
	s.mediaOutput = &routeMedia{active: initialPeer, out: s.out, meters: s.meters, clock: &s.frameClock, receiveTiming: s.receiveTiming, firstPicture: func() {
		if s.startupStage != nil {
			s.startupStage("first_encoded_frame_received")
		}
	}, displayFrame: func(id string) {
		s.observedDisplayFrame(id, 0)
	}, allowDisplayFrame: func(id string) bool {
		return s.allowDisplayFrame(id, 0)
	}}
	var firstPair, firstVideo atomic.Bool
	if s.observeStartup {
		pc.SCTP().Transport().ICETransport().OnSelectedCandidatePairChange(func(pair *webrtc.ICECandidatePair) {
			if pair != nil && firstPair.CompareAndSwap(false, true) {
				s.stage("first_selected_pair")
			}
		})
	}
	pc.OnTrack(func(track *webrtc.TrackRemote, _ *webrtc.RTPReceiver) {
		if slot := hostio.WindowSlot(track.ID()); slot != 0 {
			s.receiveWindowTrack(initialPeer, track, slot)
			return
		}
		if slot := hostio.MultiScreenSlot(track.ID()); slot != 0 {
			s.receiveMultiScreenTrack(initialPeer, track, slot)
			return
		}
		// Pion fires OnTrack after the first RTP packet by default. Exclude
		// audio and auxiliary screens, even when they arrive first.
		if s.observeStartup && track.Kind() == webrtc.RTPCodecTypeVideo && firstVideo.CompareAndSwap(false, true) {
			s.stage("first_video_rtp")
		}
		receive(initialPeer, track, s.mediaOutput)
	})
	pc.OnDataChannel(func(dc *webrtc.DataChannel) { s.handleChannel(initialPeer, dc) })
	return nil
}

func (s *viewerSession) answerInitialPeer(setup context.Context, offerSDP string) error {
	pc := s.pc
	if s.canRejoin && (!s.includeLoopback || s.accepted.Handoff) {
		// Use Pion’s Android-aware provider. Restricted netlink can make
		// net.InterfaceAddrs empty while the ICE agent already sees wlan0.
		networks, _ := anet.InterfaceAddrs()
		offerSDP, s.initial = splitInitialOffer(offerSDP, networks)
		if len(s.initial.first) > 0 {
			s.stage("initial_candidates_staged")
		}
	}
	if err := pc.SetRemoteDescription(webrtc.SessionDescription{Type: webrtc.SDPTypeOffer, SDP: offerSDP}); err != nil {
		return fmt.Errorf("无法协商媒体：%w", err)
	}
	// A relay-only join has no direct path to block. Start permission
	// creation before advertising the relay to avoid dropping the host's
	// first check. Mixed joins signal first to keep LAN independent of TURN.
	if s.accepted.RelayOnly {
		if err := s.initial.apply(pc, true); err != nil {
			return fmt.Errorf("无法添加中继网络路径：%w", err)
		}
	}
	answer, err := pc.CreateAnswer(nil)
	if err != nil {
		return err
	}
	return s.recovery.Initial.Local(setup, pc, answer)
}

func (s *viewerSession) handlePeerState(st viewerPeerState) (bool, error) {
	if st.peer != s.pc {
		return false, nil
	}
	switch st.state {
	case webrtc.PeerConnectionStateConnected:
		if s.recovery.Timeout != nil && s.pc.ConnectionState() != webrtc.PeerConnectionStateConnected {
			return false, nil
		}
		if s.recovery.Timeout != nil {
			s.stage("ice_restored")
		}
		s.recovery.Connected()
		s.legacyRejoin = nil
		// Anchor the first complete statistics window to the new connection.
		// The old tick can otherwise fire before the one-second minimum.
		if s.stats != nil {
			s.stats.Reset(1500 * time.Millisecond)
		}
		if s.startupStage != nil && !s.startupConnected {
			s.startupConnected = true
			s.startupStage("peer_connected")
		}
		s.deadline.Stop()
		s.isConnected = true
		s.setGamepadOnline(true)
		s.measured = time.Now()
		s.previousFrames, s.previousBytes = s.meters.frames.Load(), s.meters.bytes.Load()
		s.out.event(Event{Kind: "state", State: "connected"})
		s.out.event(selectedRoute(s.pc))
		s.syncMediaPause()
		s.maybeEmitLaunchReady()
		s.maybeEmitUnlockReady()
		s.maybeEmitMicrophoneAvailable()
		s.maybeEmitGamepadAvailable()
	case webrtc.PeerConnectionStateDisconnected, webrtc.PeerConnectionStateFailed:
		if s.remoteEnded.Load() {
			return true, nil
		}
		if s.accepted.Mode == sigproto.ModeDisplay || !s.startupConnected {
			s.awaitRemoteEnd(300 * time.Millisecond)
			if !s.startupConnected && sigproto.DirectOnly(s.accepted) {
				return true, errDirectOnly
			}
			return true, fmt.Errorf("媒体连接中断")
		}
		if st.state == webrtc.PeerConnectionStateFailed && !s.recovery.Enabled {
			if s.awaitRemoteEnd(120 * time.Millisecond) {
				return true, nil
			}
			return true, s.rejoinError()
		}
		err := s.recoverPath()
		if err == nil && s.remoteEnded.Load() {
			return true, nil
		}
		return err != nil, err
	case webrtc.PeerConnectionStateClosed:
		// The media connection can close just before the reason arrives.
		s.awaitRemoteEnd(300 * time.Millisecond)
		return true, nil
	}
	return false, nil
}

func (s *viewerSession) handleChannelOpen(opened peerChannel) {
	if opened.peer != s.pc {
		return
	}
	dc := opened.channel
	s.channels[dc.Label()] = dc
	if dc.Label() == "quality-v1" {
		s.frameClock.begin(opened.peer, dc, time.Now())
		s.sendAWDLRisk(dc)
		if s.mediaPaused || s.mediaPauseDirty {
			s.mediaPauseDirty = true
			s.syncMediaPause()
		}
		if s.observeStreamHealth {
			_ = dc.SendText(`{"kind":"` + hostio.ObserveStreamHealth + `"}`)
		}
	}
	if s.observeStartup && dc.Label() == "quality-v1" {
		_ = dc.SendText(`{"kind":"observe-startup"}`)
		if s.accepted.Mode == sigproto.ModeControl {
			_ = dc.SendText(`{"kind":"observe-input"}`)
		}
	}
	if dc.Label() == hostio.ClipboardChannel {
		s.richClipboard = &hostio.ClipboardSender{Channel: dc}
	}
	if dc.Label() == hostio.CursorChannel {
		s.syncCursorSubscription()
	}
	s.out.event(Event{Kind: "channel", Channel: dc.Label()})
	s.maybeEmitLaunchReady()
	s.maybeEmitUnlockReady()
	s.maybeEmitMicrophoneAvailable()
	s.maybeEmitGamepadAvailable()
}

func (s *viewerSession) maybeEmitUnlockReady() {
	if !s.unlockReadySent && s.isConnected && s.accepted.Mode == sigproto.ModeControl {
		if dc := s.channels[hostio.UnlockChannel]; dc != nil && dc.ReadyState() == webrtc.DataChannelStateOpen {
			s.unlockReadySent = true
			s.out.event(Event{Kind: "unlock-ready"})
		}
	}
}

func (s *viewerSession) maybeEmitLaunchReady() {
	if s.launchReadySent || !s.isConnected || s.accepted.Mode != sigproto.ModeControl {
		return
	}
	if dc := s.channels["launch-v1"]; dc != nil && dc.ReadyState() == webrtc.DataChannelStateOpen {
		s.launchReadySent = true
		s.out.event(Event{Kind: "launch-ready"})
	}
}

func (s *viewerSession) sampleStats() {
	if s.isConnected && time.Since(s.measured) >= time.Second {
		now := time.Now()
		s.frameClock.begin(s.pc, s.channels["quality-v1"], now)
		frames, bytes := s.meters.frames.Load(), s.meters.bytes.Load()
		seconds := now.Sub(s.measured).Seconds()
		frameRate := float64(frames-s.previousFrames) / seconds
		kbps := float64(bytes-s.previousBytes) * 8 / 1000 / seconds
		sample := selectedRoute(s.pc)
		sample.VideoFPS, sample.VideoKbps = &frameRate, &kbps
		if received, lost, ok := videoPackets(s.pc); ok {
			if got, missed := received-s.previousReceived, lost-s.previousLost; got+missed > 0 && s.previousReceived > 0 {
				loss := float64(max(0, missed)) * 100 / float64(got+max(0, missed))
				sample.Loss = &loss
			}
			s.previousReceived, s.previousLost = received, lost
		}
		s.out.event(sample)
		if s.observeStartup && s.accepted.Mode == sigproto.ModeControl {
			s.out.event(Event{Kind: "viewer-input-diagnostics", ViewerInput: &s.inputDiagnostics})
		}
		s.measured, s.previousFrames, s.previousBytes = now, frames, bytes
	}
}

// Only an already approved account viewer can request a fresh join. A
// normal end, revoked permission, or a pairing code never grants a retry.
func (s *viewerSession) rejoinError() error {
	if s.canRejoin && s.startupConnected {
		return &signalingError{code: "session_rejoin", message: "网络连接中断，正在重新连接"}
	}
	return rtc.ErrSignaling
}

func (s *viewerSession) stage(name string) {
	if s.startupStage != nil {
		s.startupStage(name)
	}
}

// Legacy peers without socket replacement need a new authenticated join
// when the default route changes. Resume and desktop hints keep ICE restart.
func (s *viewerSession) defaultPathChanged() error {
	s.stage("network_callback")
	if s.canRejoin && s.startupConnected {
		s.stage("rebuild")
		return s.rejoinError()
	}
	return s.networkChanged()
}

func (s *viewerSession) networkChanged() error {
	if s.canRejoin && s.startupConnected && !s.recovery.Enabled {
		return s.rejoinError()
	}
	// A default-route change can leave TCP half-open even when the first
	// restart write succeeds. Do not wait a whole ICE grace period for it.
	if s.mobile == nil && s.canRejoin && s.startupConnected && s.legacyRejoin == nil {
		s.legacyRejoin = time.After(1500 * time.Millisecond)
	}
	return s.recoverPath()
}

// awaitRemoteEnd checks whether an intentional "end" arrived on signaling
// just as WebRTC teardown raced ahead of the signaling read loop (e.g. during
// session takeover or host-initiated disconnect).
func (s *viewerSession) awaitRemoteEnd(timeout time.Duration) bool {
	if s.remoteEnded.Load() {
		return true
	}
	if s.signals == nil || timeout <= 0 {
		return false
	}
	timer := time.NewTimer(timeout)
	defer timer.Stop()
	for {
		select {
		case msg, ok := <-s.signals:
			if !ok {
				return s.remoteEnded.Load()
			}
			if msg.Kind == "end" {
				if lostPath(msg) {
					return false
				}
				s.endReason.Store(endError(msg))
				s.remoteEnded.Store(true)
				return true
			}
		case <-timer.C:
			return s.remoteEnded.Load()
		case <-s.ctx.Done():
			return true
		}
	}
}

func (s *viewerSession) recoverPath() error {
	if !s.isConnected {
		return nil
	}
	if s.remoteEnded.Load() {
		return nil
	}
	s.isConnected = false
	s.setGamepadOnline(false)
	s.out.event(Event{Kind: "state", State: "recovering"})
	if !s.recovery.Enabled {
		if s.recovery.Begin() && s.canRejoin {
			// Allow transient loss to heal. After 3s ICE disconnection plus
			// 5s without a usable pair, leave time for normal host registration.
			s.legacyRejoin = time.After(5 * time.Second)
		}
		return nil
	}
	s.initial = initialCandidates{}
	s.stage("ice_restart")
	if s.mobile != nil {
		s.recovery.Begin()
		if err := s.recovery.Offer(s.ctx, s.pc); err != nil {
			if s.awaitRemoteEnd(120 * time.Millisecond) {
				return nil
			}
			return s.rejoinError()
		}
		return nil
	}
	if err := s.recovery.Request(); err != nil {
		if s.awaitRemoteEnd(120 * time.Millisecond) {
			return nil
		}
		return s.rejoinError()
	}
	return nil
}

func (s *viewerSession) loop() error {
	for {
		select {
		case now := <-s.watchPath:
			s.checkPath(now)
		case <-s.recovery.Retry:
			if err := s.recovery.Offer(s.ctx, s.pc); err != nil {
				return s.rejoinError()
			}
		case <-s.legacyRejoin:
			s.stage("legacy_rejoin_timeout")
			return s.rejoinError()
		case <-s.recovery.Timeout:
			s.stage("ice_recovery_timeout")
			return rtc.ErrRecovery
		case <-s.recovery.Network:
			s.stage("network_callback")
			if err := s.networkChanged(); err != nil {
				return err
			}
			if s.remoteEnded.Load() {
				return nil
			}
		case st := <-s.states:
			if done, err := s.handlePeerState(st); done {
				return err
			}
		case opened := <-s.opens:
			s.handleChannelOpen(opened)
		case cmd, ok := <-s.commands:
			if cmd.Kind == "alternate-network" && s.mobile != nil {
				s.watchAlternate(cmd.NetworkHandle)
				continue
			}
			if cmd.Kind == "network-changed" && s.mobile != nil && s.startupConnected {
				if err := s.migrate(cmd.NetworkHandle); err != nil {
					return err
				}
				continue
			}
			if cmd.Kind == "wifi-link" && s.canRejoin && s.startupConnected && cmd.NetworkHandle != 0 {
				s.stage("wifi_preconnect")
				sigclient.PreconnectWiFi(s.ctx, s.origin, cmd.NetworkHandle)
				continue
			}
			if cmd.Kind == "network-resumed" && s.recovery.Enabled {
				if err := s.recoverPath(); err != nil {
					return err
				}
				if s.remoteEnded.Load() {
					return nil
				}
				continue
			}
			if cmd.Kind == "network-changed" && (s.recovery.Enabled || s.canRejoin) {
				if err := s.defaultPathChanged(); err != nil {
					return err
				}
				continue
			}
			if s.handleCommand(cmd, ok) {
				return nil
			}
		case err := <-s.uploadDone:
			s.uploading = false
			if err != nil {
				s.out.event(Event{Kind: "file-error", Error: err.Error()})
			}
		case <-s.stats.C:
			s.sampleStats()
		case <-s.initial.due:
			if err := s.initial.apply(s.pc, s.accepted.RelayOnly); err != nil {
				return fmt.Errorf("无法添加备用网络路径：%w", err)
			}
		case candidate := <-s.recovery.Initial.Out():
			if err := s.recovery.SendCandidate(candidate); err != nil {
				return err
			}
		case msg, ok := <-s.signals:
			if ok && lostPath(msg) {
				return s.rejoinError()
			}
			if ok && msg.Kind == "candidate" && s.accepted.Trickle {
				if err := s.recovery.AddCandidate(s.pc, msg); err != nil {
					return err
				}
				continue
			}
			if s.mobile != nil && s.startupConnected {
				if !ok && s.remoteEnded.Load() {
					return nil
				}
				if !ok && s.ctx.Err() == nil && s.isConnected {
					// The OS can tear down the old TCP path just before its callback.
					s.signals = nil
					s.legacyRejoin = time.After(1500 * time.Millisecond)
					continue
				}
				if ok && msg.Kind == "restart-request" {
					if err := s.recoverPath(); err != nil {
						return err
					}
					continue
				}
				if ok && msg.Kind == "restart-answer" {
					if err := s.recovery.ApplyAnswer(s.pc, msg); err != nil {
						s.stage("handoff_invalid_answer")
						return s.rejoinError()
					}
					s.stage("handoff_answer")
					continue
				}
			}
			if ok && msg.Kind == "restart-offer" && s.recovery.Enabled {
				if s.isConnected {
					s.isConnected = false
					s.setGamepadOnline(false)
					s.out.event(Event{Kind: "state", State: "recovering"})
				}
				s.initial = initialCandidates{}
				s.stage("restart_offer")
				if err := s.recovery.Answer(s.ctx, s.pc, msg); err != nil {
					return err
				}
				continue
			}
			if !ok {
				if s.ctx.Err() != nil || s.remoteEnded.Load() {
					return nil
				}
				return s.rejoinError()
			}
			if s.recovery.Timeout != nil {
				if msg.Kind == "end" {
					return fmt.Errorf("对方已结束会话或网络恢复超时")
				}
				return rtc.ErrSignaling
			}
			return nil
		case <-s.deadline.C:
			if sigproto.DirectOnly(s.accepted) {
				return errDirectOnly
			}
			return &signalingError{code: sigproto.ErrNoICEPath, message: "没有找到可用的直连或中继路径"}
		case <-s.ctx.Done():
			return nil
		}
	}
}
