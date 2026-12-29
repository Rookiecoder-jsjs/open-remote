// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

import CoreVideo
import Flutter
import Metal
import QuartzCore
import UIKit

final class MobileVideoFactory: NSObject, FlutterPlatformViewFactory {
  #if targetEnvironment(simulator)
  static let available = false  // No physical Metal presentation receipts.
  #else
  static let available = MTLCreateSystemDefaultDevice() != nil
  #endif
  private let lookup: (String) -> RemoteVideoTexture?

  init(lookup: @escaping (String) -> RemoteVideoTexture?) { self.lookup = lookup }

  func createArgsCodec() -> FlutterMessageCodec & NSObjectProtocol {
    FlutterStandardMessageCodec.sharedInstance()
  }

  func create(withFrame frame: CGRect, viewIdentifier viewId: Int64, arguments args: Any?) -> FlutterPlatformView {
    let params = args as? [String: Any]
    return MobileVideoView(texture: lookup(params?["id"] as? String ?? ""),
                           generation: (params?["generation"] as? NSNumber)?.int64Value ?? 0)
  }
}

/// The display layer is owned by UIKit. Flutter positions it and handles input.
/// Uses a zero-copy CVMetalTextureCache + Metal fragment shader (`framebufferOnly = true`),
/// pacing at most one submission per VSync via `CADisplayLink` with up to 2 unpresented
/// drawables (1 scanning out + 1 queued for the next VSync, avoiding the 60 Hz limit
/// cycle caused by waiting on post-scanout `addPresentedHandler` at 120 Hz while preventing
/// the 3-drawable pool from filling and blocking `nextDrawable()`).
final class MobileVideoView: UIView, FlutterPlatformView {
  private final class DisplayLinkProxy: NSObject {
    weak var owner: MobileVideoView?
    init(_ owner: MobileVideoView) { self.owner = owner }
    @objc func tick(_ link: CADisplayLink) { owner?.onVsync(link) }
  }

  let generation: Int64
  private weak var texture: RemoteVideoTexture?
  private var metal = CAMetalLayer()
  private var previousMetal: CAMetalLayer?
  private var metalHDR = false
  private let renderer = MobileVideoRenderer()
  private var current: UInt64 = 0
  private var submitting = false
  private var submittedThisVsync = false
  private var unpresented = 0
  private var redraw = true
  private var ready = false
  private var failed = false
  private var drawableMisses = 0
  private var cropRect = SIMD4<Float>(0, 0, 1, 1)
  private var effectiveUvRect = SIMD4<Float>(0, 0, 1, 1)
  private var started: DispatchTime?
  private var watchdog: DispatchWorkItem?
  private var retry: DispatchWorkItem?
  private var vsyncLink: CADisplayLink?
  private var vsyncMaxHz: Float = 0
  private var vsyncRequestedHz: Float = -1
  private var lastVsyncTimestamp: CFTimeInterval = 0
  private var presentedHDRSerial: UInt32 = 0
  private var headroomCheck: DispatchWorkItem?
  private var idleVsyncTicks = 0
  private var layoutDirty = true
  private var lastBounds = CGRect.zero
  private var lastWindowBounds = CGRect.zero
  private var lastScale: CGFloat = 0

  init(texture: RemoteVideoTexture?, generation: Int64) {
    self.texture = texture
    self.generation = generation
    super.init(frame: .zero)
    isUserInteractionEnabled = false
    configure(metal, hdr: false)
    layer.addSublayer(metal)
    NotificationCenter.default.addObserver(self, selector: #selector(pause),
      name: UIApplication.willResignActiveNotification, object: nil)
    NotificationCenter.default.addObserver(self, selector: #selector(resume),
      name: UIApplication.didBecomeActiveNotification, object: nil)
    NotificationCenter.default.addObserver(self, selector: #selector(onPreferredRefreshRateChanged),
      name: OpenRemoteNativePlugin.preferredRefreshRateDidChangeNotification, object: nil)
  }

  private func configure(_ target: CAMetalLayer, hdr: Bool) {
    target.device = renderer?.device
    target.pixelFormat = hdr ? .rgba16Float : .bgra8Unorm
    target.colorspace = CGColorSpace(name: hdr ? CGColorSpace.extendedLinearSRGB : CGColorSpace.sRGB)
    if #available(iOS 16.0, *) { target.wantsExtendedDynamicRangeContent = hdr }
    // Zero-copy Metal PQ shader writes directly to rgba16Float drawables.
    target.framebufferOnly = true
    target.isOpaque = true
    target.presentsWithTransaction = false
    target.maximumDrawableCount = 3
    target.allowsNextDrawableTimeout = true
  }

