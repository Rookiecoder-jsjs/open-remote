// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

package org.openremote.app

import android.Manifest
import android.app.PictureInPictureParams
import android.content.ClipData
import android.content.Intent
import android.content.pm.ActivityInfo
import android.content.pm.PackageManager
import android.content.res.Configuration
import android.hardware.display.DisplayManager
import android.hardware.input.InputManager
import android.net.ConnectivityManager
import android.net.NetworkCapabilities
import android.net.Uri
import android.provider.MediaStore
import android.provider.OpenableColumns
import android.provider.Settings
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.util.Rational
import android.view.Display
import android.view.InputDevice
import android.view.KeyEvent
import android.view.MotionEvent
import android.view.View
import android.view.ViewGroup
import android.view.WindowInsetsController
import android.view.OrientationEventListener
import androidx.core.content.FileProvider
import java.io.File
import android.view.WindowInsets
import android.view.WindowManager
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.android.FlutterView
import io.flutter.embedding.android.RenderMode
import io.flutter.embedding.android.TransparencyMode
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugins.webviewflutter.WebViewFlutterAndroidExternalApi

class MainActivity : FlutterActivity() {
    private var sessionHidesStatusBar = false
    // Landscape sessions also hide the navigation bar in sticky immersive
    // mode: the first edge swipe only reveals the bars, so a stray swipe while
    // controlling the computer does not leave the app.
    private var sessionImmersive = false
    private val awakeReasons = mutableSetOf<String>()
    private var keepScreenOnBeforeAwake: Boolean? = null

    private fun setAwakeReason(reason: String, keep: Boolean) {
        val flag = WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON
        if (keep) {
            if (awakeReasons.isEmpty()) {
                keepScreenOnBeforeAwake = window.attributes.flags and flag != 0
                window.addFlags(flag)
            }
            awakeReasons.add(reason)
        } else {
            awakeReasons.remove(reason)
            if (awakeReasons.isEmpty()) {
                if (keepScreenOnBeforeAwake == false) window.clearFlags(flag)
                keepScreenOnBeforeAwake = null
            }
        }
    }
    private lateinit var sessionChannel: MethodChannel
    private lateinit var downloads: Downloads
    private var importResult: MethodChannel.Result? = null
    private var micPermission: MethodChannel.Result? = null
    private var orientationBeforeSession: Int? = null
    private var sessionLandscape: Boolean? = null
    private var sessionResumed = false
    private lateinit var gamepads: Gamepads
    private var watchesNaturalAxis = false
    private var rotationListener: OrientationEventListener? = null
    private var lastDisplayRotation: Int = -1
    private var displayListenerRegistered = false
    private var inputListenerRegistered = false
    private var wantPointerCapture = false
    private var capturedPointerView: View? = null
    private var lastCapturedButtons = 0
    private var fullKeyboardRequested = false
    private val inputDeviceListener = object : InputManager.InputDeviceListener {
        override fun onInputDeviceAdded(deviceId: Int) = emitPeripheralsChanged()
        override fun onInputDeviceRemoved(deviceId: Int) = emitPeripheralsChanged()
        override fun onInputDeviceChanged(deviceId: Int) = emitPeripheralsChanged()
    }
    private val displayListener = object : DisplayManager.DisplayListener {
        override fun onDisplayAdded(displayId: Int) {}
        override fun onDisplayRemoved(displayId: Int) {}
        override fun onDisplayChanged(displayId: Int) {
            val activeId = currentDisplay()?.displayId ?: Display.DEFAULT_DISPLAY
            if (displayId != activeId) return
            val rotation = currentDisplayRotation()
            if (rotation != lastDisplayRotation) {
                lastDisplayRotation = rotation
                // 180° landscape-left <-> landscape-right flips keep width/height
                // unchanged so some OEM ROMs delay WindowInsets re-dispatch unless
                // requested explicitly.
                window.decorView.post { window.decorView.requestApplyInsets() }
            }
        }
    }

    // Keep Flutter on its native SurfaceView with alpha support so the remote
    // video underlay SurfaceView composites directly underneath via
    // SurfaceFlinger without triggering Hybrid Composition (FlutterImageView).
    override fun getRenderMode(): RenderMode = RenderMode.surface
    override fun getTransparencyMode(): TransparencyMode = TransparencyMode.transparent

