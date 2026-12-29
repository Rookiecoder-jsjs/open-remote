// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

import Flutter
import Foundation

/// `openremote_native/remote` on iOS: outgoing remote viewer sessions backed by
/// the in-process `OpenRemoteViewerCore` Go library and VideoToolbox decoding.
final class RemoteChannel {
  private let channel: FlutterMethodChannel
  private let filesChannel: FlutterMethodChannel
  private let textures: FlutterTextureRegistry
  private var viewers: [String: RemoteViewerSession] = [:]
  private var files: [String: RemoteFiles] = [:]

  init(registrar: FlutterPluginRegistrar) {
    channel = FlutterMethodChannel(name: "openremote_native/remote", binaryMessenger: registrar.messenger())
    filesChannel = FlutterMethodChannel(name: "openremote_native/files", binaryMessenger: registrar.messenger())
    textures = registrar.textures()
    registrar.register(HDRViewFactory { [weak self] id in self?.viewers[id]?.hdrVideo }, withId: "openremote_native/hdr")
    registrar.register(MobileVideoFactory { [weak self] id in self?.viewers[id]?.texture }, withId: "openremote_native/mobile-video")
    channel.setMethodCallHandler { [weak self] call, result in
      guard let self else {
        result(FlutterMethodNotImplemented)
        return
      }
      self.handle(call, result: result)
    }
    filesChannel.setMethodCallHandler { [weak self] call, result in
      guard let self else { return result(FlutterMethodNotImplemented) }
      self.handle(call, result: result)
    }
  }

  private func error(_ code: String, _ message: String? = nil) -> FlutterError {
    FlutterError(code: code, message: message, details: nil)
  }

  private func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    let args = call.arguments as? [String: Any] ?? [:]
    let id = args["id"] as? String ?? ""
    switch call.method {
    case "unlockVaultBiometrics", "unlockVaultWrite", "unlockVaultRead", "unlockVaultDelete":
      UnlockVault.handle(call.method, args) { result($0) }
    case "available":
      result(["helper": true, "host": false])

    case "filesStart":
      guard !id.isEmpty, files[id] == nil, let server = args["server"] as? String else { return result(error("invalid_request")) }
      do {
        files[id] = try RemoteFiles(server: server, terminal: args["terminal"] as? Bool == true) { [weak self] body in
          guard let self else { return }
          if body == nil { self.files[id] = nil }
          var event: [String: Any] = ["id": id]
          event["body"] = body
          self.filesChannel.invokeMethod("filesEvent", arguments: event)
        }
        result(nil)
      } catch {
        result(self.error("files_start_failed"))
      }
    case "filesSend":
      if let body = args["body"] as? String { files[id]?.send(body) }
      result(nil)
    case "filesStop":
      files.removeValue(forKey: id)?.stop()
      result(nil)

    case "videoCapabilities":
      result(["encoders": [String](), "decoders": RemoteCodecs.decoders])

    case "localColorDiagnostics":
      let hasEDR = RemoteHDRVideo.supported
      let edrValue: Double = {
        if #available(iOS 16.0, *) {
          return Double(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .map { $0.screen.potentialEDRHeadroom }.max() ?? 1.0)
        }
        return 1.0
      }()
      let fallbackModel = UIDevice.current.model
      DispatchQueue.global(qos: .userInitiated).async {
        let diag = RemoteViewerSession.localColorDiagnosticsProbe(
          hasEDR: hasEDR, edrValue: edrValue, fallbackModel: fallbackModel)
        DispatchQueue.main.async { result(["viewer": diag.payload]) }
      }