  /// Swaps SDR (.bgra8Unorm/sRGB) and HDR (.rgba16Float/extendedLinearSRGB)
  /// layers seamlessly, keeping the old layer visible underneath until the new
  /// layer presents its first frame (mirrors macOS NativeVideoSurface).
  private func useLayer(hdr: Bool, in window: UIWindow) -> Bool {
    guard hdr != metalHDR else { return true }
    if hdr {
      if #available(iOS 16.0, *) {
        if (window.windowScene?.screen.potentialEDRHeadroom ?? 1) <= 1 {
          texture?.reportHDRUnavailable()
          return false
        }
      } else {
        texture?.reportHDRUnavailable()
        return false
      }
    }
    headroomCheck?.cancel()
    headroomCheck = nil
    previousMetal?.removeFromSuperlayer()
    previousMetal = metal
    metalHDR = hdr
    let next = CAMetalLayer()
    configure(next, hdr: hdr)
    next.isOpaque = false
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    next.frame = metal.frame
    next.contentsScale = metal.contentsScale
    next.drawableSize = metal.drawableSize
    layer.addSublayer(next)
    CATransaction.commit()
    metal = next
    current &+= 1
    submitting = false
    submittedThisVsync = false
    unpresented = 0
    layoutDirty = true
    redraw = true
    return true
  }

  private func confirmPresentedHDR(_ serial: UInt32) {
    guard metalHDR, let screen = window?.windowScene?.screen else { return }
    presentedHDRSerial = serial
    if #available(iOS 16.0, *) {
      if screen.currentEDRHeadroom > 1 {
        headroomCheck?.cancel()
        headroomCheck = nil
        texture?.reportHDRPresented(serial)
      } else if headroomCheck == nil {
        let check = DispatchWorkItem { [weak self] in
          guard let self else { return }
          self.headroomCheck = nil
          guard self.metalHDR, let screen = self.window?.windowScene?.screen else { return }
          if screen.currentEDRHeadroom > 1 {
            self.texture?.reportHDRPresented(self.presentedHDRSerial)
          } else {
            self.texture?.reportHDRUnavailable()
          }
        }
        headroomCheck = check
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(250), execute: check)
      }
    } else {
      texture?.reportHDRUnavailable()
    }
  }

  required init?(coder: NSCoder) { return nil }
  deinit {
    vsyncLink?.invalidate()
    NotificationCenter.default.removeObserver(self)
  }
  func view() -> UIView { self }

  override func didMoveToWindow() {
    super.didMoveToWindow()
    if window == nil {
      pause()
      texture?.detach(self)
    } else if !failed, texture?.attach(self) == true {
      if let crop = texture?.nativeCrop {
        cropRect = crop
      }
      resume()
    }
  }

  func setCrop(_ rect: SIMD4<Float>) {
    guard cropRect != rect else { return }
    cropRect = rect
    layoutDirty = true
    redraw = true
    draw()
  }

  @objc private func pause() {
    current &+= 1
    started = nil
    submitting = false
    submittedThisVsync = false
    unpresented = 0
    drawableMisses = 0
    idleVsyncTicks = 0
    layoutDirty = true
    watchdog?.cancel()
    watchdog = nil
    retry?.cancel()
    retry = nil
    headroomCheck?.cancel()
    headroomCheck = nil
    vsyncLink?.invalidate()
    vsyncLink = nil
    vsyncMaxHz = 0
    vsyncRequestedHz = -1
    lastVsyncTimestamp = 0
  }

  @objc private func onPreferredRefreshRateChanged() {
    guard let window, let link = vsyncLink else { return }
    updateVsyncFrameRate(in: window, link: link)
  }

  private func updateVsyncFrameRate(in window: UIWindow, link: CADisplayLink) {
    let maxHz = Float(window.windowScene?.screen.maximumFramesPerSecond ?? 60)
    let requested = OpenRemoteNativePlugin.preferredSessionHz
    guard vsyncMaxHz != maxHz || vsyncRequestedHz != requested else { return }
    vsyncMaxHz = maxHz
    vsyncRequestedHz = requested
    if #available(iOS 15.0, *) {
      if requested > 0 && requested <= 60 {
        // User selected <= 60 FPS: release ProMotion high-refresh lock so 60 FPS
        // video paces cleanly at 60 Hz without 80 Hz hunting or extra power draw.
        let target = min(requested, maxHz)
        link.preferredFrameRateRange = CAFrameRateRange(
          minimum: min(target, 30),
          maximum: target,
          preferred: target
        )
      } else if requested > 60 && maxHz > 60 {
        let target = min(requested, maxHz)
        let lockHz: Float = target > 80 ? maxHz : target
        link.preferredFrameRateRange = CAFrameRateRange(
          minimum: lockHz,
          maximum: maxHz,
          preferred: lockHz
        )
      } else {
        let minHz: Float = maxHz > 60 ? min(maxHz, 80) : min(maxHz, 30)
        link.preferredFrameRateRange = CAFrameRateRange(
          minimum: minHz,
          maximum: maxHz,
          preferred: maxHz
        )
      }
    } else {
      let target = requested > 0 ? min(requested, maxHz) : maxHz
      link.preferredFramesPerSecond = Int(target.rounded())
    }
  }

  private func ensureVsyncLink(in window: UIWindow) {
    let link: CADisplayLink
    if let existing = vsyncLink {
      link = existing
    } else {
      link = CADisplayLink(target: DisplayLinkProxy(self), selector: #selector(DisplayLinkProxy.tick(_:)))
      link.add(to: .main, forMode: .common)
      vsyncLink = link
    }
    updateVsyncFrameRate(in: window, link: link)
    if link.isPaused {
      lastVsyncTimestamp = 0
      link.isPaused = false
    }
  }

  private func onVsync(_ link: CADisplayLink) {
    submittedThisVsync = false
    guard !failed, window != nil, UIApplication.shared.applicationState == .active else {
      pause()
      return
    }
    let nowTs = link.timestamp
    var measuredHz = 0.0
    if lastVsyncTimestamp > 0 {
      let dt = nowTs - lastVsyncTimestamp
      if dt >= 0.002 && dt <= 0.25 { measuredHz = 1.0 / dt }
    }
    lastVsyncTimestamp = nowTs
    if measuredHz == 0 {
      let dt = link.targetTimestamp - nowTs
      if dt >= 0.002 && dt <= 0.25 { measuredHz = 1.0 / dt }
    }
    if measuredHz > 0 {
      texture?.recordLiveDisplayHz(measuredHz)
    }
    if redraw || texture?.hasPendingFrame(for: self) == true {
      idleVsyncTicks = 0
      draw()
    } else if unpresented == 0 && !submitting {
      // Keep the display link warm across brief single-VSync source gaps
      // (e.g. 90 FPS stream on a 120 Hz panel) so ProMotion never hunts down
      // and back up 25+ times per second.
      idleVsyncTicks += 1
      if idleVsyncTicks >= 15 {
        vsyncLink?.isPaused = true
        lastVsyncTimestamp = 0
      }
    }
  }

  @objc private func resume() {
    layoutDirty = true
    redraw = true
    draw()
  }

  override func layoutSubviews() {
    super.layoutSubviews()
    layoutDirty = true
    draw()
  }

  private func resize(_ window: UIWindow) -> Bool {
    guard bounds.width > 0, bounds.height > 0 else { return false }
    let scale = window.windowScene?.screen.scale ?? 1
    if !layoutDirty && bounds == lastBounds && window.bounds == lastWindowBounds && scale == lastScale {
      return !metal.drawableSize.width.isZero && !metal.drawableSize.height.isZero
    }
    layoutDirty = false
    lastBounds = bounds
    lastWindowBounds = window.bounds
    lastScale = scale
    let transform = CGAffineTransform(scaleX: scale, y: scale)
    let root = window.layer
    let viewInRoot = layer.convert(bounds, to: root)
    let visibleInRoot = viewInRoot.intersection(window.bounds)
    guard !visibleInRoot.isNull, !visibleInRoot.isEmpty else { return false }
    let pixels = VideoPixelAlignment.rect(visibleInRoot.applying(transform))
    guard !pixels.isEmpty else { return false }
    let frame = layer.convert(pixels.applying(transform.inverted()), from: root)
    let origin = layer.convert(bounds.origin, to: root)
    let edge = layer.convert(CGPoint(x: bounds.maxX, y: bounds.minY), to: root)
    let rotated = abs(edge.y - origin.y) > abs(edge.x - origin.x)
    let size = rotated ? CGSize(width: pixels.height, height: pixels.width) : pixels.size

    let tol = 1.0 / max(scale, 1)
    var locU0 = (frame.minX - bounds.minX) / bounds.width
    var locU1 = (frame.maxX - bounds.minX) / bounds.width
    var locV0 = (frame.minY - bounds.minY) / bounds.height
    var locV1 = (frame.maxY - bounds.minY) / bounds.height
    if abs(frame.minX - bounds.minX) <= tol { locU0 = 0 }
    if abs(frame.maxX - bounds.maxX) <= tol { locU1 = 1 }
    if abs(frame.minY - bounds.minY) <= tol { locV0 = 0 }
    if abs(frame.maxY - bounds.maxY) <= tol { locV1 = 1 }
    locU0 = min(max(locU0, 0), 1)
    locU1 = min(max(locU1, locU0 + 1e-6), 1)
    locV0 = min(max(locV0, 0), 1)
    locV1 = min(max(locV1, locV0 + 1e-6), 1)
    let nextUv = SIMD4<Float>(
      cropRect.x + Float(locU0) * cropRect.z,
      cropRect.y + Float(locV0) * cropRect.w,
      cropRect.z * Float(locU1 - locU0),
      cropRect.w * Float(locV1 - locV0)
    )
    if nextUv != effectiveUvRect {
      effectiveUvRect = nextUv
      redraw = true
    }

    if metal.frame != frame || metal.drawableSize != size || metal.contentsScale != scale {
      CATransaction.begin()
      CATransaction.setDisableActions(true)
      metal.frame = frame
      previousMetal?.frame = frame
      metal.contentsScale = scale
      if metal.drawableSize != size {
        metal.drawableSize = size
        redraw = true
      }
      CATransaction.commit()
    }
    return true
  }

  func draw() {
    guard !failed, let window, UIApplication.shared.applicationState == .active,
          let texture, resize(window) else { return }
    let wantRedraw = redraw
    guard wantRedraw || texture.hasPendingFrame(for: self) else { return }
    let wantHDR = texture.isNextFrameHDR(for: self)
    if wantHDR != metalHDR {
      guard useLayer(hdr: wantHDR, in: window) else { return }
    }
    // Pace at most 1 commit per VSync while allowing all 3 CAMetalLayer
    // drawables to stay in flight (at 120 Hz, addPresentedHandler fires ~16-20 ms
    // post-scanout, so capping at 2 unpresented throttles >90 FPS streams).
    if submitting || submittedThisVsync || unpresented >= 3 {
      ensureVsyncLink(in: window)
      return
    }
    guard let renderer else { fail("no_renderer"); return }
    retry?.cancel()
    retry = nil
    idleVsyncTicks = 0
    submitting = true
    submittedThisVsync = true
    unpresented += 1
    redraw = false
    ensureVsyncLink(in: window)
    let epoch = current
    let uvRect = effectiveUvRect
    if started == nil { started = .now() }
    armWatchdog()
    let activeLayer = metal
    let isHDRLayer = metalHDR
    renderer.present(
      layer: activeLayer,
      hdr: isHDRLayer,
      uvRect: uvRect,
      fetch: { [weak self, weak texture] in
        guard let self, let texture else { return nil }
        return texture.takeFrame(for: self, redraw: wantRedraw)
      },
      onSubmitted: { [weak self] outcome in
        guard let self, self.current == epoch else { return }
        self.submitting = false
        switch outcome {
        case .submitted:
          self.drawableMisses = 0
          if !self.submittedThisVsync { self.draw() }
        case .empty:
          self.submittedThisVsync = false
          self.unpresented = max(0, self.unpresented - 1)
          if self.unpresented == 0 {
            self.started = nil
          }
        case .transient:
          self.submittedThisVsync = false
          self.unpresented = max(0, self.unpresented - 1)
          if self.unpresented == 0 { self.started = nil }
          self.drawableMisses += 1
          if self.drawableMisses >= 15 {
            self.fail("drawable_miss")
            return
          }
          self.redraw = true
          if self.retry == nil {
            let next = DispatchWorkItem { [weak self] in
              guard let self else { return }
              self.retry = nil
              self.draw()
            }
            self.retry = next
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(8), execute: next)
          }
        case .failed:
          self.fail("render_error")
        }
      },
      onPresented: { [weak self] frame, presentedTime in
        guard let self, self.current == epoch else { return }
        self.unpresented = max(0, self.unpresented - 1)
        guard self.window != nil, UIApplication.shared.applicationState == .active,
              self.texture?.isAttached(self) == true else {
          self.pause()
          return
        }
        if presentedTime <= 0 {
          // iOS legitimately reports presentedTime == 0 for drawables superseded
          // during opening entrance animations, rotation, or app-switcher peeks.
          // Never permanently kill native Metal here; Dart's 4 s startup deadline
          // already falls back cleanly if no frame ever presents.
          self.started = self.unpresented > 0 ? .now() : nil
          if !self.submittedThisVsync { self.draw() }
          return
        }
        self.started = self.unpresented > 0 ? .now() : nil
        if let prev = self.previousMetal, activeLayer === self.metal {
          self.previousMetal = nil
          CATransaction.begin()
          CATransaction.setDisableActions(true)
          self.metal.isOpaque = true
          prev.removeFromSuperlayer()
          CATransaction.commit()
        }
        if !self.ready {
          self.ready = true
          self.texture?.display(self, ready: true)
        }
        self.texture?.presented(frame, by: self, presentedTime: presentedTime)
        if frame.hdrSerial != 0 {
          self.confirmPresentedHDR(frame.hdrSerial)
        }
        if !self.submittedThisVsync {
          self.draw()
        }
      },
      onCommandError: { [weak self] in
        guard let self, self.current == epoch else { return }
        self.fail("command_error")
      }
    )
  }

  // One timer for the current burst, not one retained timer per frame. An idle
  // desktop has no outstanding drawable and does not count as a lost display.
  private func armWatchdog() {
    guard watchdog == nil, let started else { return }
    let check = DispatchWorkItem { [weak self] in
      guard let self else { return }
      self.watchdog = nil
      guard let started = self.started else { return }
      if DispatchTime.now() >= started + .milliseconds(1500) { self.fail("watchdog") }
      else { self.armWatchdog() }
    }
    watchdog = check
    DispatchQueue.main.asyncAfter(deadline: started + .milliseconds(1500), execute: check)
  }

  private func fail(_ why: String) {
    pause()
    failed = true
    texture?.display(self, ready: false, why: why)
    texture?.detach(self)
  }
}

