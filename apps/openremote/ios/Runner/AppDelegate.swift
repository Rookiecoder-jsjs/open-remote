// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

import AVFoundation
import AVKit
import Flutter
import GameController
import Photos
import PhotosUI
import QuickLook
import UIKit
import UniformTypeIdentifiers

@main
@objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate, UIDocumentPickerDelegate,
  PHPickerViewControllerDelegate, QLPreviewControllerDataSource, UIDocumentInteractionControllerDelegate {
  private var fileImport: FlutterResult?
  private var previewItem: URL?
  private var documentInteraction: UIDocumentInteractionController?
  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }

  private var awakeReasons = Set<String>()
  private var idleTimerBeforeAwake: Bool?

  private func setAwakeReason(_ reason: String, keep: Bool) {
    if keep {
      if awakeReasons.isEmpty {
        idleTimerBeforeAwake = UIApplication.shared.isIdleTimerDisabled
        UIApplication.shared.isIdleTimerDisabled = true
      }
      awakeReasons.insert(reason)
    } else {
      awakeReasons.remove(reason)
      if awakeReasons.isEmpty, let previous = idleTimerBeforeAwake {
        UIApplication.shared.isIdleTimerDisabled = previous
        idleTimerBeforeAwake = nil
      }
    }
  }
  private var sessionChannel: FlutterMethodChannel?
  private var gamepads: Gamepads?
  private var pointerCaptureDesired = false
  private var pointerCaptureActive = false
  private var appResigning = false
  private var peripheralObservers: [NSObjectProtocol] = []
  private var attachedMice: [ObjectIdentifier: AnyObject] = [:]

  func didInitializeImplicitFlutterEngine(_ engineBridge: FlutterImplicitEngineBridge) {
    GeneratedPluginRegistrant.register(with: engineBridge.pluginRegistry)
    let channel = FlutterMethodChannel(name: "openremote/session_window", binaryMessenger: engineBridge.applicationRegistrar.messenger())
    sessionChannel = channel
    gamepads = Gamepads(messenger: engineBridge.applicationRegistrar.messenger())
    installPeripheralObservers()
    channel.setMethodCallHandler { [weak self] call, result in
      switch call.method {
      case "keepSecondDisplayAwake":
        self?.setAwakeReason("secondDisplay", keep: call.arguments as? Bool == true)
        result(nil)
      case "keepSessionAwake":
        self?.setAwakeReason("session", keep: call.arguments as? Bool == true)
        result(nil)
      case "capabilities":
        result(self?.capabilitiesPayload() ?? ["pip": AVPictureInPictureController.isPictureInPictureSupported()])
      case "setPointerCapture":
        self?.setPointerCapture(call.arguments as? Bool == true)
        result(nil)
      case "setHardwareKeyboardCapture":
        self?.setHardwareKeyboardCapture(call.arguments as? Bool == true)
        result(nil)
      case "setNativeTouchActive":
        self?.setNativeTouchActive(call.arguments as? Bool == true)
        result(nil)
      case "importTransferFiles":
        guard let self, let host = self.activeController, self.fileImport == nil else {
          return result(FlutterError(code: "picker_unavailable", message: nil, details: nil))
        }
        self.fileImport = result
        if (call.arguments as? [String: Any])?["kind"] as? String == "photos" {
          var configuration = PHPickerConfiguration()
          configuration.selectionLimit = 0
          configuration.filter = .any(of: [.images, .videos])
          let picker = PHPickerViewController(configuration: configuration)
          picker.delegate = self
          host.present(picker, animated: true)
          return
        }
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.item], asCopy: true)
        picker.delegate = self
        picker.allowsMultipleSelection = true
        host.present(picker, animated: true)
      case "shareTransferFile":
        guard let self, let location = call.arguments as? String,
          let root = try? self.transferFolder(), let host = self.activeController else {
          return result(FlutterError(code: "file_unavailable", message: nil, details: nil))
        }
        let url = URL(fileURLWithPath: location).resolvingSymlinksInPath()
        guard url.path.hasPrefix(root.path + "/"), (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else {
          return result(FlutterError(code: "file_unavailable", message: nil, details: nil))
        }
        self.showShare(url, from: host, temporary: false)
        result(nil)
      case "requestMicrophone":
        AVAudioSession.sharedInstance().requestRecordPermission { granted in
          DispatchQueue.main.async { result(granted) }
        }
      case "shareScreenshot":
        guard let self, let png = call.arguments as? FlutterStandardTypedData else {
          return result(FlutterError(code: "no_frame", message: nil, details: nil))
        }
        self.shareScreenshot(png.data, result: result)
      default:
        result(FlutterMethodNotImplemented)
      }
    }
    let downloads = FlutterMethodChannel(name: "openremote/downloads", binaryMessenger: engineBridge.applicationRegistrar.messenger())
    downloads.setMethodCallHandler { [weak self] call, result in
      self?.handleDownloads(call, result: result)
    }
  }

  /// Downloads stay in Documents/Transfers, which the Files app shows under
  /// "On My iPhone › OpenRemote".
  private func handleDownloads(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    let args = call.arguments as? [String: Any]
    func file() -> URL? {
      guard let location = args?["location"] as? String, let root = try? transferFolder() else { return nil }
      let url = URL(fileURLWithPath: location).resolvingSymlinksInPath()
      guard url.path.hasPrefix(root.path + "/"),
        (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else { return nil }
      return url
    }
    let unavailable = FlutterError(code: "file_unavailable", message: nil, details: nil)
    switch call.method {
    case "open":
      guard let url = file(), let host = activeController else { return result(unavailable) }
      previewItem = url
      let preview = QLPreviewController()
      preview.dataSource = self
      host.present(preview, animated: true)
      result(nil)
    case "share":
      guard let url = file(), let host = activeController else { return result(unavailable) }
      showShare(url, from: host, temporary: false)
      result(nil)
    case "saveToAlbum":
      guard let url = file() else { return result(unavailable) }
      let video = UTType(filenameExtension: url.pathExtension)?.conforms(to: .movie) == true
      PHPhotoLibrary.requestAuthorization(for: .addOnly) { status in
        guard status == .authorized || status == .limited else {
          return DispatchQueue.main.async {
            result(FlutterError(code: "photos_denied", message: nil, details: nil))
          }
        }
        PHPhotoLibrary.shared().performChanges({
          if video {
            PHAssetChangeRequest.creationRequestForAssetFromVideo(atFileURL: url)
          } else {
            PHAssetChangeRequest.creationRequestForAssetFromImage(atFileURL: url)
          }
        }) { saved, error in
          DispatchQueue.main.async {
            if saved { result(nil) } else {
              result(FlutterError(code: "save_failed", message: error?.localizedDescription, details: nil))
            }
          }
        }
      }
    case "openInFileManager", "showInFiles":
      let fallback = file() ?? latestDownloadedFile()
      guard let root = try? transferFolder() else {
        if let fallback, presentDocumentPreview(fallback) {
          return result(nil)
        }
        return result(FlutterError(code: "files_unavailable", message: nil, details: nil))
      }
      var components = URLComponents(url: root, resolvingAgainstBaseURL: false)
      components?.scheme = "shareddocuments"
      guard let url = components?.url else {
        if let fallback, presentDocumentPreview(fallback) {
          return result(nil)
        }
        return result(FlutterError(code: "files_unavailable", message: nil, details: nil))
      }
      UIApplication.shared.open(url) { [weak self] opened in
        if opened {
          result(nil)
          return
        }
        if let self, let fallback, self.presentDocumentPreview(fallback) {
          result(nil)
          return
        }
        result(FlutterError(code: "files_unavailable", message: nil, details: nil))
      }
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  func numberOfPreviewItems(in controller: QLPreviewController) -> Int { previewItem == nil ? 0 : 1 }

  func previewController(_ controller: QLPreviewController, previewItemAt index: Int) -> QLPreviewItem {
    (previewItem ?? URL(fileURLWithPath: "/")) as NSURL
  }

  private func presentDocumentPreview(_ url: URL) -> Bool {
    guard let host = activeController else { return false }
    let controller = UIDocumentInteractionController(url: url)
    controller.delegate = self
    documentInteraction = controller
    if controller.presentPreview(animated: true) {
      return true
    }
    if controller.presentOpenInMenu(from: host.view.bounds, in: host.view, animated: true) {
      return true
    }
    documentInteraction = nil
    return false
  }

  func documentInteractionControllerViewControllerForPreview(
    _ controller: UIDocumentInteractionController
  ) -> UIViewController {
    activeController ?? UIViewController()
  }

  func documentInteractionControllerDidEndPreview(_ controller: UIDocumentInteractionController) {
    if documentInteraction === controller {
      documentInteraction = nil
    }
  }

  private func latestDownloadedFile() -> URL? {
    guard let root = try? transferFolder(),
          let enumerator = FileManager.default.enumerator(
            at: root,
            includingPropertiesForKeys: [.isRegularFileKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
          ) else {
      return nil
    }
    var latest: (url: URL, date: Date)?
    for case let item as URL in enumerator {
      let values = try? item.resourceValues(forKeys: [.isRegularFileKey, .contentModificationDateKey])
      guard values?.isRegularFile == true else { continue }
      let date = values?.contentModificationDate ?? .distantPast
      if latest == nil || date > latest!.date {
        latest = (item, date)
      }
    }
    return latest?.url
  }

  /// Picked files are staged inside the transfer folder (the helper may only
  /// read there), in a hidden folder that the downloads never list.
  nonisolated private func outgoingFolder() throws -> URL {
    let root = try transferFolder().appendingPathComponent(".outgoing", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let cutoff = Date().addingTimeInterval(-86_400)
    for old in (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: [.contentModificationDateKey])) ?? [] {
      if let date = try? old.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate, date < cutoff {
        try? FileManager.default.removeItem(at: old)
      }
    }
    let batch = root.appendingPathComponent(String(Int(Date().timeIntervalSince1970 * 1000)), isDirectory: true)
    try FileManager.default.createDirectory(at: batch, withIntermediateDirectories: true)
    return batch
  }

  func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
    picker.dismiss(animated: true)
    guard let result = fileImport else { return }
    fileImport = nil
    if results.isEmpty { return result(nil) }
    let batch: URL
    do { batch = try outgoingFolder() } catch {
      return result(FlutterError(code: "import_failed", message: error.localizedDescription, details: nil))
    }
    let group = DispatchGroup()
    let lock = NSLock()
    var paths: [String] = []
    for item in results {
      let provider = item.itemProvider
      guard let type = [UTType.movie, UTType.image].first(where: { provider.hasItemConformingToTypeIdentifier($0.identifier) }) else { continue }
      group.enter()
      provider.loadFileRepresentation(forTypeIdentifier: type.identifier) { url, _ in
        defer { group.leave() }
        guard let url else { return }
        var target = batch.appendingPathComponent(url.lastPathComponent)
        var suffix = 1
        lock.lock()
        defer { lock.unlock() }
        while FileManager.default.fileExists(atPath: target.path) {
          target = batch.appendingPathComponent("\(suffix)-\(url.lastPathComponent)")
          suffix += 1
        }
        if (try? FileManager.default.copyItem(at: url, to: target)) != nil { paths.append(target.path) }
      }
    }
    group.notify(queue: .main) { result(paths) }
  }

  private var activeController: UIViewController? {
    var host = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
      .flatMap(\.windows).first(where: \.isKeyWindow)?.rootViewController
    while let presented = host?.presentedViewController { host = presented }
    return host
  }

  nonisolated private func transferFolder() throws -> URL {
    let folder = try FileManager.default.url(for: .documentDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
      .appendingPathComponent("Transfers", isDirectory: true)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    return folder.resolvingSymlinksInPath()
  }

  func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
    fileImport?(nil)
    fileImport = nil
  }


  func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
    guard let result = fileImport else { return }
    fileImport = nil
    DispatchQueue.global(qos: .userInitiated).async {
      do {
        let root = try self.outgoingFolder()
        var paths: [String] = []
        for source in urls {
          let accessing = source.startAccessingSecurityScopedResource()
          defer { if accessing { source.stopAccessingSecurityScopedResource() } }
          guard try source.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else { continue }
          var target = root.appendingPathComponent(source.lastPathComponent)
          var suffix = 1
          while FileManager.default.fileExists(atPath: target.path) {
            target = root.appendingPathComponent("\(suffix)-\(source.lastPathComponent)")
            suffix += 1
          }
          try FileManager.default.copyItem(at: source, to: target)
          paths.append(target.path)
        }
        DispatchQueue.main.async { result(paths) }
      } catch {
        DispatchQueue.main.async { result(FlutterError(code: "import_failed", message: error.localizedDescription, details: nil)) }
      }
    }
  }

  private func shareScreenshot(_ contents: Data, result: @escaping FlutterResult) {
    guard let host = activeController else {
      return result(FlutterError(code: "share_failed", message: nil, details: nil))
    }
    let path = FileManager.default.temporaryDirectory.appendingPathComponent("OpenRemote-\(UUID().uuidString).png")
    do {
      try contents.write(to: path, options: .atomic)
    } catch {
      return result(FlutterError(code: "share_failed", message: error.localizedDescription, details: nil))
    }
    showShare(path, from: host, temporary: true)
    result(nil)
  }

  private var rootFlutterController: OpenRemoteViewController? {
    UIApplication.shared.connectedScenes
      .compactMap { $0 as? UIWindowScene }
      .flatMap(\.windows)
      .compactMap { $0.rootViewController as? OpenRemoteViewController }
      .first
  }

  private var rootWindowScene: UIWindowScene? {
    if let scene = rootFlutterController?.view.window?.windowScene {
      return scene
    }
    return UIApplication.shared.connectedScenes
      .compactMap { $0 as? UIWindowScene }
      .first { scene in
        scene.windows.contains { $0.rootViewController is OpenRemoteViewController }
      }
  }

  @available(iOS 14.0, *)
  private var isSystemPointerLocked: Bool {
    guard let scene = rootWindowScene,
          scene.activationState == .foregroundActive,
          let lockState = scene.pointerLockState else {
      return false
    }
    return lockState.isLocked
  }

  private var isPointerCaptureActive: Bool {
    guard pointerCaptureDesired && !appResigning else { return false }
    if #available(iOS 14.0, *) {
      let hasMouse = GCMouse.current != nil || !GCMouse.mice().isEmpty
      return hasMouse && isSystemPointerLocked
    }
    return false
  }

  private func detectKeyboardLayout(_ name: String?) -> String? {
    guard let lower = name?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !lower.isEmpty else {
      return nil
    }
    let macHints = ["magic keyboard", "smart keyboard", "apple", "ipad", "macbook", "mac ", "hhkb"]
    if macHints.contains(where: { lower.contains($0) }) { return "macos" }
    return nil
  }

  private func capabilitiesPayload() -> [String: Any] {
    var info: [String: Any] = ["pip": AVPictureInPictureController.isPictureInPictureSupported()]
    var keyboards: [[String: Any]] = []
    var mice: [[String: Any]] = []
    if #available(iOS 14.0, *) {
      if let kb = GCKeyboard.coalesced {
        let name = kb.vendorName?.trimmingCharacters(in: .whitespacesAndNewlines)
        let displayName = (name?.isEmpty == false) ? name! : "External Keyboard"
        var entry: [String: Any] = ["id": "gckeyboard-0", "name": displayName]
        if let layout = detectKeyboardLayout(displayName) {
          entry["layout"] = layout
        }
        keyboards.append(entry)
        info["keyboard"] = displayName
      }
      for (index, mouse) in GCMouse.mice().enumerated() {
        let name = mouse.vendorName?.trimmingCharacters(in: .whitespacesAndNewlines)
        let displayName = (name?.isEmpty == false) ? name! : "External Mouse"
        mice.append(["id": "gcmouse-\(index)", "name": displayName])
      }
      if let firstMouse = mice.first?["name"] as? String {
        info["mouse"] = firstMouse
      }
    }
    info["keyboards"] = keyboards
    info["mice"] = mice
    info["pointerCaptured"] = isPointerCaptureActive
    return info
  }

  private func emitPeripheralsChanged() {
    DispatchQueue.main.async { [weak self] in
      guard let self else { return }
      self.sessionChannel?.invokeMethod("peripheralsChanged", arguments: self.capabilitiesPayload())
    }
  }

  private func installPeripheralObservers() {
    guard peripheralObservers.isEmpty else { return }
    let center = NotificationCenter.default
    if #available(iOS 14.0, *) {
      for name in [
        Notification.Name.GCMouseDidConnect,
        Notification.Name.GCMouseDidDisconnect,
        Notification.Name.GCMouseDidBecomeCurrent,
        Notification.Name.GCKeyboardDidConnect,
        Notification.Name.GCKeyboardDidDisconnect,
      ] {
        let token = center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
          guard let self else { return }
          self.syncPointerCaptureState()
          self.emitPeripheralsChanged()
        }
        peripheralObservers.append(token)
      }
      let lockToken = center.addObserver(
        forName: UIPointerLockState.didChangeNotification,
        object: nil,
        queue: .main
      ) { [weak self] notification in
        guard let self else { return }
        if let notifiedScene = notification.userInfo?[UIPointerLockState.sceneUserInfoKey] as? UIWindowScene,
           let rootScene = self.rootWindowScene,
           notifiedScene !== rootScene {
          return
        }
        self.syncPointerCaptureState()
      }
      peripheralObservers.append(lockToken)
    }
    for name in [
      UIApplication.didBecomeActiveNotification,
      UIScene.didActivateNotification,
    ] {
      let activeToken = center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
        guard let self else { return }
        self.appResigning = false
        if self.pointerCaptureDesired {
          self.rootFlutterController?.setPointerLock(true)
        }
        self.syncPointerCaptureState()
      }
      peripheralObservers.append(activeToken)
    }
    for name in [
      UIApplication.willResignActiveNotification,
      UIApplication.didEnterBackgroundNotification,
      UIScene.willDeactivateNotification,
    ] {
      let token = center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
        guard let self else { return }
        self.appResigning = true
        self.rootFlutterController?.setPointerLock(false)
        self.syncPointerCaptureState()
      }
      peripheralObservers.append(token)
    }
  }

  private func setHardwareKeyboardCapture(_ enabled: Bool) {
    DispatchQueue.main.async { [weak self] in
      guard let self, let vc = self.rootFlutterController else { return }
      vc.onFallbackKeyTap = { [weak self] code in
        self?.sessionChannel?.invokeMethod("accessibilityKey", arguments: ["code": code, "down": true, "repeat": false])
        self?.sessionChannel?.invokeMethod("accessibilityKey", arguments: ["code": code, "down": false, "repeat": false])
      }
      vc.setHardwareKeyboardCapture(enabled)
    }
  }

  private func setNativeTouchActive(_ enabled: Bool) {
    DispatchQueue.main.async { [weak self] in
      self?.rootFlutterController?.setNativeTouchActive(enabled)
    }
  }

  private func setPointerCapture(_ enabled: Bool) {
    pointerCaptureDesired = enabled
    DispatchQueue.main.async { [weak self] in
      guard let self else { return }
      self.rootFlutterController?.setPointerLock(enabled && !self.appResigning)
      self.syncPointerCaptureState(forceEmit: true)
    }
  }

  private func syncPointerCaptureState(forceEmit: Bool = false) {
    let active = isPointerCaptureActive
    syncGCMouseHandlers(active: active)
    if forceEmit || active != pointerCaptureActive {
      pointerCaptureActive = active
      sessionChannel?.invokeMethod("pointerCaptureChanged", arguments: active)
    }
  }

  private func syncGCMouseHandlers(active: Bool) {
    guard #available(iOS 14.0, *) else { return }
    let mice: [GCMouse]
    if active {
      var list = GCMouse.mice()
      if let current = GCMouse.current, !list.contains(where: { $0 === current }) {
        list.append(current)
      }
      mice = list
    } else {
      mice = []
    }
    let keep = Set(mice.map { ObjectIdentifier($0) })
    for (id, raw) in attachedMice where !keep.contains(id) {
      if let prev = raw as? GCMouse {
        prev.mouseInput?.mouseMovedHandler = nil
        prev.mouseInput?.scroll.valueChangedHandler = nil
        prev.mouseInput?.leftButton.pressedChangedHandler = nil
        prev.mouseInput?.rightButton?.pressedChangedHandler = nil
        prev.mouseInput?.middleButton?.pressedChangedHandler = nil
        if let aux = prev.mouseInput?.auxiliaryButtons {
          for btn in aux { btn.pressedChangedHandler = nil }
        }
      }
      attachedMice.removeValue(forKey: id)
    }
    guard active else { return }
    for mouse in mice {
      let id = ObjectIdentifier(mouse)
      if attachedMice[id] != nil { continue }
      guard let input = mouse.mouseInput else { continue }
      attachedMice[id] = mouse
      input.mouseMovedHandler = { [weak self] _, dx, dy in
        // GCMouse uses Y-up coordinates; invert dy to screen Y-down.
        let payload: [String: Any] = ["dx": Double(dx), "dy": Double(-dy)]
        DispatchQueue.main.async {
          guard let self, self.isPointerCaptureActive else { return }
          self.sessionChannel?.invokeMethod("capturedPointer", arguments: payload)
        }
      }
      input.scroll.valueChangedHandler = { [weak self] _, xValue, yValue in
        if xValue == 0 && yValue == 0 { return }
        let payload: [String: Any] = ["hscroll": Double(xValue), "vscroll": Double(yValue)]
        DispatchQueue.main.async {
          guard let self, self.isPointerCaptureActive else { return }
          self.sessionChannel?.invokeMethod("capturedPointer", arguments: payload)
        }
      }
      func bindButton(_ button: GCControllerButtonInput?, index: Int) {
        button?.pressedChangedHandler = { [weak self] _, _, pressed in
          let payload: [String: Any] = ["button": index, "down": pressed]
          DispatchQueue.main.async {
            guard let self, self.isPointerCaptureActive else { return }
            self.sessionChannel?.invokeMethod("capturedPointer", arguments: payload)
          }
        }
      }
      bindButton(input.leftButton, index: 0)
      bindButton(input.middleButton, index: 1)
      bindButton(input.rightButton, index: 2)
      if let aux = input.auxiliaryButtons {
        if aux.count > 0 { bindButton(aux[0], index: 3) }
        if aux.count > 1 { bindButton(aux[1], index: 4) }
      }
    }
  }

  private func showShare(_ path: URL, from host: UIViewController, temporary: Bool) {
    let sheet = UIActivityViewController(activityItems: [path], applicationActivities: nil)
    sheet.popoverPresentationController?.sourceView = host.view
    sheet.popoverPresentationController?.sourceRect = host.view.bounds
    if temporary { sheet.completionWithItemsHandler = { _, _, _, _ in try? FileManager.default.removeItem(at: path) } }
    host.present(sheet, animated: true)
  }
}