    case "viewerStart":
      let target = args["target"] as? String ?? ""
      let assistTarget = args["assistTarget"] as? String ?? ""
      guard let server = args["server"] as? String, let token = args["token"] as? String,
        let source = args["source"] as? String, (!target.isEmpty || !assistTarget.isEmpty)
      else { return result(error("invalid_request")) }
      let sessionID = UUID().uuidString
      do {
        let session = try RemoteViewerSession(
          registry: textures, server: server, token: token, source: source, target: target,
          displayID: args["displayId"] as? String ?? "",
          assistTarget: assistTarget, verifyCode: args["verifyCode"] as? String ?? "",
          useFavoriteCode: args["useFavoriteCode"] as? Bool == true,
          saveFavoriteCode: args["saveFavoriteCode"] as? Bool == true,
          mode: args["mode"] as? String ?? "control", profile: args["profile"] as? String ?? "high", relayOnly: args["relayOnly"] as? Bool == true,
          observeStartup: args["observeStartup"] as? Bool == true,
          observeStreamHealth: args["observeStreamHealth"] as? Bool == true
        ) { [weak self] event in
          guard let self else { return }
          if event["kind"] as? String == "ended" { self.viewers[sessionID] = nil }
          self.channel.invokeMethod("viewerEvent", arguments: ["id": sessionID, "event": event])
        }
        viewers[sessionID] = session
        let native = args["allowNativeVideo"] as? Bool == true && MobileVideoFactory.available
        if native { session.allowNativeDisplay() }
        result(["id": sessionID, "textureId": session.texture.textureId, "nativeVideo": native])
      } catch {
        result(self.error("start_failed"))
      }

    case "viewerSmooth":
      viewers[id]?.setSmooth(args["on"] as? Bool == true)
      result(nil)
    case "viewerNativeVideoCrop":
      let u0 = (args["u0"] as? NSNumber)?.floatValue ?? 0
      let v0 = (args["v0"] as? NSNumber)?.floatValue ?? 0
      let uw = (args["uw"] as? NSNumber)?.floatValue ?? 1
      let vh = (args["vh"] as? NSNumber)?.floatValue ?? 1
      DispatchQueue.main.async { [weak self] in
        self?.viewers[id]?.setNativeVideoCrop(u0: u0, v0: v0, uw: uw, vh: vh)
      }
      result(nil)
    case "viewerInput":
      if let input = args["input"] as? [String: Any] { viewers[id]?.input(input) }
      result(nil)
    case "viewerClipboard":
      if let clip = args["clip"] as? [String: Any] { viewers[id]?.clipboard(clip) }
      result(nil)
    case "localClipboardRevision":
      result(RemoteClipboard.revision)
    case "localClipboardRead":
      result(RemoteClipboard.read())
    case "localClipboardWrite":
      result(RemoteClipboard.write(args))
    case "viewerLaunch":
      if let request = args["requestId"] as? String, let appID = args["appId"] as? String {
        viewers[id]?.launchApp(request, appID)
      }
      result(nil)
    case "viewerQuality":
      if let command = args["command"] as? [String: Any] { viewers[id]?.quality(command) }
      result(nil)
    case "viewerMicrophone":
      guard let viewer = viewers[id] else { return result(error("no_session")) }
      viewer.setMicrophone(args["enabled"] as? Bool == true)
      result(nil)
    case "viewerPictureInPicture":
      guard let viewer = viewers[id] else { return result(false) }
      let rect = args["rect"] as? [String: Double]
      let position = rect.map { CGRect(x: $0["x"] ?? 0, y: $0["y"] ?? 0, width: $0["width"] ?? 0, height: $0["height"] ?? 0) }
      DispatchQueue.main.async { viewer.enterPictureInPicture(position: position) { result($0) } }
    case "viewerRegionLuma":
      ViewerRegionLuma.read(viewers[id]?.hdrVideo.frame?.decodedHDR, hdr: true,
                            crop: args["crop"], result: result)
    case "viewerScreenshot":
      guard let viewer = viewers[id] else { return result(error("no_session")) }
      let slot = (args["slot"] as? NSNumber)?.intValue ?? 0
      if slot > 0 {
        viewer.windowScreenshot(slot: slot) { frame in
          guard let frame else { return result(self.error("no_frame")) }
          result(["png": FlutterStandardTypedData(bytes: frame.0), "width": frame.1, "height": frame.2])
        }
      } else {
        viewer.screenshot { frame in
          guard let frame else { return result(self.error("no_frame")) }
          result(["png": FlutterStandardTypedData(bytes: frame.0), "width": frame.1, "height": frame.2])
        }
      }
    case "viewerWindowFrames":
      result([])
    case "viewerMute":
      viewers[id]?.setMuted(args["muted"] as? Bool == true)
      result(nil)
    case "viewerStop":
      if args["keepPicture"] as? Bool == true { viewers[id]?.disconnect() } else { viewers[id]?.stop() }
      result(nil)

    default:
      result(FlutterMethodNotImplemented)
    }
  }
}