/// Zero-copy Metal renderer using CVMetalTextureCache + a lightweight fullscreen
/// triangle fragment shader (<0.3 ms at 4K on Apple Silicon). Never calls
/// `nextDrawable()` on the decode or UIKit thread.
private final class MobileVideoRenderer {
  enum SubmitOutcome { case submitted, empty, transient, failed }

  private struct VertexUniforms {
    var scale: SIMD2<Float>
    var pad: SIMD2<Float> = .zero
    var uvRect: SIMD4<Float>
  }

  private struct YuvParams {
    var range: SIMD4<Float>
    var coeff: SIMD4<Float>
    var chromaShift: SIMD2<Float>
    var pad: SIMD2<Float> = .zero
  }

  private static let shaderSource = """
    #include <metal_stdlib>
    using namespace metal;
    struct Vertex {
      float4 position [[position]];
      float2 uv;
    };
    struct VertexUniforms {
      float2 scale;
      float2 pad;
      float4 uvRect;
    };
    struct YuvParams {
      float4 range;
      float4 coeff;
      float2 chromaShift;
      float2 pad;
    };
    vertex Vertex videoVertex(uint id [[vertex_id]], constant VertexUniforms &u [[buffer(0)]]) {
      float2 t = float2((id << 1) & 2, id & 2);
      float2 p = u.uvRect.xy + t * u.uvRect.zw;
      float2 uv = (p - 0.5) / u.scale + 0.5;
      return { float4(t * float2(2, -2) + float2(-1, 1), 0, 1), uv };
    }
    fragment half4 videoFragmentBGRA(Vertex in [[stage_in]], texture2d<half> image [[texture(0)]]) {
      if (any(in.uv < 0.0) || any(in.uv > 1.0)) return half4(0, 0, 0, 1);
      constexpr sampler linear(filter::linear, address::clamp_to_edge);
      return half4(image.sample(linear, in.uv).rgb, 1);
    }
    fragment float4 videoFragmentNV12(
      Vertex in [[stage_in]],
      texture2d<float> luma [[texture(0)]],
      texture2d<float> chroma [[texture(1)]],
      constant YuvParams &yuv [[buffer(0)]]
    ) {
      if (any(in.uv < 0.0) || any(in.uv > 1.0)) return float4(0, 0, 0, 1);
      constexpr sampler linear(filter::linear, address::clamp_to_edge);
      float y = (luma.sample(linear, in.uv).r * 255.0 - yuv.range.x) * yuv.range.y;
      float2 uv = (chroma.sample(linear, in.uv + yuv.chromaShift).rg * 255.0 - yuv.range.z) * yuv.range.w;
      float3 rgb = float3(
        y + yuv.coeff.x * uv.y,
        y + yuv.coeff.y * uv.x + yuv.coeff.z * uv.y,
        y + yuv.coeff.w * uv.x
      );
      return float4(saturate(rgb), 1.0);
    }
    // Zero-copy P010 (BT.2020 NCL limited-range ST.2084 PQ) -> extendedLinearSRGB
    // (1.0 = 203 cd/m^2 SDR diffuse white per ITU-R BT.2408).
    fragment float4 videoFragmentP010PQ(
      Vertex in [[stage_in]],
      texture2d<float> luma [[texture(0)]],
      texture2d<float> chroma [[texture(1)]],
      constant YuvParams &yuv [[buffer(0)]]
    ) {
      if (any(in.uv < 0.0) || any(in.uv > 1.0)) return float4(0, 0, 0, 1);
      constexpr sampler linear(filter::linear, address::clamp_to_edge);
      // P010 stores 10-bit code values in the upper 10 bits of each 16-bit word.
      float y10 = luma.sample(linear, in.uv).r * (65535.0 / 64.0);
      float2 uv10 = chroma.sample(linear, in.uv + yuv.chromaShift).rg * (65535.0 / 64.0);
      float y = max((y10 - 64.0) * (1.0 / 876.0), 0.0);
      float2 uv = (uv10 - 512.0) * (1.0 / 896.0);
      float3 pq = clamp(float3(
        y + 1.4746 * uv.y,
        y - 0.1645531268 * uv.x - 0.5713531268 * uv.y,
        y + 1.8814 * uv.x
      ), 0.0, 1.0);
      constexpr float m1 = 2610.0 / 16384.0;
      constexpr float m2 = (2523.0 / 4096.0) * 128.0;
      constexpr float c1 = 3424.0 / 4096.0;
      constexpr float c2 = (2413.0 / 4096.0) * 32.0;
      constexpr float c3 = (2392.0 / 4096.0) * 32.0;
      float3 np = pow(pq, float3(1.0 / m2));
      float3 num = max(np - c1, 0.0);
      float3 den = max(c2 - c3 * np, 1e-6);
      float3 bt2020 = (10000.0 / 203.0) * pow(num / den, float3(1.0 / m1));
      float3 linearSRGB = float3(
        1.6604910 * bt2020.r - 0.5876411 * bt2020.g - 0.0728499 * bt2020.b,
       -0.1245505 * bt2020.r + 1.1328999 * bt2020.g - 0.0083494 * bt2020.b,
       -0.0181508 * bt2020.r - 0.1005789 * bt2020.g + 1.1187297 * bt2020.b
      );
      return float4(linearSRGB, 1.0);
    }
    """

