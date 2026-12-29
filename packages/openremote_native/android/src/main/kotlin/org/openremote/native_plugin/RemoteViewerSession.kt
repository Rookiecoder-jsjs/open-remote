// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

package org.openremote.native_plugin

import android.content.Context
import android.net.ConnectivityManager
import android.net.LinkProperties
import android.net.Network
import android.net.NetworkCapabilities
import android.net.NetworkRequest
import android.os.Build
import android.graphics.Bitmap
import android.view.PixelCopy
import android.view.Surface
import android.util.Base64
import android.os.Handler
import android.os.Looper
import io.flutter.view.TextureRegistry
import org.json.JSONArray
import org.json.JSONObject
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicBoolean

/**
 * One outgoing remote session on Android backed by `libopenremote_viewer_core.so`,
 * `MediaCodec` -> `SurfaceTexture` video, and Opus audio playback.
 */
internal class RemoteViewerSession(
    context: Context,
    private val registry: TextureRegistry,
    private val trueColorResult: AndroidTrueColor.ProbeResult,
    private val hdrSupported: Boolean,
    private val hdrHeadroomProvider: () -> Float = { 1f },
    server: String,
    token: String,
    source: String,
    target: String,
    assistTarget: String = "",
    displayId: String = "",
    verifyCode: String = "",
    useFavoriteCode: Boolean = false,
    saveFavoriteCode: Boolean = false,
    mode: String,
    profile: String,
    relayOnly: Boolean = false,
    val nativeVideo: Boolean = false,
    observeStartup: Boolean = false,
    observeStreamHealth: Boolean = false,
    recovering: Boolean = false,
    private val softwareDecode: Boolean = false,
    private val onEvent: (Map<String, Any?>) -> Unit,
) {
    private val wifiLock = SessionWifiLock(context)
    private val network = if (observeStreamHealth) context.getSystemService(ConnectivityManager::class.java) else null
    private val mainHandler = Handler(Looper.getMainLooper())
    private val decodeExecutor = Executors.newSingleThreadExecutor { r ->
        Thread(r, "openremote-video-decode").apply {
            priority = Thread.MAX_PRIORITY
            isDaemon = true
        }
    }
    private val sendExecutor = Executors.newSingleThreadExecutor { r ->
        Thread(r, "openremote-viewer-send").apply { isDaemon = true }
    }

    // Flutter's ImageReader producer can sample the entire hardware buffer
    // (e.g. 592 rows for a 580-row picture). setSize alone cannot crop it.
    // SurfaceTexture carries the codec crop in its per-frame UV transform.
    private class VideoTexture(private val entry: TextureRegistry.SurfaceTextureEntry) : VideoOutput {
        override val surface = Surface(entry.surfaceTexture())
        fun id() = entry.id()

        override fun setSize(w: Int, h: Int) {
            entry.surfaceTexture().setDefaultBufferSize(w, h)
        }

        override fun release() {
            surface.release()
            entry.release()
        }
    }

    private val producer: VideoTexture = VideoTexture(registry.createSurfaceTexture())
    private var videoToken: Any? = null  // Main thread only (RemoteVideoSurface or RemoteVideoUnderlay).
    private var videoGeneration = 0L
    private var hdrRequest: String? = null
    private var trueColorRequest: String? = null
    private val trueColorDecoders: List<String> = trueColorResult.decoders
    private var colorDecoding = false  // Decode queue only.
    private var colorFrameTimestamp = 0L // Decode queue only.
    private class TrueColorTexture(val entry: TextureRegistry.SurfaceTextureEntry, val request: String) {
        val surface = Surface(entry.surfaceTexture())
        @Volatile var consumedAt = 0L
        @Volatile var confirmAt = 1L
        val callbackQueued = AtomicBoolean(false)

        fun release() {
            entry.setOnFrameConsumedListener(null)
            surface.release()
            entry.release()
        }
    }

    private var trueColorTexture: TrueColorTexture? = null
    private var hdrSurface: RemoteHdrSurface? = null
    private var colorReported = false
    private var colorPresentedAt = 0L
    private var hdrDeadline = 0L
    private var colorDisplay: Pair<Long, Map<String, Any?>>? = null
    private var hdrCheck: Runnable? = null
    private val audio = RemoteAudioPlayer()
    private val decoder: RemoteVideoDecoder
    @Volatile private var smooth = false
    private var multiScreenEpoch = 0L // Main thread.
    private var decodeMultiScreenEpoch = 0L // Decoder thread.
    private var multiScreenDecoders = emptyMap<Int, RemoteVideoDecoder>() // Decoder thread.
    private var multiScreenIds = emptyMap<String, Long>() // Main thread.

    private class WindowTextureSlot(
        val slot: Int,
        val epoch: Long,
        val windowId: Long,
        val producer: VideoTexture,
    ) {
        @Volatile var width = 0
        @Volatile var height = 0
        @Volatile var decoderName = ""
        val statsLock = Any()
        var outputCount = 0
        var latencyTotal = 0.0
        var latencyCount = 0
        var decodeTotalMs = 0.0
        var decodeCount = 0
        var statsAtNs = System.nanoTime()
    }
    private val windowSlots = LinkedHashMap<Int, WindowTextureSlot>() // Main thread.
    private val decodeWindowDecoders = LinkedHashMap<Int, Pair<WindowTextureSlot, RemoteVideoDecoder>>() // Decoder thread.
    private var coreHandle: Long = 0L
    @Volatile private var closed = false
    private var ended = false
    private var retainPicture = false
    private var waitingForRelease = false
    private var pictureKept = false
    private var micAvailable = false
    private var micSequence = 0
    @Volatile private var micEpoch = 0
    private var microphone: RemoteMicrophone? = null
    private var micTimeout: Runnable? = null
    private val micSlots = java.util.concurrent.Semaphore(4)
    private var frameWidth = 0
    private var frameHeight = 0

    private var decodeTotalMs = 0.0
    private var decodeCount = 0
    private var statsAtNs = System.nanoTime()
    private val frameLatencyLock = Any()
    private var frameLatencyTotal = 0.0
    private var frameLatencyCount = 0
    private var frameLatencyErrorUs = 0L
    private var frameLatencySource = ""
    private var frameLatencyCallbackEstimate = false
    private var receiveIntervalTotal = 0.0
    private var receiveIntervalCount = 0

    val textureId: Long get() = producer.id()

    private var unregisterNetwork: (() -> Unit)? = null

    private fun watchNetwork(context: Context, server: String) {
        if (Build.VERSION.SDK_INT < 24) return
        val manager = context.getSystemService(ConnectivityManager::class.java) ?: return
        val host = android.net.Uri.parse(server).host.orEmpty()
        val needsDns = !host.contains(':') && host.any { it != '.' && !it.isDigit() }
        val initial = manager.activeNetwork
        // Both callbacks run on ConnectivityManager's handler. Observe existing
        // Wi-Fi / cellular paths without requesting or forcing a new network.
        val candidates = mutableSetOf<Network>()
        var alternate: Network? = null
        fun updateAlternate() {
            val active = manager.activeNetwork
            val caps = active?.let { manager.getNetworkCapabilities(it) }
            val other = when {
                caps == null || !caps.hasCapability(NetworkCapabilities.NET_CAPABILITY_NOT_VPN) -> null
                caps.hasTransport(NetworkCapabilities.TRANSPORT_WIFI) -> NetworkCapabilities.TRANSPORT_CELLULAR
                caps.hasTransport(NetworkCapabilities.TRANSPORT_CELLULAR) -> NetworkCapabilities.TRANSPORT_WIFI
                else -> null
            }
            val next = if (other == null) null else candidates.firstOrNull {
                val available = manager.getNetworkCapabilities(it)
                it != active && available != null && available.hasTransport(other) &&
                    available.hasCapability(NetworkCapabilities.NET_CAPABILITY_NOT_VPN) &&
                    available.hasCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET)
            }
            if (alternate == next) return
            alternate = next
            mainHandler.post {
                if (!closed) send(mapOf("kind" to "alternate-network", "networkHandle" to (next?.networkHandle ?: 0L)))
            }
        }
        val callback = object : ConnectivityManager.NetworkCallback() {
            private var current: Network? = initial
            override fun onLost(network: Network) {
                if (network == current) current = null
                updateAlternate()
            }
            override fun onAvailable(network: Network) {
                if (current == network) return
                mainHandler.post { if (!closed) emit(mapOf("kind" to "startup-stage", "stage" to "network_available")) }
                if (!needsDns) ready(network)
            }
            override fun onLinkPropertiesChanged(network: Network, properties: LinkProperties) {
                if (properties.dnsServers.isNotEmpty()) ready(network)
            }
            private fun ready(network: Network) {
                if (current == network) return
                current = network
                mainHandler.post {
                    if (!closed) {
                        val validated = manager.getNetworkCapabilities(network)
                            ?.hasCapability(NetworkCapabilities.NET_CAPABILITY_VALIDATED)
                        val state = when (validated) {
                            true -> "default_validated"
                            false -> "default_unvalidated"
                            null -> "default_unknown"
                        }
                        emit(mapOf("kind" to "startup-stage", "stage" to state))
                        if (needsDns) emit(mapOf("kind" to "startup-stage", "stage" to "dns_configured"))
                        send(mapOf("kind" to "network-changed", "networkHandle" to network.networkHandle))
                    }
                }
                updateAlternate()
            }
            override fun onCapabilitiesChanged(network: Network, caps: NetworkCapabilities) {
                updateAlternate()
            }
        }
        manager.registerDefaultNetworkCallback(callback)
        // A Wi-Fi association may precede default-route selection. Observe it
        // without requesting a network or bypassing VPN / captive portal policy.
        val paths = object : ConnectivityManager.NetworkCallback() {
            private var validated: Network? = null
            override fun onAvailable(network: Network) {
                candidates.add(network)
                updateAlternate()
                if (network == manager.activeNetwork ||
                    manager.getNetworkCapabilities(network)?.hasTransport(NetworkCapabilities.TRANSPORT_WIFI) != true) return
                stage("wifi_link_up")
                // Warm network-specific DNS and TCP without moving the live
                // session, sending credentials, or bypassing an active VPN.
                if (!needsDns || host.isEmpty()) return
                val active = manager.activeNetwork ?: return
                val caps = manager.getNetworkCapabilities(active) ?: return
                if (!caps.hasCapability(NetworkCapabilities.NET_CAPABILITY_NOT_VPN) ||
                    !caps.hasTransport(NetworkCapabilities.TRANSPORT_CELLULAR)) return
                mainHandler.post {
                    if (!closed) send(mapOf("kind" to "wifi-link", "networkHandle" to network.networkHandle))
                }
            }
            override fun onCapabilitiesChanged(network: Network, caps: NetworkCapabilities) {
                updateAlternate()
                if (network != manager.activeNetwork && validated != network &&
                    caps.hasTransport(NetworkCapabilities.TRANSPORT_WIFI) &&
                    caps.hasCapability(NetworkCapabilities.NET_CAPABILITY_VALIDATED)) {
                    validated = network
                    stage("wifi_validated")
                }
            }
            override fun onLinkPropertiesChanged(network: Network, properties: LinkProperties) {
                // Both callbacks run on ConnectivityManager's default handler.
                // Start as soon as the new route is usable, without waiting for
                // VALIDATED. Never replace a working route with a non-default one.
                if (manager.activeNetwork == network) {
                    callback.onLinkPropertiesChanged(network, properties)
                }
            }
            override fun onLost(network: Network) {
                candidates.remove(network)
                updateAlternate()
            }
            private fun stage(name: String) {
                mainHandler.post { if (!closed) emit(mapOf("kind" to "startup-stage", "stage" to name)) }
            }
        }
        val observing = runCatching {
            manager.registerNetworkCallback(NetworkRequest.Builder()
                .addTransportType(NetworkCapabilities.TRANSPORT_WIFI)
                .addTransportType(NetworkCapabilities.TRANSPORT_CELLULAR)
                .addCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET).build(), paths)
        }.isSuccess
        unregisterNetwork = {
            manager.unregisterNetworkCallback(callback)
            if (observing) manager.unregisterNetworkCallback(paths)
        }
    }

    init {
        if (!OpenRemoteViewerCore.loaded) {
            producer.release()
            throw IllegalStateException("helper_missing")
        }
        decoder = RemoteVideoDecoder(
            producer = producer,
            mainHandler = mainHandler,
            onVideoSize = { w, h ->
                frameWidth = w
                frameHeight = h
                emit(mapOf("kind" to "video-size", "width" to w, "height" to h))
            },
            onOutput = ::recordVideoOutput,
            onFrameRendered = ::recordFrameRendered,
            onFirstSurfaceFrame = if (observeStartup) ({
                if (!closed) emit(mapOf("kind" to "video-surface-first"))
            }) else null,
            onReceiveInterval = { ms -> synchronized(frameLatencyLock) {
                receiveIntervalTotal += ms
                receiveIntervalCount++
            } },
            onHDRPresented = ::hdrPresented,
            onTrueColorPresented = ::trueColorPresented,
            onFrameLatency = { reading ->
                synchronized(frameLatencyLock) {
                    if (frameLatencyCount > 0 && (frameLatencySource != reading.source ||
                            frameLatencyCallbackEstimate != reading.callbackEstimate)) {
                        frameLatencyTotal = 0.0
                        frameLatencyCount = 0
                        frameLatencyErrorUs = 0
                    }
                    frameLatencyTotal += reading.ms
                    frameLatencyCount++
                    frameLatencyErrorUs = maxOf(frameLatencyErrorUs, reading.errorUs)
                    frameLatencySource = reading.source
                    frameLatencyCallbackEstimate = reading.callbackEstimate
                }
            },
            onHDRUnavailable = { request -> mainHandler.post {
                if (hdrRequest == request) hdrUnavailable(hdrSurface)
            } },
            trueColorDecoders = trueColorDecoders,
            onTrueColorUnavailable = { request -> mainHandler.post {
                if (trueColorRequest == request || trueColorTexture?.request == request) {
                    colorUnavailable(AndroidTrueColor.codec)
                }
            } },
            onKeyframeNeeded = { send(mapOf("kind" to "request-keyframe")) },
            onDecoderName = { name ->
                mainHandler.post { emit(mapOf("kind" to "decoder", "decoder" to name)) }
            },
            softwareDecode = softwareDecode,
        )
        val listener = object : OpenRemoteViewerCore.FrameListener {
            override fun onFrame(kind: Int, data: ByteArray?) {
                handleCoreFrame(kind, data)
            }
        }
        val hdrDecode = RemoteVideoDecoder.hdrDiagnostics()
        val hdrDecodeOk = hdrDecode.first.isNotEmpty()
        val codecs = if (softwareDecode) {
            RemoteVideoDecoder.codecsArgument(softwareDecode = true)
        } else {
            RemoteVideoDecoder.codecsArgument(softwareDecode = false) +
                (if (trueColorDecoders.isNotEmpty()) ",${AndroidTrueColor.codec}" else "") +
                (if (hdrSupported && hdrDecodeOk) ",h265-hdr" else "")
        }
        emit(mapOf(
            "kind" to "local-color-diagnostics",
            "colorDiagnostics" to buildLocalColorDiagnostics(
                hdrSupported = hdrSupported,
                trueColorResult = trueColorResult,
                nativeVideo = nativeVideo,
                softwareDecode = softwareDecode,
                hdrDecode = hdrDecode,
            ),
        ))
        val handle = OpenRemoteViewerCore.nativeStart(server, codecs, listener)
        if (handle <= 0L) {
            decoder.release()
            throw IllegalStateException("start_failed")
        }
        coreHandle = handle
        val connect = mutableMapOf<String, Any?>(
            "kind" to "connect",
            "receiveTiming" to true,
            "multiscreen" to true,
            "windowRemote" to true,
            "token" to token,
            "source" to source,
            "mode" to mode,
            "profile" to profile,
        )
        if (displayId.isEmpty() && target.isNotEmpty() && Build.VERSION.SDK_INT >= 24) {
            // Use a fresh default-network snapshot for both first join and recovery.
            val manager = context.getSystemService(ConnectivityManager::class.java)
            val active = runCatching { manager?.activeNetwork }.getOrNull()
            connect["resumeHandoff"] = true
            if (recovering) connect["handoff"] = true
            if (active != null) connect["networkHandle"] = active.networkHandle
        }
        if (displayId.isNotEmpty()) connect["displayId"] = displayId
        if (relayOnly) connect["relayOnly"] = true
        if (observeStartup) connect["observeStartup"] = true
        if (observeStreamHealth) connect["observeStreamHealth"] = true
        if (assistTarget.isNotEmpty()) {
            connect["assistTarget"] = assistTarget
            if (verifyCode.isNotEmpty()) connect["verifyCode"] = verifyCode
            if (useFavoriteCode) connect["useFavoriteCode"] = true
            if (saveFavoriteCode) connect["saveFavoriteCode"] = true
        } else {
            connect["target"] = target
        }
        send(connect)
        // ICE disconnection remains a fallback if the OS denies registration.
        runCatching { watchNetwork(context, server) }
        wifiLock.setActive(true)
    }

    @Volatile var displayHzProvider: () -> Double = { 0.0 }
    private val liveRefresh = LiveRefreshMonitor(mainHandler)
    private data class QueuedVideoFrame(
        val frame: ByteArray,
        val av1: Boolean,
        val receiveStartNs: Long,
        val queuedAtNs: Long,
    )
    private val videoQueueLock = Any()
    private val pendingVideoQueue = ArrayDeque<QueuedVideoFrame>()
    private var videoDrainActive = false
    private var waitingRecoveryKeyframe = false
    private var lastKeyframeRequestNs = 0L
    private var videoBacklogDrops = 0
    private var lastLoggedDisplayHz = 0.0
    private var lastLoggedLiveHz = 0.0

    private fun looksLikeSyncFrame(av1: Boolean, data: ByteArray): Boolean {
        if (data.isEmpty()) return false
        if (av1) {
            val idx = if (data.size > 8) 8 else 0
            val obuType = (data[idx].toInt() ushr 3) and 0x0f
            return obuType == 1
        }
        val limit = minOf(data.size, 512)
        var i = 0
        while (i + 3 < limit) {
            if (data[i].toInt() == 0 && data[i + 1].toInt() == 0) {
                val startLen = when {
                    data[i + 2].toInt() == 1 -> 3
                    i + 4 < limit && data[i + 2].toInt() == 0 && data[i + 3].toInt() == 1 -> 4
                    else -> {
                        i++
                        continue
                    }
                }
                val nal = i + startLen
                if (nal < limit) {
                    val b0 = data[nal].toInt() and 0xff
                    if (b0 == 0x40 && nal + 1 < limit && (data[nal + 1].toInt() and 0xff) == 0x01) return true
                    if ((b0 and 0x81) == 0) {
                        val hevcType = (b0 ushr 1) and 0x3f
                        if (hevcType in 16..21) return true
                    }
                    val h264Type = b0 and 0x9f
                    if (h264Type == 0x07 || h264Type == 0x05) return true
                }
                i = nal
                continue
            }
            i++
        }
        return false
    }

    private fun drainVideoQueue() {
        while (true) {
            val item = synchronized(videoQueueLock) {
                if (closed || pendingVideoQueue.isEmpty()) {
                    videoDrainActive = false
                    pendingVideoQueue.clear()
                    return
                }
                pendingVideoQueue.removeFirst()
            }
            decodeVideoItem(item.frame, item.av1, item.receiveStartNs)
        }
    }

    private fun decodeVideoItem(frame: ByteArray, av1: Boolean, receiveStartNs: Long) {
        if (closed) return
        val started = System.nanoTime()
        val before = if (colorDecoding) decoder.inputTimestamp else 0
        if (av1) decoder.decodeAv1(frame, receiveStartNs.takeIf { it > 0 }) else {
            val beforeWall = System.nanoTime()
            val wallUs = System.currentTimeMillis() * 1000
            val afterWall = System.nanoTime()
            val timing = if (!colorDecoding && afterWall >= beforeWall && afterWall - beforeWall <= 1_000_000L)
                FrameLatencyAnchor.read(frame, wallUs, beforeWall) else null
            decoder.decode(frame, timing, receiveStartNs.takeIf { it > 0 })
        }
        if (colorDecoding) {
            val after = decoder.inputTimestamp
            colorFrameTimestamp = if (after == before) 0 else after
        }
        val elapsedMs = (System.nanoTime() - started) / 1e6
        decodeTotalMs += elapsedMs
        decodeCount++
        val now = System.nanoTime()
        liveRefresh.noteFrame(now)
        val outputNs = synchronized(outputStatsLock) { lastOutputNs }
        if (!colorDecoding && decodeWatch.observe(outputNs != watchedOutputNs, now)) {
            mainHandler.post { if (!closed) emit(mapOf("kind" to "decode-failed")) }
        }
        watchedOutputNs = outputNs
        if (now - statsAtNs >= 1_000_000_000L) {
            val windowNs = now - statsAtNs
            statsAtNs = now
            var outCount = 0
            var maxGapNs = 0L
            var gaps50 = 0
            var gaps100 = 0
            var renCount = 0
            var renMaxGapNs = 0L
            synchronized(outputStatsLock) {
                outCount = outputCount
                maxGapNs = largestOutputGapNs
                gaps50 = outputGaps50
                gaps100 = outputGaps
                renCount = renderCount
                renMaxGapNs = largestRenderGapNs
                outputGaps50 = 0
                outputGaps = 0
                outputCount = 0
                largestOutputGapNs = 0L
                renderCount = 0
                largestRenderGapNs = 0L
            }
            val outFps = outCount * 1e9 / windowNs
            val renFps = if (renCount > 0) renCount * 1e9 / windowNs else null
            val hz = displayHzProvider().takeIf { it > 0.0 }
            val liveHz = liveRefresh.takeAverageHz()
            val sample = mutableMapOf<String, Any?>(
                "kind" to "local-frame-stats",
                "decodeMs" to (decodeTotalMs / maxOf(decodeCount, 1)),
                "outputFps" to outFps,
                "nativeActive" to (videoToken != null),
                "outputGapsOver50Ms" to gaps50,
                "outputGapsOver100Ms" to gaps100,
            )
            if (renFps != null) sample["renderFps"] = renFps
            if (renMaxGapNs > 0L) sample["renderMaxGapMs"] = renMaxGapNs / 1e6
            if (hz != null) sample["displayHz"] = hz
            if (liveHz != null) sample["liveDisplayHz"] = liveHz
            val hzJump =
                (hz != null && lastLoggedDisplayHz > 0.0 && kotlin.math.abs(hz - lastLoggedDisplayHz) >= 10.0) ||
                (liveHz != null && lastLoggedLiveHz > 0.0 && kotlin.math.abs(liveHz - lastLoggedLiveHz) >= 10.0)
            if ((renFps != null || hzJump) && (hzJump || lastRenderLogNs == 0L || now - lastRenderLogNs >= 5_000_000_000L)) {
                lastRenderLogNs = now
                if (hz != null) lastLoggedDisplayHz = hz
                if (liveHz != null) lastLoggedLiveHz = liveHz
                android.util.Log.i(
                    "OpenRemote",
                    String.format(
                        java.util.Locale.US,
                        "video-render-stats decode=%.1f render=%.1f maxGapMs=%.1f displayHz=%.1f liveHz=%.1f native=%b%s",
                        outFps,
                        renFps ?: 0.0,
                        renMaxGapNs / 1e6,
                        hz ?: 0.0,
                        liveHz ?: 0.0,
                        videoToken != null,
                        if (hzJump) " hzJump=true" else "",
                    ),
                )
            }
            synchronized(frameLatencyLock) {
                if (receiveIntervalCount > 0) sample["receiveIntervalMs"] = receiveIntervalTotal / receiveIntervalCount
                receiveIntervalTotal = 0.0
                receiveIntervalCount = 0
                if (frameLatencyCount > 0) {
                    sample["frameLatencyMs"] = frameLatencyTotal / frameLatencyCount
                    sample["frameLatencyErrorMs"] = frameLatencyErrorUs / 1000.0
                    sample["frameLatencySource"] = frameLatencySource
                    sample["frameLatencyEndpoint"] = if (frameLatencyCallbackEstimate) "callback" else "surface"
                }
                frameLatencyTotal = 0.0
                frameLatencyCount = 0
                frameLatencyErrorUs = 0
                frameLatencySource = ""
                frameLatencyCallbackEstimate = false
            }
            if (maxGapNs > 0L) {
                sample["largestOutputGapMs"] = maxGapNs / 1e6
            }
            decodeTotalMs = 0.0
            decodeCount = 0
            mainHandler.post { emit(sample) }
        }
    }
    private val outputStatsLock = Any()
    private var awaitingRestoredFrame = false
    private var outputCount = 0
    private var lastOutputNs = 0L
    private var largestOutputGapNs = 0L
    private var outputGaps50 = 0
    private var outputGaps = 0
    private var renderCount = 0
    private var lastRenderedNs = 0L
    private var largestRenderGapNs = 0L
    private var lastRenderLogNs = 0L

    // Invoked from the decoder output or pacer thread after MediaCodec enqueues
    // a frame to the Flutter surface.
    private val decodeWatch = DecodeFailureWatch()  // decodeExecutor
    private var watchedOutputNs = 0L  // decodeExecutor

    private fun recordFrameRendered(renderedNs: Long) {
        if (renderedNs <= 0L) return
        synchronized(outputStatsLock) {
            val prev = lastRenderedNs
            if (prev != 0L) {
                val gap = renderedNs - prev
                // Ignore duplicate timestamps collapsed into the same display vsync.
                if (gap < 4_000_000L) return
                if (gap < 5_000_000_000L) {
                    largestRenderGapNs = maxOf(largestRenderGapNs, gap)
                }
            }
            lastRenderedNs = renderedNs
            renderCount++
        }
    }

    private fun recordVideoOutput() {
        val now = System.nanoTime()
        val first = synchronized(outputStatsLock) {
            val isFirst = lastOutputNs == 0L
            if (!isFirst) {
                if (now - lastOutputNs > 50_000_000L) outputGaps50++
                if (now - lastOutputNs > 100_000_000L) outputGaps++
                largestOutputGapNs = maxOf(largestOutputGapNs, now - lastOutputNs)
            }
            lastOutputNs = now
            outputCount++
            val report = isFirst || awaitingRestoredFrame
            awaitingRestoredFrame = false
            report
        }
        if (first) {
            mainHandler.post { emit(mapOf("kind" to "video-output-first")) }
        }
    }

    private fun handleCoreFrame(kind: Int, body: ByteArray?) {
        if (kind == OpenRemoteViewerCore.KIND_VIDEO || kind == OpenRemoteViewerCore.KIND_VIDEO_AV1 ||
            kind == OpenRemoteViewerCore.KIND_VIDEO_TIMED || kind == OpenRemoteViewerCore.KIND_VIDEO_AV1_TIMED) {
            val payload = body ?: return
            val timed = kind == OpenRemoteViewerCore.KIND_VIDEO_TIMED || kind == OpenRemoteViewerCore.KIND_VIDEO_AV1_TIMED
            if (timed && payload.size <= 8) return
            var receiveStartNs = 0L
            if (timed) for (i in 0 until 8) receiveStartNs = (receiveStartNs shl 8) or (payload[i].toLong() and 0xff)
            val frame = if (timed) payload.copyOfRange(8, payload.size) else payload
            val av1 = kind == OpenRemoteViewerCore.KIND_VIDEO_AV1 || kind == OpenRemoteViewerCore.KIND_VIDEO_AV1_TIMED
            if (closed || decodeExecutor.isShutdown) return
            val nowNs = System.nanoTime()
            var requestKeyframe = false
            var shouldSchedule = false
            var droppedTotal = 0
            synchronized(videoQueueLock) {
                if (!closed) {
                    val oldest = pendingVideoQueue.firstOrNull()
                    if (oldest != null && (nowNs - oldest.queuedAtNs > 180_000_000L || pendingVideoQueue.size >= 16)) {
                        videoBacklogDrops += pendingVideoQueue.size
                        droppedTotal = videoBacklogDrops
                        pendingVideoQueue.clear()
                        waitingRecoveryKeyframe = true
                        if (nowNs - lastKeyframeRequestNs >= 500_000_000L) {
                            lastKeyframeRequestNs = nowNs
                            requestKeyframe = true
                        }
                    }
                    if (waitingRecoveryKeyframe) {
                        if (looksLikeSyncFrame(av1, frame)) {
                            waitingRecoveryKeyframe = false
                            pendingVideoQueue.addLast(QueuedVideoFrame(frame, av1, receiveStartNs, nowNs))
                            if (!videoDrainActive) {
                                videoDrainActive = true
                                shouldSchedule = true
                            }
                        } else if (nowNs - lastKeyframeRequestNs >= 500_000_000L) {
                            lastKeyframeRequestNs = nowNs
                            requestKeyframe = true
                        }
                    } else {
                        pendingVideoQueue.addLast(QueuedVideoFrame(frame, av1, receiveStartNs, nowNs))
                        if (!videoDrainActive) {
                            videoDrainActive = true
                            shouldSchedule = true
                        }
                    }
                }
            }
            if (requestKeyframe) {
                android.util.Log.w("OpenRemote", "video decode backlog dropped=$droppedTotal, requesting keyframe")
                send(mapOf("kind" to "request-keyframe"))
            }
            if (shouldSchedule) {
                try {
                    decodeExecutor.execute { drainVideoQueue() }
                } catch (_: Throwable) {
                    synchronized(videoQueueLock) {
                        videoDrainActive = false
                        pendingVideoQueue.clear()
                    }
                }
            }
            return
        }
        when (kind) {
            OpenRemoteViewerCore.KIND_VIDEO_MULTISCREEN -> {
                val packet = body ?: return
                if (packet.size <= 5) return
                val slot = packet[0].toInt()
                var epoch = 0L
                for (i in 1..4) epoch = (epoch shl 8) or (packet[i].toLong() and 0xff)
                enqueueVideo {
                    if (epoch == decodeMultiScreenEpoch) {
                        multiScreenDecoders[slot]?.decode(packet.copyOfRange(5, packet.size))
                    }
                }
            }
            OpenRemoteViewerCore.KIND_VIDEO_WINDOW -> {
                val packet = body ?: return
                if (packet.size <= 5) return
                val slot = packet[0].toInt()
                var epoch = 0L
                for (i in 1..4) epoch = (epoch shl 8) or (packet[i].toLong() and 0xff)
                val frame = packet.copyOfRange(5, packet.size)
                enqueueVideo {
                    val entry = decodeWindowDecoders[slot] ?: return@enqueueVideo
                    val meta = entry.first
                    if (meta.epoch != epoch) return@enqueueVideo
                    val started = System.nanoTime()
                    val beforeWall = started
                    val wallUs = System.currentTimeMillis() * 1000
                    val afterWall = System.nanoTime()
                    val timing = if (afterWall >= beforeWall && afterWall - beforeWall <= 1_000_000L)
                        FrameLatencyAnchor.read(frame, wallUs, beforeWall) else null
                    entry.second.decode(frame, timing)
                    val decodeMs = (System.nanoTime() - started) / 1e6
                    val now = System.nanoTime()
                    var statsEvent: Map<String, Any?>? = null
                    synchronized(meta.statsLock) {
                        meta.decodeTotalMs += decodeMs
                        meta.decodeCount++
                        val elapsedNs = now - meta.statsAtNs
                        if (elapsedNs >= 1_000_000_000L) {
                            val outFps = meta.outputCount * 1e9 / elapsedNs
                            val sample = mutableMapOf<String, Any?>(
                                "kind" to "window-local-stats",
                                "slot" to meta.slot,
                                "epoch" to meta.epoch,
                                "windowId" to meta.windowId,
                                "decodeMs" to (meta.decodeTotalMs / maxOf(meta.decodeCount, 1)),
                                "outputFps" to outFps,
                            )
                            if (meta.decoderName.isNotEmpty()) sample["decoder"] = meta.decoderName
                            if (meta.width > 0 && meta.height > 0) {
                                sample["videoWidth"] = meta.width
                                sample["videoHeight"] = meta.height
                            }
                            if (meta.latencyCount > 0) sample["frameLatencyMs"] = meta.latencyTotal / meta.latencyCount
                            meta.decodeTotalMs = 0.0
                            meta.decodeCount = 0
                            meta.outputCount = 0
                            meta.latencyTotal = 0.0
                            meta.latencyCount = 0
                            meta.statsAtNs = now
                            statsEvent = sample
                        }
                    }
                    statsEvent?.let { ev -> mainHandler.post { emit(ev) } }
                }
            }
            OpenRemoteViewerCore.KIND_WINDOW_CONTROL -> {
                val bytes = body ?: return
                val parsed = parseJsonObject(bytes) ?: return
                if (parsed["kind"] !is String) return
                mainHandler.post { receive(parsed) }
            }
            OpenRemoteViewerCore.KIND_ENDED -> {
                mainHandler.post { finish() }
            }
            OpenRemoteViewerCore.KIND_AUDIO -> {
                val packet = body ?: return
                if (!closed) audio.decode(packet)
            }
            OpenRemoteViewerCore.KIND_COMMAND, OpenRemoteViewerCore.KIND_CLIPBOARD -> {
                val bytes = body ?: return
                val parsed = parseJsonObject(bytes) ?: return
                if (parsed["kind"] !is String) return
                when (parsed["kind"]) {
                    "color-track" -> {
                        val mode = parsed["codec"] as? String
                        val request = parsed["id"] as? String
                        enqueueVideo {
                            colorDecoding = request != null && (mode == "h265-hdr" || mode == AndroidTrueColor.codec)
                            colorFrameTimestamp = 0
                            decoder.selectColor(mode, request)
                            mainHandler.post { receive(parsed) }
                        }
                    }
                    "stream-offer" -> enqueueVideo {
                        val rows = parsed["streamModes"] as? List<*> ?: emptyList<Any>()
                        send(mapOf("kind" to "stream-answer", "id" to parsed["id"],
                            "streamModes" to RemoteVideoDecoder.streamModes(rows)))
                    }
                    "stream-track" -> enqueueVideo {
                        val w = (parsed["width"] as? Number)?.toInt() ?: return@enqueueVideo
                        val h = (parsed["height"] as? Number)?.toInt() ?: return@enqueueVideo
                        decoder.armStream(w, h) {
                            if (!closed) send(mapOf("kind" to "video-presented", "id" to parsed["id"],
                                "width" to w, "height" to h))
                        }
                    }
                    "video-applied", "video-error" -> enqueueVideo {
                        decoder.armStream(0, 0, null)
                        mainHandler.post { receive(parsed) }
                    }
                    "display-frame" -> enqueueVideo {
                        if (colorDecoding) {
                            val timestamp = colorFrameTimestamp
                            if (timestamp != 0L) mainHandler.post { displayAfterColor(timestamp, parsed) }
                        } else {
                            mainHandler.post { receive(parsed) }
                        }
                    }
                    else -> mainHandler.post { receive(parsed) }
                }
            }
        }
    }

    private fun enqueueVideo(run: () -> Unit) {
        if (closed || decodeExecutor.isShutdown) return
        try { decodeExecutor.execute { if (!closed) run() } }
        catch (_: java.util.concurrent.RejectedExecutionException) {}
    }

    private fun receive(event: Map<String, Any?>) {
        if (closed) return
        if (event["kind"] == "startup-stage" && event["stage"] == "ice_restored") {
            synchronized(outputStatsLock) { awaitingRestoredFrame = true }
        }
        if (event["kind"] == "multiscreen-state") {
            configureMultiScreen(event)
            return
        }
        if (event["kind"] == "window-state") {
            configureWindows(event)
            return
        }
        if (event["kind"] == "accepted" && event["audio"] == true) {
            audio.start()
        }
        if (event["kind"] == "color-track") {
            val request = event["id"] as? String
            val mode = event["codec"]
            hdrRequest = request.takeIf { mode == "h265-hdr" }
            trueColorRequest = request.takeIf { mode == AndroidTrueColor.codec }
            trueColorTexture?.release()
            trueColorTexture = null
            colorReported = false
            colorPresentedAt = 0L
            hdrDeadline = android.os.SystemClock.uptimeMillis() + 1500
            colorDisplay = null
            hdrCheck?.let(mainHandler::removeCallbacks)
            hdrCheck = null
            if (mode == AndroidTrueColor.codec && request != null) {
                if (nativeVideo && videoToken != null) {
                    // Render 4:4:4 directly on the unified RemoteVideoUnderlay SurfaceView.
                    emit(event)
                    return
                }
                val entry = try { registry.createSurfaceTexture() } catch (_: Exception) { null }
                if (entry == null) {
                    colorUnavailable(AndroidTrueColor.codec)
                    return
                }
                val track = TrueColorTexture(entry, request)
                trueColorTexture = track
                entry.setOnFrameConsumedListener { trueColorConsumed(track) }
                enqueueVideo { decoder.setTrueColorSurface(request, track.surface) }
                emit(event + ("textureId" to entry.id()))
                return
            }
        }
        when (event["kind"]) {
            "codec-options" -> {
                emit(event + ("trueColorHardware" to trueColorDecoders.isNotEmpty()))
                return
            }
            "microphone-available" -> micAvailable = true
            "microphone-unavailable" -> {
                micAvailable = false
                stopMicrophone()
            }
            "microphone-setup", "microphone-ready", "microphone-error" -> {
                val epoch = (event["epoch"] as? Number)?.toInt() ?: return
                if (epoch != micEpoch) return
                when (event["kind"]) {
                    "microphone-setup" -> if (micTimeout != null) {
                        val stage = event["stage"] as? String ?: ""
                        when (stage) {
                            "download" -> waitForMicrophone(epoch, 215_000, "mic-download-timeout")
                            "install" -> waitForMicrophone(epoch, 180_000, "mic-setup-timeout")
                            else -> waitForMicrophone(epoch, 125_000, "virtual-device-install-cancelled")
                        }
                        emit(mapOf("kind" to "microphone-setup", "stage" to stage))
                    }
                    "microphone-ready" -> {
                        micTimeout?.let(mainHandler::removeCallbacks) ?: return
                        micTimeout = null
                        startMicrophone(epoch)
                    }
                    "microphone-error" -> stopMicrophone(event["error"] as? String ?: "microphone-link-unavailable")
                }
                return
            }
        }
        emit(event)
    }

    internal fun attachVideo(view: RemoteVideoSurface, surface: Surface) {
        attachVideoTarget(view, view.generation, surface)
    }

    internal fun detachVideo(view: RemoteVideoSurface, lost: Boolean) {
        detachVideoTarget(view, view.generation, lost)
    }

    internal fun attachUnderlay(
        token: Any,
        generation: Long,
        surface: Surface,
        onReady: (() -> Unit)? = null,
    ) {
        attachVideoTarget(token, generation, surface, onReady)
    }

    internal fun detachUnderlay(token: Any, lost: Boolean) {
        detachVideoTarget(token, videoGeneration, lost)
    }

    private fun attachVideoTarget(
        token: Any,
        generation: Long,
        surface: Surface,
        onReady: (() -> Unit)? = null,
    ) {
        if (!nativeVideo || closed || pictureKept) return
        if (generation < videoGeneration) return
        if (generation == videoGeneration && videoToken != null && videoToken !== token) return
        videoGeneration = generation
        videoToken = token
        android.util.Log.i("OpenRemote", "native-video attach gen=$generation")
        enqueueVideo {
            decoder.setVideoSurface(
                surface,
                ready = {
                    if (!closed && videoToken === token && surface.isValid) {
                        android.util.Log.i("OpenRemote", "native-video ready gen=$generation")
                        onReady?.let { mainHandler.post(it) }
                        emit(mapOf("kind" to "native-display-ready", "generation" to generation))
                    }
                },
                unavailable = {
                    mainHandler.post {
                        if (!closed && videoToken === token) {
                            videoToken = null
                            decoder.setRenderPaused(false)
                            android.util.Log.w("OpenRemote", "native-video unavailable gen=$generation why=surface_error")
                            emit(
                                mapOf(
                                    "kind" to "native-display-unavailable",
                                    "generation" to generation,
                                    "why" to "surface_error",
                                ),
                            )
                        }
                    }
                },
            )
        }
    }

    private fun detachVideoTarget(token: Any, generation: Long, lost: Boolean) {
        if (videoToken !== token) return
        videoToken = null
        decoder.setRenderPaused(false)
        enqueueVideo { decoder.setVideoSurface(null, null, null) }
        if (lost && !closed && !pictureKept) {
            // Surface destruction during backgrounding or rotation is transient;
            // restore the cover texture until surfaceCreated re-attaches.
            android.util.Log.i("OpenRemote", "native-video detached gen=$generation")
            emit(mapOf("kind" to "native-display-detached", "generation" to generation))
        }
    }

    /**
     * Freezes/resumes MediaCodec surface rendering in place while a Flutter
     * panel or dialog is open over the native underlay. Because SurfaceFlinger
     * retains the last hardware-rendered frame on the SurfaceView directly,
     * there is zero screenshot color/resolution shift, zero compositor bandwidth
     * contention during UI animations, and 1-frame resume on close.
     */
    fun setOverlayPaused(paused: Boolean, onResumeRefresh: () -> Unit, onResult: (Long?) -> Unit) {
        if (!paused) {
            decoder.setRenderPaused(false)
            if (!closed && videoToken != null) onResumeRefresh()
            android.util.Log.i("OpenRemote", "native-video overlay resume")
            onResult(null)
            return
        }
        if (closed || !nativeVideo || videoToken == null || trueColorTexture != null) {
            onResult(null)
            return
        }
        decoder.setRenderPaused(true)
        android.util.Log.i("OpenRemote", "native-video overlay freeze")
        onResult(null)
    }

    internal fun attachHdr(view: RemoteHdrSurface, surface: android.view.Surface) {
        if (closed) return
        hdrSurface = view
        enqueueVideo { decoder.setHDRSurface(surface) }
    }

    internal fun detachHdr(view: RemoteHdrSurface) {
        if (hdrSurface !== view) return
        hdrSurface = null
        enqueueVideo { decoder.setHDRSurface(null) }
    }

    internal fun onUnderlayDisplayChanged(supportsHdr10: Boolean) {
        if (hdrRequest != null && !supportsHdr10) {
            hdrUnavailable(null)
        }
    }

    private fun hdrPresented(request: String, timestamp: Long) {
        if (closed || hdrRequest != request) return
        val hasTarget = hdrSurface != null || (nativeVideo && videoToken != null)
        if (!hasTarget) return
        hdrCheck?.let(mainHandler::removeCallbacks)
        hdrCheck = null
        val now = android.os.SystemClock.uptimeMillis()
        val headroom = hdrSurface?.headroom ?: hdrHeadroomProvider()
        if (headroom <= 1f) {
            if (now < hdrDeadline) {
                val check = Runnable { hdrPresented(request, timestamp) }
                hdrCheck = check
                mainHandler.postDelayed(check, 100)
            } else {
                hdrUnavailable(hdrSurface)
            }
            return
        }
        hdrDeadline = now + 600
        colorFramePresented("h265-hdr", request, timestamp)
    }

    private fun trueColorPresented(request: String, timestamp: Long) {
        if (closed || trueColorRequest != request || trueColorTexture != null) return
        colorFramePresented(AndroidTrueColor.codec, request, timestamp)
    }

    private fun trueColorConsumed(track: TrueColorTexture) {
        val timestamp = track.entry.surfaceTexture().timestamp / 1000
        if (timestamp <= 0) return
        track.consumedAt = timestamp
        val minimum = track.confirmAt
        if (minimum != 0L && timestamp >= minimum && track.callbackQueued.compareAndSet(false, true)) {
            mainHandler.post {
                track.callbackQueued.set(false)
                if (trueColorTexture !== track || closed) return@post
                colorFramePresented(AndroidTrueColor.codec, track.request, track.consumedAt)
                track.confirmAt = colorDisplay?.first ?: 0
            }
        }
    }

    private fun colorFramePresented(codec: String, request: String, timestamp: Long) {
        colorPresentedAt = maxOf(colorPresentedAt, timestamp)
        if (!colorReported) {
            colorReported = true
            send(mapOf("kind" to "video-color-rendered", "codec" to codec, "id" to request))
            if (codec == AndroidTrueColor.codec) {
                emit(mapOf("kind" to "decoder", "decoder" to "H.265 4:4:4 · MediaCodec (GPU)"))
            }
        }
        colorDisplay?.let { (minimum, event) ->
            if (colorPresentedAt >= minimum) {
                colorDisplay = null
                receive(event)
            }
        }
    }

    private fun displayAfterColor(timestamp: Long, event: Map<String, Any?>) {
        val track = trueColorTexture
        if (hdrRequest == null && track == null) return
        if (colorPresentedAt >= timestamp) {
            receive(event)
            return
        }
        colorDisplay = timestamp to event
        if (track != null) {
            track.confirmAt = timestamp
            if (track.consumedAt >= timestamp) {
                colorFramePresented(AndroidTrueColor.codec, track.request, track.consumedAt)
                track.confirmAt = 0
            }
        }
    }

    private fun colorUnavailable(codec: String) {
        if (!closed) send(mapOf("kind" to "video-color-lost", "codec" to codec))
    }

    internal fun hdrUnavailable(view: RemoteHdrSurface?) {
        if (hdrRequest != null && (view == null || hdrSurface == null || hdrSurface === view)) {
            colorUnavailable("h265-hdr")
        }
    }

    private fun emit(event: Map<String, Any?>) {
        if (closed && event["kind"] != "ended") return
        if (event["kind"] == "error") {
            retainPicture = event["errorCode"] in setOf("session_rejoin", "network_unavailable", "recovery_failed", "signal_disconnected")
        }
        if (event["kind"] == "route" && network != null) {
            val caps = runCatching { network?.getNetworkCapabilities(network?.activeNetwork) }.getOrNull()
            val type = when {
                caps?.hasTransport(NetworkCapabilities.TRANSPORT_WIFI) == true -> "wifi"
                caps?.hasTransport(NetworkCapabilities.TRANSPORT_CELLULAR) == true -> "cellular"
                caps?.hasTransport(NetworkCapabilities.TRANSPORT_ETHERNET) == true -> "ethernet"
                else -> "unknown"
            }
            onEvent(event + ("networkType" to type))
        } else {
            onEvent(event)
        }
    }

    private fun send(command: Map<String, Any?>) {
        val handle = coreHandle
        if (handle <= 0L || sendExecutor.isShutdown) return
        val json = toJsonObject(command).toString()
        // Clipboard v2 fields use ASCII tokens and base64. Keep its local
        // message within the same byte limit as the desktop helpers.
        val bytes = (if (command["kind"] == "clipboard-v2") json.replace("\\/", "/") else json)
            .toByteArray(Charsets.UTF_8)
        try {
            sendExecutor.execute {
                OpenRemoteViewerCore.nativeSend(handle, bytes)
            }
        } catch (_: Throwable) {
        }
    }

    fun input(value: Map<String, Any?>) {
        if (!closed) send(mapOf("kind" to "input", "input" to value))
    }

    fun clipboard(value: Map<String, Any?>) {
        val kind = if (value["id"] == null) "clipboard" else "clipboard-v2"
        if (!closed) send(mapOf("kind" to kind, "clip" to value))
    }

    /** 流畅优先: every decoded picture in order, one per display refresh. */
    fun setSmooth(on: Boolean) {
        smooth = on
        decoder.setSmooth(on)
        enqueueVideo {
            multiScreenDecoders.values.forEach { it.setSmooth(on) }
            decodeWindowDecoders.values.forEach { it.second.setSmooth(on) }
        }
    }

    fun setMuted(muted: Boolean) {
        audio.setMuted(muted)
    }

    fun launchApp(request: String, appId: String) {
        send(mapOf("kind" to "launch-app", "id" to request, "appId" to appId))
    }

    private fun configureMultiScreen(event: Map<String, Any?>) {
        val state = event["multiscreen"] as? Map<*, *> ?: return
        val epoch = (state["epoch"] as? Number)?.toLong() ?: 0
        if (epoch != multiScreenEpoch) {
            multiScreenEpoch = epoch
            val producers = mutableMapOf<Int, VideoTexture>()
            try {
                for (value in state["tiles"] as? List<*> ?: emptyList<Any>()) {
                    val tile = value as? Map<*, *> ?: continue
                    val slot = (tile["slot"] as? Number)?.toInt() ?: continue
                    if (slot in 1..3) producers[slot] = VideoTexture(registry.createSurfaceTexture())
                }
            } catch (_: Exception) {
                producers.values.forEach { it.release() }
                send(mapOf("kind" to "multiscreen-set", "enabled" to false))
                emit(mapOf("kind" to "multiscreen-window-closed", "error" to "Auxiliary texture allocation failed"))
                return
            }
            multiScreenIds = producers.mapKeys { it.key.toString() }.mapValues { it.value.id() }
            // This task owns the new surfaces even if stop was queued in the meantime.
            decodeExecutor.execute {
                multiScreenDecoders.values.forEach { it.release() }
                decodeMultiScreenEpoch = epoch
                multiScreenDecoders = producers.mapValues { (_, surface) ->
                    RemoteVideoDecoder(producer = surface, mainHandler = mainHandler,
                        onVideoSize = { _, _ -> }, onDecoderName = {}, onOutput = {},
                        onKeyframeNeeded = { send(mapOf("kind" to "request-keyframe")) },
                        softwareDecode = softwareDecode).also {
                        it.setSmooth(smooth)
                    }
                }
            }
            if (epoch != 0L) send(mapOf("kind" to "request-keyframe"))
        }
        emit(event + ("textures" to multiScreenIds))
    }

    private fun configureWindows(event: Map<String, Any?>) {
        val streams = event["streams"] as? List<*> ?: emptyList<Any>()
        val activeSlots = HashSet<Int>()
        val added = ArrayList<WindowTextureSlot>()
        val removed = ArrayList<Int>()

        for (raw in streams) {
            val map = raw as? Map<*, *> ?: continue
            val slot = (map["slot"] as? Number)?.toInt() ?: continue
            val epoch = (map["epoch"] as? Number)?.toLong() ?: continue
            val wid = (map["windowId"] as? Number)?.toLong() ?: continue
            if (slot !in 1..8 || epoch <= 0L || wid <= 0L) continue
            activeSlots.add(slot)
            val existing = windowSlots[slot]
            if (existing != null && existing.epoch == epoch && existing.windowId == wid) {
                continue
            }
            if (existing != null) {
                windowSlots.remove(slot)
                removed.add(slot)
            }
            val prod = try { VideoTexture(registry.createSurfaceTexture()) } catch (_: Exception) { null } ?: continue
            val entry = WindowTextureSlot(slot, epoch, wid, prod)
            windowSlots[slot] = entry
            added.add(entry)
        }
        for (slot in windowSlots.keys.toList()) {
            if (slot !in activeSlots) {
                windowSlots.remove(slot)
                removed.add(slot)
            }
        }
        if (removed.isNotEmpty() || added.isNotEmpty()) {
            enqueueVideo {
                for (slot in removed) {
                    decodeWindowDecoders.remove(slot)?.second?.release()
                }
                for (entry in added) {
                    val dec = RemoteVideoDecoder(
                        producer = entry.producer,
                        mainHandler = mainHandler,
                        onVideoSize = { w, h ->
                            entry.width = w
                            entry.height = h
                        },
                        onOutput = {
                            synchronized(entry.statsLock) { entry.outputCount++ }
                        },
                        onFrameLatency = { reading ->
                            synchronized(entry.statsLock) {
                                entry.latencyTotal += reading.ms
                                entry.latencyCount++
                            }
                        },
                        onKeyframeNeeded = {
                            send(mapOf("kind" to "window-keyframe", "slot" to entry.slot))
                        },
                        softwareDecode = softwareDecode,
                        onDecoderName = { name ->
                            entry.decoderName = name
                        },
                    )
                    dec.setSmooth(smooth)
                    decodeWindowDecoders[entry.slot] = entry to dec
                }
            }
            for (entry in added) {
                send(mapOf("kind" to "window-keyframe", "slot" to entry.slot))
            }
        }
        val ids = windowSlots.mapKeys { it.key.toString() }.mapValues { it.value.producer.id() }
        emit(event + ("textures" to ids))
    }

    fun windowScreenshot(slot: Int, onResult: (Map<String, Any?>?) -> Unit) {
        val entry = windowSlots[slot]
        if (closed || entry == null) return onResult(null)
        val w = entry.width
        val h = entry.height
        if (w <= 0 || h <= 0 || w.toLong() * h > 35_000_000) return onResult(null)
        val pixels = Bitmap.createBitmap(w, h, Bitmap.Config.ARGB_8888)
        try {
            PixelCopy.request(entry.producer.surface, pixels, { result ->
                if (result != PixelCopy.SUCCESS) {
                    pixels.recycle()
                    onResult(null)
                } else {
                    android.os.AsyncTask.THREAD_POOL_EXECUTOR.execute {
                        val bytes = java.io.ByteArrayOutputStream()
                        val ok = try { pixels.compress(Bitmap.CompressFormat.PNG, 100, bytes) }
                            finally { pixels.recycle() }
                        mainHandler.post {
                            onResult(if (ok && !closed) mapOf("png" to bytes.toByteArray(), "width" to w, "height" to h) else null)
                        }
                    }
                }
            }, mainHandler)
        } catch (_: IllegalArgumentException) {
            pixels.recycle()
            onResult(null)
        }
    }

    fun quality(value: Map<String, Any?>) {
        val kind = value["kind"] as? String ?: return
        if (kind in setOf("multiscreen-set", "quality-set", "video-format-set", "video-codec-set", "display-mode-set", "session-set", "cursor-stream", "media-pause",
                "display-set", "display-add", "display-remove", "display-config", "display-primary", "display-confirm", "display-retry", "unlock-request",
                "window-list-request", "window-open", "window-close", "window-resize", "window-focus", "window-keyframe", "window-main-pause",
                "gamepad-connect", "gamepad-state", "gamepad-disconnect")) {
            send(value)
        }
    }

    fun setMicrophone(enabled: Boolean) {
        if (closed) return
        if (!enabled) return stopMicrophone()
        if (micEpoch != 0) return
        if (!micAvailable) return stopMicrophone("microphone-link-unavailable")
        val epoch = ++micSequence
        micEpoch = epoch
        waitForMicrophone(epoch, 5_000, "microphone-link-unavailable")
        send(mapOf("kind" to "microphone-start", "epoch" to epoch, "installDriver" to true))
    }

    private fun waitForMicrophone(epoch: Int, timeout: Long, error: String) {
        micTimeout?.let(mainHandler::removeCallbacks)
        micTimeout = Runnable { if (micEpoch == epoch) stopMicrophone(error) }
            .also { mainHandler.postDelayed(it, timeout) }
    }

    private fun startMicrophone(epoch: Int) {
        if (microphone != null) return
        microphone = RemoteMicrophone().also { capture ->
            capture.start(
                onReady = { mainHandler.post { if (micEpoch == epoch) emit(mapOf("kind" to "microphone-state", "enabled" to true)) } },
                packet = { packet ->
                    if (micEpoch == epoch && micSlots.tryAcquire()) {
                        val sentAt = System.nanoTime()
                        mainHandler.post {
                            try {
                                if (micEpoch == epoch && System.nanoTime() - sentAt < 100_000_000L) {
                                    send(mapOf("kind" to "microphone-packet", "epoch" to epoch,
                                        "packet" to Base64.encodeToString(packet, Base64.NO_WRAP)))
                                }
                            } finally { micSlots.release() }
                        }
                    }
                },
                failed = { mainHandler.post { if (micEpoch == epoch) stopMicrophone("microphone-capture-failed") } },
            )
        }
    }

    private fun stopMicrophone(error: String? = null) {
        val epoch = micEpoch
        micEpoch = 0
        micTimeout?.let(mainHandler::removeCallbacks)
        micTimeout = null
        microphone?.stop()
        microphone = null
        if (epoch != 0) send(mapOf("kind" to "microphone-stop", "epoch" to epoch))
        if (epoch != 0 || error != null) emit(mapOf("kind" to "microphone-state", "enabled" to false, "error" to error))
    }

    @android.annotation.TargetApi(34)
    fun hdrRegionLuma(crop: List<Double>, done: (Int?) -> Unit) {
        val video = hdrSurface ?: return done(null)
        val surface = video.getView() as? android.view.SurfaceView ?: return done(null)
        if (closed || hdrRequest == null || crop.any { it !in 0.0..1.0 }) return done(null)
        val rect = android.graphics.Rect(
            (crop[0] * frameWidth).toInt(), (crop[1] * frameHeight).toInt(),
            (crop[2] * frameWidth).toInt(), (crop[3] * frameHeight).toInt(),
        )
        if (rect.isEmpty) return done(null)
        val tile = Bitmap.createBitmap(15, 15, Bitmap.Config.ARGB_8888)
        try {
            PixelCopy.request(surface, rect, tile, { status ->
                val value = try {
                    if (status == PixelCopy.SUCCESS && !closed && hdrSurface === video) {
                        val pixels = IntArray(15 * 15)
                        tile.getPixels(pixels, 0, 15, 0, 0, 15, 15)
                        for (i in pixels.indices) {
                            val p = pixels[i]
                            pixels[i] = (54 * (p shr 16 and 255) + 183 * (p shr 8 and 255) + 19 * (p and 255)) shr 8
                        }
                        pixels.sort()
                        pixels[pixels.size / 2]
                    } else null
                } finally {
                    tile.recycle()
                }
                done(value)
            }, mainHandler)
        } catch (_: IllegalArgumentException) {
            tile.recycle()
            done(null)
        }
    }

    fun screenshot(onResult: (Map<String, Any?>?) -> Unit) {
        if (hdrRequest != null) return onResult(null)
        val w = frameWidth
        val h = frameHeight
        if (closed || w <= 0 || h <= 0) return onResult(null)
        if (w.toLong() * h > 35_000_000) return onResult(null)
        val pixels = Bitmap.createBitmap(w, h, Bitmap.Config.ARGB_8888)
        try {
            PixelCopy.request(trueColorTexture?.surface ?: decoder.videoSurface, pixels, { result ->
                if (result != PixelCopy.SUCCESS) {
                    pixels.recycle()
                    onResult(null)
                } else {
                    android.os.AsyncTask.THREAD_POOL_EXECUTOR.execute {
                        val bytes = java.io.ByteArrayOutputStream()
                        val ok = try { pixels.compress(Bitmap.CompressFormat.PNG, 100, bytes) }
                            finally { pixels.recycle() }
                        mainHandler.post {
                            onResult(if (ok && !closed) mapOf("png" to bytes.toByteArray(), "width" to w, "height" to h) else null)
                        }
                    }
                }
            }, mainHandler)
        } catch (_: IllegalArgumentException) {
            pixels.recycle()
            onResult(null)
        }
    }

    private fun closeCore() {
        val handle = coreHandle
        if (handle > 0L && !sendExecutor.isShutdown) {
            val rel = toJsonObject(mapOf("kind" to "input", "input" to mapOf("kind" to "release")))
                .toString().toByteArray(Charsets.UTF_8)
            val stopCmd = toJsonObject(mapOf("kind" to "stop")).toString().toByteArray(Charsets.UTF_8)
            coreHandle = 0L
            try {
                sendExecutor.execute {
                    OpenRemoteViewerCore.nativeSend(handle, rel)
                    OpenRemoteViewerCore.nativeSend(handle, stopCmd)
                    OpenRemoteViewerCore.nativeStop(handle)
                }
            } catch (_: Throwable) {
            }
        } else {
            coreHandle = 0L
        }
    }

    /** Ends the session but leaves the last frame in its texture until [stop]. */
    @Synchronized
    fun disconnect() {
        if (closed || pictureKept) return
        pictureKept = true
        mainHandler.removeCallbacks(releaseTimeout)
        wifiLock.setActive(false)
        stopMicrophone()
        runCatching { unregisterNetwork?.invoke() }
        unregisterNetwork = null
        liveRefresh.stop()
        audio.stop()
        closeCore()
    }

    @Synchronized
    fun stop() {
        wifiLock.setActive(false)
        if (closed) return
        stopMicrophone()
        closed = true
        runCatching { unregisterNetwork?.invoke() }
        unregisterNetwork = null
        hdrCheck?.let(mainHandler::removeCallbacks)
        hdrCheck = null
        hdrSurface = null
        videoToken = null
        decoder.setRenderPaused(false)
        val colorTexture = trueColorTexture
        trueColorTexture = null
        synchronized(videoQueueLock) {
            pendingVideoQueue.clear()
            waitingRecoveryKeyframe = false
        }
        liveRefresh.stop()
        audio.stop()
        closeCore()
        sendExecutor.shutdown()
        val releaseVideo = Runnable {
            multiScreenDecoders.values.forEach { it.release() }
            multiScreenDecoders = emptyMap()
            decodeWindowDecoders.values.forEach { it.second.release() }
            decodeWindowDecoders.clear()
            decoder.release()
            if (colorTexture != null) {
                mainHandler.post { colorTexture.release() }
            }
        }
        windowSlots.clear()
        try {
            decodeExecutor.execute(releaseVideo)
        } catch (_: java.util.concurrent.RejectedExecutionException) {
            releaseVideo.run()
        }
        decodeExecutor.shutdown()
        if (waitingForRelease) finish()
    }

    private val releaseTimeout = Runnable { finish() }

    private fun finish() {
        wifiLock.setActive(false)
        if (pictureKept && !closed) {
            waitingForRelease = true
            return
        }
        // EOF can precede the Dart error callback. viewerStop releases the
        // picture after handoff. Bound its lifetime if the engine disappears.
        if (retainPicture && !closed) {
            retainPicture = false
            stopMicrophone()
            runCatching { unregisterNetwork?.invoke() }
            unregisterNetwork = null
            audio.stop()
            waitingForRelease = true
            mainHandler.postDelayed(releaseTimeout, 65_000)
            return
        }
        mainHandler.removeCallbacks(releaseTimeout)
        waitingForRelease = false
        stop()
        if (ended) return
        ended = true
        onEvent(mapOf("kind" to "ended"))
    }

    companion object {
        fun buildLocalColorDiagnostics(
            hdrSupported: Boolean,
            trueColorResult: AndroidTrueColor.ProbeResult,
            nativeVideo: Boolean,
            softwareDecode: Boolean = false,
            hdrDecode: Triple<List<String>, String, String> = RemoteVideoDecoder.hdrDiagnostics(),
        ): Map<String, Any> {
            val hdrDecodeOk = hdrDecode.first.isNotEmpty()
            val osVersion = "Android ${Build.VERSION.RELEASE} (API ${Build.VERSION.SDK_INT})"
            val chip = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
                Build.SOC_MODEL.takeIf { it.isNotBlank() && it != Build.UNKNOWN } ?: Build.HARDWARE
            } else {
                Build.HARDWARE
            }
            val displayHdrState = when {
                Build.VERSION.SDK_INT < 34 -> "unsupported"
                hdrSupported -> "enabled"
                else -> "unsupported"
            }
            val displayHdrDetail = when {
                Build.VERSION.SDK_INT < 34 -> "Android < 14 (API ${Build.VERSION.SDK_INT})"
                hdrSupported -> "HDR10 display advertised"
                else -> "Display does not advertise HDR_TYPE_HDR10"
            }
            val hdrCap = if (softwareDecode) {
                mapOf(
                    "supported" to false,
                    "reason" to "software_decode_enabled",
                    "detail" to "CPU decode selected",
                )
            } else when {
                Build.VERSION.SDK_INT < 34 -> mapOf(
                    "supported" to false,
                    "reason" to "os_too_old",
                    "detail" to osVersion,
                )
                !hdrSupported -> mapOf(
                    "supported" to false,
                    "reason" to "display_no_hdr10",
                    "detail" to displayHdrDetail,
                )
                else -> mapOf(
                    "supported" to hdrDecodeOk,
                    "reason" to hdrDecode.second,
                    "detail" to hdrDecode.third,
                )
            }
            val cap444 = if (softwareDecode) {
                mapOf(
                    "supported" to false,
                    "reason" to "software_decode_enabled",
                    "detail" to "CPU decode selected",
                )
            } else {
                mapOf(
                    "supported" to trueColorResult.decoders.isNotEmpty(),
                    "reason" to trueColorResult.reason,
                    "detail" to trueColorResult.detail,
                )
            }
            val decList = RemoteVideoDecoder.decoders()
            val hwH264 = decList.contains("h264:hardware")
            val hwH265 = decList.contains("h265:hardware")
            val swH265 = RemoteVideoDecoder.canDecodeHevcSoftware()
            val hwAv1 = decList.contains("av1:hardware")
            val capH264 = if (softwareDecode) {
                mapOf("supported" to true, "reason" to "software_only", "detail" to "CPU decode selected")
            } else {
                mapOf(
                    "supported" to true,
                    "reason" to if (hwH264) "ok" else "software_only",
                    "detail" to if (hwH264) "MediaCodec H.264 (HW)" else "MediaCodec H.264",
                )
            }
            val capH265 = if (softwareDecode) {
                mapOf(
                    "supported" to swH265,
                    "reason" to if (swH265) "software_only" else "hw_decode_unsupported",
                    "detail" to if (swH265) "CPU decode selected" else "HEVC software decoder unavailable",
                )
            } else {
                mapOf(
                    "supported" to hwH265,
                    "reason" to if (hwH265) "ok" else "hw_decode_unsupported",
                    "detail" to if (hwH265) "MediaCodec H.265 (HW)" else "HEVC hardware decoder unavailable",
                )
            }
            val capAv1 = if (softwareDecode) {
                mapOf("supported" to false, "reason" to "software_decode_enabled", "detail" to "CPU decode selected")
            } else {
                mapOf(
                    "supported" to hwAv1,
                    "reason" to if (hwAv1) "ok" else "hw_decode_unsupported",
                    "detail" to if (hwAv1) "MediaCodec AV1 (HW)" else "AV1 hardware decoder unavailable",
                )
            }
            return mapOf(
                "h264" to capH264,
                "h265" to capH265,
                "av1" to capAv1,
                "hevc444" to cap444,
                "hevcHdr" to hdrCap,
                "env" to mapOf(
                    "role" to "viewer",
                    "os" to "android",
                    "osVersion" to osVersion,
                    "chip" to chip,
                    "displayHdrState" to displayHdrState,
                    "displayHdrDetail" to displayHdrDetail,
                    "softwareDecode" to softwareDecode,
                    "nativeVideo" to nativeVideo,
                ),
            )
        }

        private fun parseJsonObject(bytes: ByteArray): Map<String, Any?>? {
            return try {
                jsonToMap(JSONObject(String(bytes, Charsets.UTF_8)))
            } catch (_: Throwable) {
                null
            }
        }

        private fun jsonToMap(obj: JSONObject): Map<String, Any?> {
            val out = LinkedHashMap<String, Any?>()
            val it = obj.keys()
            while (it.hasNext()) {
                val k = it.next()
                out[k] = jsonValue(obj.opt(k))
            }
            return out
        }

        private fun jsonValue(v: Any?): Any? = when (v) {
            null, JSONObject.NULL -> null
            is JSONObject -> jsonToMap(v)
            is JSONArray -> List(v.length()) { i -> jsonValue(v.opt(i)) }
            else -> v
        }

        private fun toJsonObject(map: Map<*, *>): JSONObject {
            val obj = JSONObject()
            for ((k, v) in map) {
                if (k is String) obj.put(k, toJsonValue(v))
            }
            return obj
        }

        private fun toJsonValue(v: Any?): Any? = when (v) {
            null -> JSONObject.NULL
            is Map<*, *> -> toJsonObject(v)
            is List<*> -> JSONArray().apply { for (item in v) put(toJsonValue(item)) }
            else -> v
        }
    }
}