/// FlutterViewController subclass supporting iOS/iPadOS pointer lock
/// (`prefersPointerLocked`) and hardware keyboard priority over UIKit focus
/// navigation during active remote sessions.
@objc(OpenRemoteViewController)
final class OpenRemoteViewController: FlutterViewController {
  private var pointerLockEnabled = false
  private var hardwareKeyCapture = false
  private var nativeTouchActive = false
  private var lastPressAt: TimeInterval = 0
  var onFallbackKeyTap: ((String) -> Void)?

  override var prefersPointerLocked: Bool {
    pointerLockEnabled
  }

  override var preferredScreenEdgesDeferringSystemGestures: UIRectEdge {
    nativeTouchActive ? .all : super.preferredScreenEdgesDeferringSystemGestures
  }

  override var editingInteractionConfiguration: UIEditingInteractionConfiguration {
    nativeTouchActive ? .none : super.editingInteractionConfiguration
  }

  func setNativeTouchActive(_ enabled: Bool) {
    guard nativeTouchActive != enabled else { return }
    nativeTouchActive = enabled
    if enabled {
      view.isMultipleTouchEnabled = true
    }
    setNeedsUpdateOfScreenEdgesDeferringSystemGestures()
  }

  func setPointerLock(_ enabled: Bool) {
    let changed = pointerLockEnabled != enabled
    pointerLockEnabled = enabled
    if #available(iOS 14.0, *) {
      let locked = view.window?.windowScene?.pointerLockState?.isLocked == true
      if changed || (enabled && !locked) {
        setNeedsUpdateOfPrefersPointerLocked()
      }
    }
  }

  override func viewDidAppear(_ animated: Bool) {
    super.viewDidAppear(animated)
    if #available(iOS 14.0, *), pointerLockEnabled {
      setNeedsUpdateOfPrefersPointerLocked()
    }
  }

  func setHardwareKeyboardCapture(_ enabled: Bool) {
    hardwareKeyCapture = enabled
  }

  override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
    if hardwareKeyCapture {
      lastPressAt = ProcessInfo.processInfo.systemUptime
    }
    super.pressesBegan(presses, with: event)
  }

  override var keyCommands: [UIKeyCommand]? {
    guard hardwareKeyCapture else { return super.keyCommands }
    let inputs: [(String, String)] = [
      (UIKeyCommand.inputEscape, "Escape"),
      ("\t", "Tab"),
      (UIKeyCommand.inputUpArrow, "ArrowUp"),
      (UIKeyCommand.inputDownArrow, "ArrowDown"),
      (UIKeyCommand.inputLeftArrow, "ArrowLeft"),
      (UIKeyCommand.inputRightArrow, "ArrowRight"),
    ]
    return inputs.map { input, _ in
      let cmd = UIKeyCommand(input: input, modifierFlags: [], action: #selector(handleCapturedKeyCommand(_:)))
      if #available(iOS 15.0, *) {
        cmd.wantsPriorityOverSystemBehavior = true
      }
      return cmd
    }
  }

  @objc private func handleCapturedKeyCommand(_ command: UIKeyCommand) {
    // Only synthesize a tap if pressesBegan did not just deliver this press to Flutter.
    if ProcessInfo.processInfo.systemUptime - lastPressAt < 0.05 { return }
    let code: String?
    switch command.input {
    case UIKeyCommand.inputEscape: code = "Escape"
    case "\t": code = "Tab"
    case UIKeyCommand.inputUpArrow: code = "ArrowUp"
    case UIKeyCommand.inputDownArrow: code = "ArrowDown"
    case UIKeyCommand.inputLeftArrow: code = "ArrowLeft"
    case UIKeyCommand.inputRightArrow: code = "ArrowRight"
    default: code = nil
    }
    if let code { onFallbackKeyTap?(code) }
  }
}