  private static let sharedGraphics: (MTLDevice, MTLRenderPipelineState, MTLRenderPipelineState, MTLRenderPipelineState)? = {
    guard let device = MTLCreateSystemDefaultDevice(),
          let library = try? device.makeLibrary(source: shaderSource, options: nil),
          let vertex = library.makeFunction(name: "videoVertex"),
          let bgraFrag = library.makeFunction(name: "videoFragmentBGRA"),
          let nv12Frag = library.makeFunction(name: "videoFragmentNV12"),
          let p010Frag = library.makeFunction(name: "videoFragmentP010PQ")
    else { return nil }
    let bgraDesc = MTLRenderPipelineDescriptor()
    bgraDesc.vertexFunction = vertex
    bgraDesc.fragmentFunction = bgraFrag
    bgraDesc.colorAttachments[0].pixelFormat = .bgra8Unorm
    let nv12Desc = MTLRenderPipelineDescriptor()
    nv12Desc.vertexFunction = vertex
    nv12Desc.fragmentFunction = nv12Frag
    nv12Desc.colorAttachments[0].pixelFormat = .bgra8Unorm
    let hdrDesc = MTLRenderPipelineDescriptor()
    hdrDesc.vertexFunction = vertex
    hdrDesc.fragmentFunction = p010Frag
    hdrDesc.colorAttachments[0].pixelFormat = .rgba16Float
    guard let bgra = try? device.makeRenderPipelineState(descriptor: bgraDesc),
          let nv12 = try? device.makeRenderPipelineState(descriptor: nv12Desc),
          let hdr = try? device.makeRenderPipelineState(descriptor: hdrDesc)
    else { return nil }
    return (device, bgra, nv12, hdr)
  }()