    override fun onCreate(savedInstanceState: Bundle?) {
        // Apply before Flutter attaches its first view, even on a sideways launch.
        restoreDefaultOrientation()
        super.onCreate(savedInstanceState)
        // Render edge-to-edge behind cutouts on all edges (both landscape sides
        // and portrait top/bottom) so Flutter receives accurate display cutout
        // insets and can honor the user's "Avoid screen cutouts" toggle.
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            window.attributes = window.attributes.apply {
                layoutInDisplayCutoutMode =
                    WindowManager.LayoutParams.LAYOUT_IN_DISPLAY_CUTOUT_MODE_ALWAYS
            }
        } else if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
            window.attributes = window.attributes.apply {
                layoutInDisplayCutoutMode =
                    WindowManager.LayoutParams.LAYOUT_IN_DISPLAY_CUTOUT_MODE_SHORT_EDGES
            }
        }
    }

    @Suppress("DEPRECATION")
    private fun currentDisplay(): Display? =
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) display else windowManager.defaultDisplay

    private fun currentDisplayRotation(): Int = currentDisplay()?.rotation ?: -1

    private fun restoreDefaultOrientation(previous: Int? = null) {
        val target = if (resources.configuration.smallestScreenWidthDp in 1..599)
            ActivityInfo.SCREEN_ORIENTATION_PORTRAIT else previous ?: return
        if (requestedOrientation != target) requestedOrientation = target
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        downloads = Downloads(this)
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "openremote/downloads").setMethodCallHandler(downloads)
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "openremote/app_update").setMethodCallHandler { call, result ->
            when (call.method) {
                "directory" -> result.success(File(cacheDir, "openremote-updates").absolutePath)
                "install" -> installUpdate(call.argument("path"), call.argument("version"), result)
                else -> result.notImplemented()
            }
        }
        gamepads = Gamepads(this, MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "openremote/gamepad"))
        sessionChannel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "openremote/session_window")
        sessionChannel.setMethodCallHandler { call, result ->
            when (call.method) {
                "focusTerminalView", "showTerminalKeyboard" -> {
                    val id = (call.arguments as Number).toLong()
                    // Target only the terminal's platform view. The Flutter text
                    // client must not steal the IME before xterm is ready.
                    @Suppress("DEPRECATION")
                    val web = WebViewFlutterAndroidExternalApi.getWebView(flutterEngine, id)
                    if (call.method == "focusTerminalView") {
                        result.success(web != null && web.isShown && web.requestFocusFromTouch())
                    } else {
                        if (web != null && web.isShown && web.hasFocus()) {
                            getSystemService(android.view.inputmethod.InputMethodManager::class.java)
                                .showSoftInput(web, 0)
                        }
                        result.success(null)
                    }
                }
                "keepSecondDisplayAwake" -> {
                    setAwakeReason("secondDisplay", call.arguments == true)
                    result.success(null)
                }
                "keepSessionAwake" -> {
                    setAwakeReason("session", call.arguments == true)
                    result.success(null)
                }
                "hideStatusBar" -> {
                    sessionHidesStatusBar = call.arguments == true
                    updateStatusBar()
                    result.success(null)
                }
                "immersive" -> {
                    sessionImmersive = call.arguments == true
                    updateStatusBar()
                    result.success(null)
                }
                "setSessionOrientation" -> {
                    setSessionOrientation(call.arguments as? Boolean)
                    result.success(null)
                }
                "capabilities" -> result.success(capabilities())
                "setPointerCapture" -> {
                    setPointerCapture(call.arguments == true)
                    result.success(null)
                }
                "setFullKeyboardControl" -> {
                    fullKeyboardRequested = call.arguments == true
                    syncAccessibilityForwarder()
                    result.success(null)
                }
                "openAccessibilitySettings" -> {
                    runCatching {
                        startActivity(Intent(Settings.ACTION_ACCESSIBILITY_SETTINGS))
                    }
                    result.success(null)
                }
                "pictureInPicture" -> {
                    val supported = Build.VERSION.SDK_INT >= 26 &&
                        packageManager.hasSystemFeature(PackageManager.FEATURE_PICTURE_IN_PICTURE)
                    val entered = if (Build.VERSION.SDK_INT >= 26 && supported) {
                        runCatching {
                            enterPictureInPictureMode(PictureInPictureParams.Builder().setAspectRatio(Rational(16, 9)).build())
                        }.getOrDefault(false)
                    } else false
                    result.success(entered)
                }
                "shareScreenshot" -> {
                    val image = call.arguments as? ByteArray
                    if (image == null || image.isEmpty()) result.error("no_frame", null, null)
                    else shareScreenshot(image, result)
                }
                "importTransferFiles" -> {
                    if (importResult != null) { result.error("import_busy", null, null); return@setMethodCallHandler }
                    importResult = result
                    val photos = call.argument<String>("kind") == "photos"
                    try {
                        startActivityForResult(if (photos && Build.VERSION.SDK_INT >= 33) {
                            Intent(MediaStore.ACTION_PICK_IMAGES).putExtra(MediaStore.EXTRA_PICK_IMAGES_MAX, MediaStore.getPickImagesMaxLimit())
                        } else Intent(Intent.ACTION_OPEN_DOCUMENT).apply {
                            type = "*/*"
                            if (photos) putExtra(Intent.EXTRA_MIME_TYPES, arrayOf("image/*", "video/*"))
                            addCategory(Intent.CATEGORY_OPENABLE)
                            putExtra(Intent.EXTRA_ALLOW_MULTIPLE, true)
                        }, 6163)
                    } catch (_: Exception) { importResult = null; result.error("import_failed", null, null) }
                }
                "shareTransferFile" -> {
                    val root = File(filesDir, "Transfers").canonicalFile
                    val file = (call.arguments as? String)?.let { File(it).canonicalFile }
                    if (file == null || !file.isFile || !file.path.startsWith(root.path + File.separator)) {
                        result.error("file_unavailable", null, null)
                    } else {
                        val shared = runCatching { share(FileProvider.getUriForFile(this, "$packageName.session-share", file), "application/octet-stream") }
                        if (shared.isSuccess) result.success(null) else result.error("share_failed", null, null)
                    }
                }
                "requestMicrophone" -> {
                    if (checkSelfPermission(Manifest.permission.RECORD_AUDIO) == PackageManager.PERMISSION_GRANTED) {
                        result.success(true)
                    } else if (micPermission == null) {
                        micPermission = result
                        requestPermissions(arrayOf(Manifest.permission.RECORD_AUDIO), 6162)
                    } else result.success(false)
                }
                else -> result.notImplemented()
            }
        }
    }

    @Suppress("DEPRECATION")
    private fun installUpdate(path: String?, version: String?, result: MethodChannel.Result) {
        try {
            val updates = File(cacheDir, "openremote-updates").canonicalFile
            val apk = path?.let { File(it).canonicalFile }
            if (apk == null || !apk.path.startsWith(updates.path + File.separator) ||
                apk.name != "open-remote-android.apk" || !apk.isFile
            ) {
                result.error("update_invalid_package", null, null)
                return
            }
            val archive = packageManager.getPackageArchiveInfo(apk.path, 0)
            val current = packageManager.getPackageInfo(packageName, 0)
            if (archive == null || archive.packageName != packageName) {
                result.error("update_package_mismatch", null, null)
                return
            }
            val archiveVersion = if (Build.VERSION.SDK_INT >= 28) archive.longVersionCode else archive.versionCode.toLong()
            val currentVersion = if (Build.VERSION.SDK_INT >= 28) current.longVersionCode else current.versionCode.toLong()
            if (version == null || archive.versionName != version || archiveVersion <= currentVersion) {
                result.error("update_version_mismatch", null, null)
                return
            }
            if (Build.VERSION.SDK_INT >= 26 && !packageManager.canRequestPackageInstalls()) {
                startActivity(Intent(Settings.ACTION_MANAGE_UNKNOWN_APP_SOURCES, Uri.parse("package:$packageName")))
                result.success("permission")
                return
            }
            val uri = FileProvider.getUriForFile(this, "$packageName.session-share", apk)
            startActivity(Intent(Intent.ACTION_VIEW).apply {
                setDataAndType(uri, "application/vnd.android.package-archive")
                addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
            })
            result.success("installer")
        } catch (error: Exception) {
            result.error("update_install_failed", error.message, null)
        }
    }

    @Suppress("DEPRECATION")
    private fun setSessionOrientation(landscape: Boolean?) {
        sessionLandscape = landscape
        if (landscape == null) {
            watchesNaturalAxis = false
            updateRotationListener()
            val previous = orientationBeforeSession
            orientationBeforeSession = null
            restoreDefaultOrientation(previous)
            return
        }
        if (orientationBeforeSession == null) orientationBeforeSession = requestedOrientation

        val mode = windowManager.defaultDisplay.mode
        watchesNaturalAxis = landscape == (mode.physicalWidth > mode.physicalHeight)
        requestedOrientation = if (landscape) ActivityInfo.SCREEN_ORIENTATION_SENSOR_LANDSCAPE
            else ActivityInfo.SCREEN_ORIENTATION_SENSOR_PORTRAIT
        updateRotationListener()
    }

    private fun updateRotationListener() {
        // Android's axis-specific sensor modes can exclude a 180° display
        // rotation. Resolve that pair ourselves when it is the selected axis.
        if (!watchesNaturalAxis || !sessionResumed || isInPictureInPictureMode) {
            rotationListener?.disable()
            return
        }
        if (rotationListener == null) {
            rotationListener = object : OrientationEventListener(this) {
                override fun onOrientationChanged(degrees: Int) {
                    val landscape = sessionLandscape ?: return
                    if (!watchesNaturalAxis || !sessionResumed || isInPictureInPictureMode) return
                    val upsideDown = when (degrees) {
                        in 0..25, in 335..359 -> false
                        in 155..205 -> true
                        else -> return
                    }
                    val orientation = when {
                        landscape && upsideDown -> ActivityInfo.SCREEN_ORIENTATION_REVERSE_LANDSCAPE
                        landscape -> ActivityInfo.SCREEN_ORIENTATION_LANDSCAPE
                        upsideDown -> ActivityInfo.SCREEN_ORIENTATION_REVERSE_PORTRAIT
                        else -> ActivityInfo.SCREEN_ORIENTATION_PORTRAIT
                    }
                    if (requestedOrientation != orientation) requestedOrientation = orientation
                }
            }
        }
        rotationListener?.enable()
    }

    // Before Flutter: a controller's B button would otherwise go back.
    override fun dispatchKeyEvent(event: KeyEvent): Boolean =
        (::gamepads.isInitialized && gamepads.onKey(event)) || super.dispatchKeyEvent(event)

    override fun dispatchGenericMotionEvent(event: MotionEvent): Boolean =
        (::gamepads.isInitialized && gamepads.onMotion(event)) || super.dispatchGenericMotionEvent(event)

    override fun onResume() {
        super.onResume()
        if (sessionLandscape == null) restoreDefaultOrientation()
        sessionResumed = true
        updateRotationListener()
        lastDisplayRotation = currentDisplayRotation()
        if (!displayListenerRegistered) {
            getSystemService(DisplayManager::class.java)
                ?.registerDisplayListener(displayListener, Handler(Looper.getMainLooper()))
            displayListenerRegistered = true
        }
        if (!inputListenerRegistered) {
            getSystemService(InputManager::class.java)
                ?.registerInputDeviceListener(inputDeviceListener, Handler(Looper.getMainLooper()))
            inputListenerRegistered = true
        }
        syncAccessibilityForwarder()
        emitPeripheralsChanged()
        if (wantPointerCapture) applyPointerCaptureToView(true)
    }

    override fun onPause() {
        sessionResumed = false
        updateRotationListener()
        if (displayListenerRegistered) {
            getSystemService(DisplayManager::class.java)?.unregisterDisplayListener(displayListener)
            displayListenerRegistered = false
        }
        if (inputListenerRegistered) {
            getSystemService(InputManager::class.java)?.unregisterInputDeviceListener(inputDeviceListener)
            inputListenerRegistered = false
        }
        OpenRemoteKeyboardAccessibilityService.activeForwarder = null
        applyPointerCaptureToView(false)
        if (::gamepads.isInitialized) gamepads.releaseAll()
        super.onPause()
    }

    override fun onDestroy() {
        OpenRemoteKeyboardAccessibilityService.activeForwarder = null
        applyPointerCaptureToView(false)
        super.onDestroy()
    }

    override fun onPointerCaptureChanged(hasCapture: Boolean) {
        super.onPointerCaptureChanged(hasCapture)
        if (!hasCapture) lastCapturedButtons = 0
        if (::sessionChannel.isInitialized) {
            sessionChannel.invokeMethod("pointerCaptureChanged", hasCapture)
        }
    }

    @Deprecated("Uses Android's system document picker result")
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        super.onActivityResult(requestCode, resultCode, data)
        if (downloads.onActivityResult(requestCode, resultCode, data)) return
        if (requestCode != 6163) return
        val result = importResult ?: return
        importResult = null
        if (resultCode != RESULT_OK || data == null) { result.success(null); return }
        val files = buildList {
            data.clipData?.let { selection -> for (index in 0 until selection.itemCount) add(selection.getItemAt(index).uri) }
            if (isEmpty()) data.data?.let { add(it) }
        }
        Thread {
            val imported = runCatching {
                // Staged inside the transfer folder (the helper may only read
                // there), hidden from the downloads.
                val root = File(File(filesDir, "Transfers"), ".outgoing").apply { mkdirs() }.canonicalFile
                val cutoff = System.currentTimeMillis() - 86_400_000L
                root.listFiles()?.filter { it.lastModified() < cutoff }?.forEach { it.deleteRecursively() }
                // One folder per pick keeps the original names for the upload.
                val batch = File(root, System.currentTimeMillis().toString()).apply { mkdirs() }
                files.map { importFile(batch, it) }
            }
            runOnUiThread { imported.onSuccess(result::success).onFailure { result.error("import_failed", null, null) } }
        }.start()
    }

    private fun importFile(root: File, uri: Uri): String {
        val name = contentResolver.query(uri, arrayOf(OpenableColumns.DISPLAY_NAME), null, null, null)?.use {
            if (it.moveToFirst()) it.getString(0) else null
        }?.substringAfterLast('/')?.substringAfterLast('\\')?.filter { !it.isISOControl() }
            ?.take(120)?.takeIf { it.isNotBlank() && it != "." && it != ".." } ?: "Imported file"
        var destination = File(root, name)
        var index = 1
        while (!destination.createNewFile()) destination = File(root, "${index++}-$name")
        try {
            val stream = checkNotNull(contentResolver.openInputStream(uri))
            stream.use { input -> destination.outputStream().use { input.copyTo(it) } }
        } catch (error: Exception) {
            destination.delete()
            throw error
        }
        return destination.path
    }

    private fun share(uri: Uri, mimeType: String) {
        val send = Intent(Intent.ACTION_SEND).apply {
            type = mimeType
            putExtra(Intent.EXTRA_STREAM, uri)
            clipData = ClipData.newRawUri("Open Remote", uri)
            addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
        }
        startActivity(Intent.createChooser(send, null))
    }

    override fun onRequestPermissionsResult(requestCode: Int, permissions: Array<String>, grantResults: IntArray) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
        if (downloads.onRequestPermissionsResult(requestCode, grantResults)) return
        if (requestCode == 6162) {
            micPermission?.success(grantResults.firstOrNull() == PackageManager.PERMISSION_GRANTED)
            micPermission = null
        }
    }

    override fun onPictureInPictureModeChanged(inPip: Boolean, configuration: Configuration) {
        super.onPictureInPictureModeChanged(inPip, configuration)
        updateRotationListener()
        if (::sessionChannel.isInitialized) sessionChannel.invokeMethod("pictureInPictureChanged", inPip)
    }

    private fun capabilities(): Map<String, Any?> {
        val devices = InputDevice.getDeviceIds().asSequence()
            .mapNotNull { InputDevice.getDevice(it) }
            .filter { !it.isVirtual }
            .toList()
        val keyboards = devices
            .filter { it.keyboardType == InputDevice.KEYBOARD_TYPE_ALPHABETIC }
            .map { dev ->
                mapOf(
                    "id" to dev.id.toString(),
                    "name" to dev.name,
                    "layout" to detectKeyboardLayout(dev.name),
                )
            }
        val mice = devices
            .filter { dev ->
                val isMouse = dev.supportsSource(InputDevice.SOURCE_MOUSE) ||
                    dev.supportsSource(InputDevice.SOURCE_MOUSE_RELATIVE)
                val isTouchOnly = dev.supportsSource(InputDevice.SOURCE_TOUCHSCREEN) && !isMouse
                isMouse && !isTouchOnly
            }
            .map { dev ->
                mapOf(
                    "id" to dev.id.toString(),
                    "name" to dev.name,
                )
            }
        val manager = getSystemService(ConnectivityManager::class.java)
        val network = manager.getNetworkCapabilities(manager.activeNetwork)
        return mapOf(
            "pip" to (Build.VERSION.SDK_INT >= 26 && packageManager.hasSystemFeature(PackageManager.FEATURE_PICTURE_IN_PICTURE)),
            "keyboard" to keyboards.firstOrNull()?.get("name"),
            "mouse" to mice.firstOrNull()?.get("name"),
            "keyboards" to keyboards,
            "mice" to mice,
            "pointerCaptured" to (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O && capturedPointerView?.hasPointerCapture() == true),
            "accessibilityEnabled" to OpenRemoteKeyboardAccessibilityService.isEnabled(this),
            "network" to when {
                network?.hasTransport(NetworkCapabilities.TRANSPORT_WIFI) == true -> "Wi-Fi"
                network?.hasTransport(NetworkCapabilities.TRANSPORT_CELLULAR) == true -> "Mobile"
                network?.hasTransport(NetworkCapabilities.TRANSPORT_ETHERNET) == true -> "Ethernet"
                else -> null
            },
        )
    }

    private fun detectKeyboardLayout(name: String?): String {
        val lower = name?.lowercase() ?: return "windows"
        val macHints = listOf("magic keyboard", "smart keyboard", "apple", "ipad", "macbook", "mac ", "hhkb")
        return if (macHints.any { lower.contains(it) }) "macos" else "windows"
    }

    private fun emitPeripheralsChanged() {
        if (!::sessionChannel.isInitialized) return
        runOnUiThread {
            if (::sessionChannel.isInitialized) {
                sessionChannel.invokeMethod("peripheralsChanged", capabilities())
            }
        }
    }

    private fun findFlutterView(view: View?): FlutterView? {
        if (view is FlutterView) return view
        if (view is ViewGroup) {
            for (i in 0 until view.childCount) {
                val found = findFlutterView(view.getChildAt(i))
                if (found != null) return found
            }
        }
        return null
    }

    private fun setPointerCapture(enabled: Boolean) {
        wantPointerCapture = enabled
        applyPointerCaptureToView(enabled)
    }

    private fun applyPointerCaptureToView(enabled: Boolean) {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) return
        runOnUiThread {
            val target = findFlutterView(window.decorView) ?: window.decorView
            if (capturedPointerView !== target) {
                capturedPointerView?.setOnCapturedPointerListener(null)
                capturedPointerView = target
                target.setOnCapturedPointerListener { _, event -> handleCapturedPointerEvent(event) }
            }
            if (enabled && sessionResumed && hasWindowFocus()) {
                target.isFocusable = true
                target.isFocusableInTouchMode = true
                target.requestFocus()
                if (target.hasPointerCapture()) {
                    if (::sessionChannel.isInitialized) {
                        sessionChannel.invokeMethod("pointerCaptureChanged", true)
                    }
                } else {
                    target.requestPointerCapture()
                }
            } else {
                if (target.hasPointerCapture()) {
                    target.releasePointerCapture()
                } else if (::sessionChannel.isInitialized) {
                    sessionChannel.invokeMethod("pointerCaptureChanged", false)
                }
                lastCapturedButtons = 0
            }
        }
    }

    private fun handleCapturedPointerEvent(event: MotionEvent): Boolean {
        if (!wantPointerCapture || !::sessionChannel.isInitialized) return false
        val payload = HashMap<String, Any>()
        var mask = androidButtonStateMask(event.buttonState)
        when (event.actionMasked) {
            MotionEvent.ACTION_MOVE, MotionEvent.ACTION_HOVER_MOVE -> {
                var dx = 0.0
                var dy = 0.0
                for (i in 0 until event.historySize) {
                    dx += event.getHistoricalX(i).toDouble()
                    dy += event.getHistoricalY(i).toDouble()
                }
                dx += event.x.toDouble()
                dy += event.y.toDouble()
                if (dx != 0.0 || dy != 0.0) {
                    payload["dx"] = dx
                    payload["dy"] = dy
                }
            }
            MotionEvent.ACTION_SCROLL -> {
                val v = event.getAxisValue(MotionEvent.AXIS_VSCROLL).toDouble()
                val h = event.getAxisValue(MotionEvent.AXIS_HSCROLL).toDouble()
                if (v != 0.0) payload["vscroll"] = v
                if (h != 0.0) payload["hscroll"] = h
            }
            MotionEvent.ACTION_BUTTON_PRESS -> {
                val btn = androidActionButtonToRemote(event.actionButton)
                if (btn != null) mask = mask or (1 shl btn)
            }
            MotionEvent.ACTION_BUTTON_RELEASE -> {
                val btn = androidActionButtonToRemote(event.actionButton)
                if (btn != null) mask = mask and (1 shl btn).inv()
            }
            MotionEvent.ACTION_DOWN, MotionEvent.ACTION_UP -> {
                // Handled uniformly via buttonState diff below so ACTION_DOWN +
                // ACTION_BUTTON_PRESS pairs never emit duplicate clicks.
            }
        }
        if (mask != lastCapturedButtons) {
            lastCapturedButtons = mask
            payload["buttons"] = mask
        }
        if (payload.isNotEmpty()) {
            sessionChannel.invokeMethod("capturedPointer", payload)
        }
        return true
    }

    private fun androidActionButtonToRemote(button: Int): Int? = when (button) {
        MotionEvent.BUTTON_PRIMARY -> 0
        MotionEvent.BUTTON_TERTIARY -> 1
        MotionEvent.BUTTON_SECONDARY -> 2
        MotionEvent.BUTTON_BACK -> 3
        MotionEvent.BUTTON_FORWARD -> 4
        else -> null
    }

    private fun androidButtonStateMask(state: Int): Int {
        var mask = 0
        if (state and MotionEvent.BUTTON_PRIMARY != 0) mask = mask or 1
        if (state and MotionEvent.BUTTON_TERTIARY != 0) mask = mask or 2
        if (state and MotionEvent.BUTTON_SECONDARY != 0) mask = mask or 4
        if (state and MotionEvent.BUTTON_BACK != 0) mask = mask or 8
        if (state and MotionEvent.BUTTON_FORWARD != 0) mask = mask or 16
        return mask
    }

    private fun syncAccessibilityForwarder() {
        val active = fullKeyboardRequested &&
            sessionResumed &&
            OpenRemoteKeyboardAccessibilityService.isEnabled(this)
        if (!active) {
            OpenRemoteKeyboardAccessibilityService.activeForwarder = null
            return
        }
        OpenRemoteKeyboardAccessibilityService.activeForwarder = { event ->
            val code = androidKeyCodeToRemoteCode(event.keyCode)
            if (code == null || !::sessionChannel.isInitialized) {
                false
            } else {
                val down = event.action != KeyEvent.ACTION_UP
                val repeat = down && event.repeatCount > 0
                runOnUiThread {
                    if (::sessionChannel.isInitialized) {
                        sessionChannel.invokeMethod(
                            "accessibilityKey",
                            mapOf("code" to code, "down" to down, "repeat" to repeat),
                        )
                    }
                }
                true
            }
        }
    }

    private fun androidKeyCodeToRemoteCode(keyCode: Int): String? {
        if (keyCode in KeyEvent.KEYCODE_A..KeyEvent.KEYCODE_Z) {
            return "Key" + ('A' + (keyCode - KeyEvent.KEYCODE_A))
        }
        if (keyCode in KeyEvent.KEYCODE_0..KeyEvent.KEYCODE_9) {
            return "Digit" + (keyCode - KeyEvent.KEYCODE_0)
        }
        if (keyCode in KeyEvent.KEYCODE_F1..KeyEvent.KEYCODE_F12) {
            return "F" + (keyCode - KeyEvent.KEYCODE_F1 + 1)
        }
        return when (keyCode) {
            KeyEvent.KEYCODE_ENTER -> "Enter"
            KeyEvent.KEYCODE_NUMPAD_ENTER -> "NumpadEnter"
            KeyEvent.KEYCODE_ESCAPE -> "Escape"
            KeyEvent.KEYCODE_DEL -> "Backspace"
            KeyEvent.KEYCODE_FORWARD_DEL -> "Delete"
            KeyEvent.KEYCODE_TAB -> "Tab"
            KeyEvent.KEYCODE_SPACE -> "Space"
            KeyEvent.KEYCODE_MINUS -> "Minus"
            KeyEvent.KEYCODE_EQUALS -> "Equal"
            KeyEvent.KEYCODE_LEFT_BRACKET -> "BracketLeft"
            KeyEvent.KEYCODE_RIGHT_BRACKET -> "BracketRight"
            KeyEvent.KEYCODE_BACKSLASH -> "Backslash"
            KeyEvent.KEYCODE_SEMICOLON -> "Semicolon"
            KeyEvent.KEYCODE_APOSTROPHE -> "Quote"
            KeyEvent.KEYCODE_GRAVE -> "Backquote"
            KeyEvent.KEYCODE_COMMA -> "Comma"
            KeyEvent.KEYCODE_PERIOD -> "Period"
            KeyEvent.KEYCODE_SLASH -> "Slash"
            KeyEvent.KEYCODE_CAPS_LOCK -> "CapsLock"
            KeyEvent.KEYCODE_MOVE_HOME -> "Home"
            KeyEvent.KEYCODE_MOVE_END -> "End"
            KeyEvent.KEYCODE_PAGE_UP -> "PageUp"
            KeyEvent.KEYCODE_PAGE_DOWN -> "PageDown"
            KeyEvent.KEYCODE_DPAD_LEFT -> "ArrowLeft"
            KeyEvent.KEYCODE_DPAD_RIGHT -> "ArrowRight"
            KeyEvent.KEYCODE_DPAD_UP -> "ArrowUp"
            KeyEvent.KEYCODE_DPAD_DOWN -> "ArrowDown"
            KeyEvent.KEYCODE_CTRL_LEFT -> "ControlLeft"
            KeyEvent.KEYCODE_CTRL_RIGHT -> "ControlRight"
            KeyEvent.KEYCODE_SHIFT_LEFT -> "ShiftLeft"
            KeyEvent.KEYCODE_SHIFT_RIGHT -> "ShiftRight"
            KeyEvent.KEYCODE_ALT_LEFT -> "AltLeft"
            KeyEvent.KEYCODE_ALT_RIGHT -> "AltRight"
            KeyEvent.KEYCODE_META_LEFT -> "MetaLeft"
            KeyEvent.KEYCODE_META_RIGHT -> "MetaRight"
            else -> null
        }
    }

    private fun shareScreenshot(png: ByteArray, result: MethodChannel.Result) {
        Thread {
            val saved = runCatching {
                val directory = File(cacheDir, "remote-frames").apply { mkdirs() }
                val cutoff = System.currentTimeMillis() - 86_400_000L
                directory.listFiles()?.filter { it.lastModified() < cutoff }?.forEach { it.delete() }
                val photo = File.createTempFile("Open Remote-", ".png", directory).apply { writeBytes(png) }
                FileProvider.getUriForFile(this, "$packageName.session-share", photo)
            }
            runOnUiThread {
                saved.onSuccess { uri ->
                    runCatching { share(uri, "image/png") }
                        .onSuccess { result.success(null) }.onFailure { result.error("share_failed", null, null) }
                }.onFailure { result.error("share_failed", null, null) }
            }
        }.start()
    }

    override fun onWindowFocusChanged(hasFocus: Boolean) {
        super.onWindowFocusChanged(hasFocus)
        if (hasFocus && (sessionHidesStatusBar || sessionImmersive)) updateStatusBar()
        if (!hasFocus) {
            lastCapturedButtons = 0
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O &&
                capturedPointerView?.hasPointerCapture() == true
            ) {
                capturedPointerView?.releasePointerCapture()
            }
        } else if (wantPointerCapture && sessionResumed) {
            applyPointerCaptureToView(true)
        }
    }

    @Suppress("DEPRECATION")
    private fun updateStatusBar() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            val controller = window.insetsController ?: return
            if (sessionImmersive) {
                controller.systemBarsBehavior =
                    WindowInsetsController.BEHAVIOR_SHOW_TRANSIENT_BARS_BY_SWIPE
                controller.hide(WindowInsets.Type.systemBars())
                return
            }
            controller.systemBarsBehavior = WindowInsetsController.BEHAVIOR_DEFAULT
            controller.show(WindowInsets.Type.navigationBars())
            if (sessionHidesStatusBar) {
                controller.hide(WindowInsets.Type.statusBars())
            } else {
                controller.show(WindowInsets.Type.statusBars())
            }
            return
        }
        window.decorView.systemUiVisibility = if (sessionImmersive) {
            View.SYSTEM_UI_FLAG_IMMERSIVE_STICKY or
                View.SYSTEM_UI_FLAG_HIDE_NAVIGATION or
                View.SYSTEM_UI_FLAG_FULLSCREEN or
                View.SYSTEM_UI_FLAG_LAYOUT_STABLE or
                View.SYSTEM_UI_FLAG_LAYOUT_HIDE_NAVIGATION or
                View.SYSTEM_UI_FLAG_LAYOUT_FULLSCREEN
        } else {
            (window.decorView.systemUiVisibility and
                (View.SYSTEM_UI_FLAG_LIGHT_STATUS_BAR or View.SYSTEM_UI_FLAG_LIGHT_NAVIGATION_BAR)) or
                View.SYSTEM_UI_FLAG_LAYOUT_STABLE or View.SYSTEM_UI_FLAG_LAYOUT_HIDE_NAVIGATION or
                View.SYSTEM_UI_FLAG_LAYOUT_FULLSCREEN
        }
        if (sessionHidesStatusBar || sessionImmersive) {
            window.addFlags(WindowManager.LayoutParams.FLAG_FULLSCREEN)
        } else {
            window.clearFlags(WindowManager.LayoutParams.FLAG_FULLSCREEN)
        }
    }
}
