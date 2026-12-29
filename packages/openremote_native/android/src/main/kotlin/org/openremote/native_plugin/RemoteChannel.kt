// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

package org.openremote.native_plugin

import android.app.Activity
import android.content.Context
import android.os.Build
import android.os.Handler
import android.os.Looper

import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import io.flutter.view.TextureRegistry
import java.io.File
import java.util.UUID

/**
 * `openremote_native/remote` on Android: outgoing remote viewer sessions backed by
 * the in-process Go `OpenRemoteViewerCore` JNI library and hardware `MediaCodec`.
 */
internal class RemoteChannel(
    messenger: BinaryMessenger,
    private val textures: TextureRegistry,
    private val filesDirectory: File,
    private val context: Context,
    private val onRefreshRateNeeded: () -> Unit = {},
    private val displayHzProvider: () -> Double = { 0.0 },
) : MethodChannel.MethodCallHandler {
    private val channel = MethodChannel(messenger, "openremote_native/remote")
    private val fileChannel = MethodChannel(messenger, "openremote_native/files")
    private val mainHandler = Handler(Looper.getMainLooper())
    private var disposed = false
    private val hostWifiLock = SessionWifiLock(context)
    private val viewers = LinkedHashMap<String, RemoteViewerSession>()
    private val unlockVault = UnlockVault(context)
    private val files = LinkedHashMap<String, RemoteFiles>()
    private val videoUnderlay = RemoteVideoUnderlay(onSurfaceReady = onRefreshRateNeeded)

    init {
        channel.setMethodCallHandler(this)
        fileChannel.setMethodCallHandler(this)
        AndroidTrueColor.prepare()
    }

    fun setActivity(activity: Activity?) {
        videoUnderlay.setActivity(activity)
    }

    fun hdrFactory() = RemoteHdrViewFactory { viewers[it] }
    fun videoFactory() = RemoteVideoViewFactory { viewers[it] }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        val args = call.arguments as? Map<*, *> ?: emptyMap<String, Any?>()
        val id = args["id"] as? String ?: ""
        when (call.method) {
            "unlockVaultBiometrics", "unlockVaultWrite", "unlockVaultRead", "unlockVaultDelete" ->
                unlockVault.handle(call.method, args, result)
            "hostSessionActive" -> {
                hostWifiLock.setActive(call.arguments == true && !disposed)
                result.success(null)
            }
            "available" -> {
                result.success(mapOf("helper" to OpenRemoteViewerCore.loaded, "host" to false))
            }
            "filesStart" -> {
                val server = args["server"] as? String
                if (id.isEmpty() || server == null || files.containsKey(id)) {
                    result.error("invalid_request", null, null)
                } else try {
                    files[id] = RemoteFiles(server, File(filesDirectory, "Transfers"), args["terminal"] == true) { body ->
                        if (body == null) files.remove(id)
                        fileChannel.invokeMethod("filesEvent", mapOf("id" to id, "body" to body))
                    }
                    result.success(null)
                } catch (e: Exception) {
                    result.error("files_start_failed", null, null)
                }
            }
            "filesSend" -> {
                (args["body"] as? String)?.let { files[id]?.send(it) }
                result.success(null)
            }
            "filesStop" -> { files.remove(id)?.stop(); result.success(null) }
            "viewerPrepareInitial" -> {
                val origin = args["server"] as? String
                if (origin != null && Build.VERSION.SDK_INT >= 24 && viewers.isEmpty()) {
                    runCatching {
                        val cm = context.getSystemService(android.net.ConnectivityManager::class.java)
                        val network = cm?.activeNetwork ?: return@runCatching
                        if (OpenRemoteViewerCore.loaded) {
                            OpenRemoteViewerCore.nativePrepareInitial(origin, network.networkHandle)
                        }
                    }
                }
                result.success(null)
            }
            "videoCapabilities" -> result.success(
                mapOf("encoders" to emptyList<String>(), "decoders" to RemoteVideoDecoder.decoders()),
            )
            "localColorDiagnostics" -> {
                val softwareDecode = args["softwareDecode"] == true
                AndroidTrueColor.whenReadyResult(mainHandler) { trueColorResult ->
                    if (disposed) {
                        result.success(null)
                        return@whenReadyResult
                    }
                    val hdrSupported =
                        Build.VERSION.SDK_INT >= 34 && RemoteVideoUnderlay.hasHdr10Display(context)
                    val diag = RemoteViewerSession.buildLocalColorDiagnostics(
                        hdrSupported = hdrSupported,
                        trueColorResult = trueColorResult,
                        nativeVideo = true,
                        softwareDecode = softwareDecode,
                    )
                    result.success(mapOf("viewer" to diag))
                }
            }
            "viewerStart" -> {
                val server = args["server"] as? String
                val token = args["token"] as? String
                val source = args["source"] as? String
                val target = args["target"] as? String ?: ""
                val assistTarget = args["assistTarget"] as? String ?: ""
                val verifyCode = args["verifyCode"] as? String ?: ""
                val useFavoriteCode = args["useFavoriteCode"] == true
                if (server == null || token == null || source == null || (target.isEmpty() && assistTarget.isEmpty())) {
                    result.error("invalid_request", null, null)
                    return
                }
                AndroidTrueColor.whenReadyResult(mainHandler) { trueColorResult ->
                    if (disposed) {
                        result.error("start_failed", null, null)
                        return@whenReadyResult
                    }
                    val sessionId = UUID.randomUUID().toString()
                    try {
                        val session = RemoteViewerSession(
                            context = context.applicationContext,
                            registry = textures,
                            trueColorResult = trueColorResult,
                            hdrSupported = Build.VERSION.SDK_INT >= 34 && RemoteVideoUnderlay.hasHdr10Display(context),
                            hdrHeadroomProvider = { videoUnderlay.displayHeadroom },
                            server = server,
                            token = token,
                            source = source,
                            target = target,
                            displayId = args["displayId"] as? String ?: "",
                            assistTarget = assistTarget,
                            verifyCode = verifyCode,
                            useFavoriteCode = useFavoriteCode,
                            saveFavoriteCode = args["saveFavoriteCode"] == true,
                            mode = args["mode"] as? String ?: "control",
                            profile = args["profile"] as? String ?: "high",
                            relayOnly = args["relayOnly"] == true,
                            nativeVideo = args["allowNativeVideo"] == true,
                            observeStartup = args["observeStartup"] == true,
                            observeStreamHealth = args["observeStreamHealth"] == true,
                            recovering = args["recovering"] == true,
                            softwareDecode = args["softwareDecode"] == true,
                        ) { event ->
                            if (event["kind"] == "ended") {
                                viewers.remove(sessionId)?.let(videoUnderlay::detach)
                            }
                            channel.invokeMethod("viewerEvent", mapOf("id" to sessionId, "event" to event))
                        }.also { it.displayHzProvider = displayHzProvider }
                        viewers[sessionId] = session
                        result.success(mapOf(
                            "id" to sessionId, "textureId" to session.textureId,
                            "nativeVideo" to session.nativeVideo,
                        ))
                    } catch (e: IllegalStateException) {
                        result.error(e.message ?: "start_failed", null, null)
                    } catch (e: Throwable) {
                        result.error("start_failed", e.message, null)
                    }
                }
            }
            "viewerInput" -> {
                @Suppress("UNCHECKED_CAST")
                val input = args["input"] as? Map<String, Any?>
                if (input != null) viewers[id]?.input(input)
                result.success(null)
            }
            "viewerClipboard" -> {
                @Suppress("UNCHECKED_CAST")
                val clip = args["clip"] as? Map<String, Any?>
                if (clip != null) viewers[id]?.clipboard(clip)
                result.success(null)
            }
            "localClipboardRevision" -> result.success(RemoteClipboard.revision(context))
            "localClipboardRead" -> result.success(RemoteClipboard.read(context))
            "localClipboardWrite" -> result.success(RemoteClipboard.write(context, args))
            "viewerLaunch" -> {
                val request = args["requestId"] as? String
                val appId = args["appId"] as? String
                if (request != null && appId != null) viewers[id]?.launchApp(request, appId)
                result.success(null)
            }
            "viewerQuality" -> {
                @Suppress("UNCHECKED_CAST")
                val command = args["command"] as? Map<String, Any?>
                if (command != null) viewers[id]?.quality(command)
                result.success(null)
            }
            "viewerMicrophone" -> {
                val session = viewers[id]
                if (session == null) result.error("no_session", null, null)
                else { session.setMicrophone(args["enabled"] == true); result.success(null) }
            }
            "viewerRegionLuma" -> {
                val session = viewers[id]
                val crop = (args["crop"] as? List<*>)?.mapNotNull { it as? Double }
                if (session == null || crop == null || crop.size != 4 || Build.VERSION.SDK_INT < 34) {
                    result.success(null)
                } else {
                    session.hdrRegionLuma(crop) { result.success(it) }
                }
            }
            "viewerScreenshot" -> {
                val session = viewers[id]
                val slot = (args["slot"] as? Number)?.toInt() ?: 0
                if (session == null) result.error("no_session", null, null)
                else if (slot > 0) session.windowScreenshot(slot) { image ->
                    if (image == null) result.error("no_frame", null, null) else result.success(image)
                }
                else session.screenshot { image ->
                    if (image == null) result.error("no_frame", null, null) else result.success(image)
                }
            }
            "viewerWindowFrames" -> result.success(emptyList<Map<String, Any?>>())
            "viewerSmooth" -> {
                viewers[id]?.setSmooth(args["on"] == true)
                result.success(null)
            }
            "viewerMute" -> {
                viewers[id]?.setMuted(args["muted"] == true)
                result.success(null)
            }
            "viewerNativeVideoAttach" -> {
                val session = viewers[id]
                val generation = (args["generation"] as? Number)?.toLong() ?: 0L
                val left = (args["left"] as? Number)?.toInt() ?: 0
                val top = (args["top"] as? Number)?.toInt() ?: 0
                val width = (args["width"] as? Number)?.toInt() ?: 0
                val height = (args["height"] as? Number)?.toInt() ?: 0
                val clipLeft = (args["clipLeft"] as? Number)?.toInt() ?: left
                val clipTop = (args["clipTop"] as? Number)?.toInt() ?: top
                val clipWidth = (args["clipWidth"] as? Number)?.toInt() ?: width
                val clipHeight = (args["clipHeight"] as? Number)?.toInt() ?: height
                if (session != null && generation > 0L) {
                    videoUnderlay.attach(session, generation, left, top, width, height, clipLeft, clipTop, clipWidth, clipHeight)
                }
                result.success(null)
            }
            "viewerNativeVideoDetach" -> {
                viewers[id]?.let(videoUnderlay::detach)
                result.success(null)
            }
            "viewerNativeVideoPause" -> {
                val session = viewers[id]
                val paused = args["paused"] == true
                if (session == null) {
                    result.success(null)
                } else {
                    session.setOverlayPaused(paused, onResumeRefresh = onRefreshRateNeeded) { textureId ->
                        result.success(textureId)
                    }
                }
            }
            "viewerStop" -> {
                val session = viewers[id]
                if (session != null) videoUnderlay.detach(session)
                if (call.argument<Boolean>("keepPicture") == true) session?.disconnect()
                else session?.stop()
                result.success(null)
            }
            else -> result.notImplemented()
        }
    }

    fun dispose() {
        disposed = true
        videoUnderlay.dispose()
        hostWifiLock.setActive(false)
        unlockVault.dispose()
        fileChannel.setMethodCallHandler(null)
        files.values.forEach(RemoteFiles::stop)
        files.clear()
        for (session in viewers.values.toList()) {
            session.stop()
        }
        viewers.clear()
        channel.setMethodCallHandler(null)
    }
}