  let device: MTLDevice
  private let commands: MTLCommandQueue
  private let bgraPipeline: MTLRenderPipelineState
  private let nv12Pipeline: MTLRenderPipelineState
  private let hdrPipeline: MTLRenderPipelineState
  private let cache: CVMetalTextureCache
  private let work = DispatchQueue(label: "org.openremote.mobile-video", qos: .userInteractive, autoreleaseFrequency: .workItem)

  init?() {
    guard let (device, bgra, nv12, hdr) = Self.sharedGraphics,
          let commands = device.makeCommandQueue() else { return nil }
    var cache: CVMetalTextureCache?
    guard CVMetalTextureCacheCreate(nil, nil, device, nil, &cache) == kCVReturnSuccess, let cache else { return nil }
    self.device = device
    self.commands = commands
    self.bgraPipeline = bgra
    self.nv12Pipeline = nv12
    self.hdrPipeline = hdr
    self.cache = cache
  }

  private static func yuvParams(for buffer: CVPixelBuffer, width: Int, height: Int) -> YuvParams {
    let fullRange = CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
    let range: SIMD4<Float> = fullRange
      ? SIMD4(0, 1.0 / 255.0, 128, 1.0 / 255.0)
      : SIMD4(16, 1.0 / 219.0, 128, 1.0 / 224.0)
    let matrix = CVBufferCopyAttachment(buffer, kCVImageBufferYCbCrMatrixKey, nil) as? String
    let is601 = matrix == (kCVImageBufferYCbCrMatrix_ITU_R_601_4 as String)
    let coeff: SIMD4<Float> = is601
      ? SIMD4(1.402, -0.34413629, -0.71413629, 1.772)
      : SIMD4(1.5748, -0.18732427, -0.46812427, 1.8556)
    let chromaLoc = CVBufferCopyAttachment(buffer, kCVImageBufferChromaLocationTopFieldKey, nil) as? String
    let shift: SIMD2<Float>
    if chromaLoc == (kCVImageBufferChromaLocation_Center as String) {
      shift = .zero
    } else if chromaLoc == (kCVImageBufferChromaLocation_TopLeft as String) {
      shift = SIMD2(0.5 / Float(max(width, 1)), 0.5 / Float(max(height, 1)))
    } else {
      shift = SIMD2(0.5 / Float(max(width, 1)), 0)
    }
    return YuvParams(range: range, coeff: coeff, chromaShift: shift)
  }

  private static func pictureScale(
    width: Int,
    height: Int,
    target: MTLTexture,
    uvRect: SIMD4<Float>
  ) -> SIMD2<Float> {
    let sourceAspect = CGFloat(width) / CGFloat(height)
    let targetW = CGFloat(target.width) / CGFloat(max(uvRect.z, 1e-4))
    let targetH = CGFloat(target.height) / CGFloat(max(uvRect.w, 1e-4))
    let diff = targetW - targetH * sourceAspect
    if abs(diff) <= max(1, sourceAspect) * 0.5 { return SIMD2(repeating: 1) }
    let aspect = Float(sourceAspect * targetH / targetW)
    return SIMD2(min(1, aspect), min(1, 1 / aspect))
  }

  func present(
    layer: CAMetalLayer,
    hdr: Bool,
    uvRect: SIMD4<Float>,
    fetch: @escaping () -> RemoteVideoTexture.Frame?,
    onSubmitted: @escaping @MainActor (SubmitOutcome) -> Void,
    onPresented: @escaping @MainActor (RemoteVideoTexture.Frame, CFTimeInterval) -> Void,
    onCommandError: @escaping @MainActor () -> Void
  ) {
    work.async { [self] in
      guard let target = layer.nextDrawable() else {
        DispatchQueue.main.async { onSubmitted(.transient) }
        return
      }
      guard let frame = fetch() else {
        DispatchQueue.main.async { onSubmitted(.empty) }
        return
      }
      let buffer = frame.image
      let fmt = CVPixelBufferGetPixelFormatType(buffer)
      let isP010 = fmt == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
      if hdr != isP010 {
        DispatchQueue.main.async { onSubmitted(.empty) }
        return
      }
      guard let command = commands.makeCommandBuffer() else {
        DispatchQueue.main.async { onSubmitted(.failed) }
        return
      }
      let pass = MTLRenderPassDescriptor()
      pass.colorAttachments[0].texture = target.texture
      pass.colorAttachments[0].loadAction = .dontCare
      pass.colorAttachments[0].storeAction = .store

      let isNV12 = fmt == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange ||
                   fmt == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
      var held: [CVMetalTexture] = []
      defer { CVMetalTextureCacheFlush(cache, 0) }

      if isP010 {
        let w = CVPixelBufferGetWidthOfPlane(buffer, 0)
        let h = CVPixelBufferGetHeightOfPlane(buffer, 0)
        let cw = CVPixelBufferGetWidthOfPlane(buffer, 1)
        let ch = CVPixelBufferGetHeightOfPlane(buffer, 1)
        var yRef: CVMetalTexture?, uvRef: CVMetalTexture?
        guard w > 0, h > 0, cw > 0, ch > 0,
              CVMetalTextureCacheCreateTextureFromImage(nil, cache, buffer, nil, .r16Unorm, w, h, 0, &yRef) == kCVReturnSuccess,
              CVMetalTextureCacheCreateTextureFromImage(nil, cache, buffer, nil, .rg16Unorm, cw, ch, 1, &uvRef) == kCVReturnSuccess,
              let yRef, let uvRef,
              let yTex = CVMetalTextureGetTexture(yRef),
              let uvTex = CVMetalTextureGetTexture(uvRef),
              let encoder = command.makeRenderCommandEncoder(descriptor: pass)
        else {
          DispatchQueue.main.async { onSubmitted(.failed) }
          return
        }
        held = [yRef, uvRef]
        var uniforms = VertexUniforms(
          scale: Self.pictureScale(width: w, height: h, target: target.texture, uvRect: uvRect),
          uvRect: uvRect
        )
        var params = Self.yuvParams(for: buffer, width: w, height: h)
        encoder.setRenderPipelineState(hdrPipeline)
        encoder.setVertexBytes(&uniforms, length: MemoryLayout<VertexUniforms>.size, index: 0)
        encoder.setFragmentTexture(yTex, index: 0)
        encoder.setFragmentTexture(uvTex, index: 1)
        encoder.setFragmentBytes(&params, length: MemoryLayout<YuvParams>.size, index: 0)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        encoder.endEncoding()
      } else if isNV12 {
        let w = CVPixelBufferGetWidthOfPlane(buffer, 0)
        let h = CVPixelBufferGetHeightOfPlane(buffer, 0)
        let cw = CVPixelBufferGetWidthOfPlane(buffer, 1)
        let ch = CVPixelBufferGetHeightOfPlane(buffer, 1)
        var yRef: CVMetalTexture?, uvRef: CVMetalTexture?
        let yStatus = CVMetalTextureCacheCreateTextureFromImage(nil, cache, buffer, nil, .r8Unorm, w, h, 0, &yRef)
        let uvStatus = CVMetalTextureCacheCreateTextureFromImage(nil, cache, buffer, nil, .rg8Unorm, cw, ch, 1, &uvRef)
        guard w > 0, h > 0, cw > 0, ch > 0,
              yStatus == kCVReturnSuccess, uvStatus == kCVReturnSuccess,
              let yRef, let uvRef,
              let yTex = CVMetalTextureGetTexture(yRef),
              let uvTex = CVMetalTextureGetTexture(uvRef),
              let encoder = command.makeRenderCommandEncoder(descriptor: pass)
        else {
          NSLog("OpenRemote mobile-video nv12 render failed fmt=0x%x size=%dx%d y=%d uv=%d", fmt, w, h, yStatus, uvStatus)
          DispatchQueue.main.async { onSubmitted(.failed) }
          return
        }
        held = [yRef, uvRef]
        var uniforms = VertexUniforms(
          scale: Self.pictureScale(width: w, height: h, target: target.texture, uvRect: uvRect),
          uvRect: uvRect
        )
        var params = Self.yuvParams(for: buffer, width: w, height: h)
        encoder.setRenderPipelineState(nv12Pipeline)
        encoder.setVertexBytes(&uniforms, length: MemoryLayout<VertexUniforms>.size, index: 0)
        encoder.setFragmentTexture(yTex, index: 0)
        encoder.setFragmentTexture(uvTex, index: 1)
        encoder.setFragmentBytes(&params, length: MemoryLayout<YuvParams>.size, index: 0)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        encoder.endEncoding()
      } else {
        let w = CVPixelBufferGetWidth(buffer)
        let h = CVPixelBufferGetHeight(buffer)
        var texRef: CVMetalTexture?
        let texStatus = CVMetalTextureCacheCreateTextureFromImage(nil, cache, buffer, nil, .bgra8Unorm, w, h, 0, &texRef)
        guard w > 0, h > 0,
              texStatus == kCVReturnSuccess,
              let texRef,
              let srcTex = CVMetalTextureGetTexture(texRef),
              let encoder = command.makeRenderCommandEncoder(descriptor: pass)
        else {
          NSLog("OpenRemote mobile-video bgra render failed fmt=0x%x size=%dx%d status=%d", fmt, w, h, texStatus)
          DispatchQueue.main.async { onSubmitted(.failed) }
          return
        }
        held = [texRef]
        var uniforms = VertexUniforms(
          scale: Self.pictureScale(width: w, height: h, target: target.texture, uvRect: uvRect),
          uvRect: uvRect
        )
        encoder.setRenderPipelineState(bgraPipeline)
        encoder.setVertexBytes(&uniforms, length: MemoryLayout<VertexUniforms>.size, index: 0)
        encoder.setFragmentTexture(srcTex, index: 0)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        encoder.endEncoding()
      }

      #if !targetEnvironment(simulator)
      target.addPresentedHandler { drawable in
        let ts = drawable.presentedTime
        DispatchQueue.main.async { onPresented(frame, ts) }
      }
      #endif
      command.addCompletedHandler { [buffer, held] result in
        withExtendedLifetime((buffer, held)) {}
        if result.status == .error { DispatchQueue.main.async { onCommandError() } }
      }
      command.present(target)
      command.commit()
      DispatchQueue.main.async { onSubmitted(.submitted) }
    }
  }
}
