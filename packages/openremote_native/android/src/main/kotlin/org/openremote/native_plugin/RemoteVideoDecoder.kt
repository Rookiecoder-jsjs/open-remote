// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

package org.openremote.native_plugin

import android.media.MediaCodec
import android.media.MediaCodecInfo
import android.media.MediaCodecList
import android.media.MediaFormat
import android.os.Build
import android.os.Handler
import android.os.HandlerThread
import android.os.Looper
import android.view.Choreographer
import android.view.Surface
import java.io.ByteArrayOutputStream
import java.nio.ByteBuffer

// The decoder owns a stable surface for its lifetime. Replay supplies an ImageReader.
internal interface VideoOutput {
    val surface: Surface
    fun setSize(w: Int, h: Int)
    fun release()
}

/**
 * Finds a decoder that gives no picture while video keeps arriving. Reports
 * once until a picture decodes again. Short losses recover on a keyframe.
 */
internal class DecodeFailureWatch {
    private var sinceNs = 0L
    private var lastNs = 0L
    private var frames = 0
    private var reported = false

    fun observe(decoded: Boolean, nowNs: Long): Boolean {
        val pause = nowNs - lastNs
        lastNs = nowNs
        if (decoded) {
            frames = 0
            reported = false
            return false
        }
        // A pause in the video, such as an app in the background, is not a failure.
        if (frames == 0 || pause > 1_000_000_000L) {
            sinceNs = nowNs
            frames = 0
        }
        frames++
        if (reported || frames < 10 || nowNs - sinceNs < 3_000_000_000L) return false
        reported = true
        return true
    }
}

/** Hardware H.264, H.265 and AV1 decoding. Call [decode] serially. */
internal class RemoteVideoDecoder(
    private val producer: VideoOutput,
    private val mainHandler: Handler = Handler(Looper.getMainLooper()),
    private val onVideoSize: (Int, Int) -> Unit,
    private val onDecoderName: (String) -> Unit,
    private val onOutput: () -> Unit,
    private val onFrameRendered: ((Long) -> Unit)? = null,
    @Volatile private var onFirstSurfaceFrame: (() -> Unit)? = null,
    private val onKeyframeNeeded: () -> Unit = {},
    private val onHDRPresented: (String, Long) -> Unit = { _, _ -> },
    private val onHDRUnavailable: (String) -> Unit = {},
    private val onTrueColorPresented: (String, Long) -> Unit = { _, _ -> },
    private val onFrameLatency: (FrameLatencyReading) -> Unit = {},
    private val onReceiveInterval: (Double) -> Unit = {},
    private val trueColorDecoders: List<String> = emptyList(),
    private val onTrueColorUnavailable: (String) -> Unit = {},
    private val softwareDecode: Boolean = false,
) {
    private var hdrRequest: String? = null
    private var hdrOutput: Surface? = null
    @Volatile private var trueColorRequest: String? = null
    private var trueColorOutput: Surface? = null
    @Volatile private var rejectedOutput: MediaCodec? = null
    val inputTimestamp: Long get() = synchronized(lock) { ptsUs }

    @Volatile private var nativeSurface: Surface? = null
    private var nativeReady: (() -> Unit)? = null
    private var nativeUnavailable: (() -> Unit)? = null
    val videoSurface: Surface get() = nativeSurface ?: producer.surface

    // Called on the decode queue. Start a new codec epoch so an old output
    // index or a delayed OnFrameRendered cannot acknowledge the new holder.
    fun setVideoSurface(
        surface: Surface?,
        ready: (() -> Unit)?,
        unavailable: (() -> Unit)? = null,
    ) = synchronized(lock) {
        if (!surfaceReady || nativeSurface === surface) return@synchronized
        nativeSurface = surface
        nativeReady = ready
        nativeUnavailable = unavailable
        if (hdrRequest == null && trueColorRequest == null) {
            resetLocked()
            waitForKeyframeLocked()
        } else {
            resetLocked()
            if (surface != null && surface.isValid) waitForKeyframeLocked()
            else stopRecoveryLocked()
        }
    }

    fun selectColor(mode: String?, request: String?) = synchronized(lock) {
        stopRecoveryLocked()
        resetLocked()
        hdrRequest = request.takeIf { mode == "h265-hdr" }
        trueColorRequest = request.takeIf { mode == AndroidTrueColor.codec }
        trueColorOutput = null
        hevc = false
        vps = null
        sps = null
        pps = null
    }

    fun setHDRSurface(surface: Surface?) = synchronized(lock) {
        if (hdrOutput === surface) return@synchronized
        hdrOutput = surface
        if (hdrRequest != null) {
            resetLocked()
            if (surface != null) waitForKeyframeLocked()
            else stopRecoveryLocked()
        }
    }
    fun setTrueColorSurface(request: String, surface: Surface) = synchronized(lock) {
        if (trueColorRequest == request) {
            trueColorOutput = surface
            waitForKeyframeLocked()
        }
    }

    private var hevc = false
    private var av1Config: ByteArray? = null
    private var vps: ByteArray? = null
    private var sps: ByteArray? = null
    private var pps: ByteArray? = null
    @Volatile private var codec: MediaCodec? = null
    private var expectKeyframe = true
    @Volatile private var announcedW = 0
    @Volatile private var announcedH = 0
    // A thread that hands each picture to the surface as soon as MediaCodec has
    // it. Collecting output only when the next access unit arrives made a decoded
    @Volatile private var outputCodec: MediaCodec? = null
    private var reportedName = ""
    @Volatile private var surfaceReady = true
    private var ptsUs = 0L
    private data class Presentation(val width: Int, val height: Int, val after: Long, val ready: () -> Unit)
    private var trial: Presentation? = null

    fun armStream(width: Int, height: Int, ready: (() -> Unit)?) = synchronized(lock) {
        trial = ready?.let { Presentation(width, height, ptsUs, it) }
    }
    private val frameTimings = LinkedHashMap<Long, FrameLatencyAnchor>()
    private val receiveTimings = LinkedHashMap<Long, Long>()
    @Volatile private var receivePending = false
    private var frameListenerCodec: MediaCodec? = null

    private val lock = Any()
    private var recovering = false
    private val retryKeyframe = object : Runnable {
        override fun run() {
            synchronized(lock) {
                if (!recovering) return
                mainHandler.postDelayed(this, 500L)
            }
            onKeyframeNeeded()
        }
    }

    private fun waitForKeyframeLocked() {
        expectKeyframe = true
        if (!recovering) {
            recovering = true
            mainHandler.post(retryKeyframe)
        }
    }

    private fun stopRecoveryLocked() {
        if (recovering) {
            recovering = false
            mainHandler.removeCallbacks(retryKeyframe)
        }
    }

    fun decode(accessUnit: ByteArray, timing: FrameLatencyAnchor? = null, receiveStartNs: Long? = null) {
        synchronized(lock) {
            val outputReady = when {
                hdrRequest != null -> (nativeSurface ?: hdrOutput)?.isValid == true
                trueColorRequest != null -> (nativeSurface ?: trueColorOutput)?.isValid == true
                else -> surfaceReady
            }
            if (!outputReady) return
            val nals = splitNalUnits(accessUnit)
            if (nals.isEmpty()) return
            if (av1Config != null) {
                av1Config = null
                resetLocked()
            }

            val hasVps = nals.any { it.size > 1 && it[0] == 0x40.toByte() && it[1] == 0x01.toByte() }
            val hasSps264 = nals.any { (it[0].toInt() and 0x9f) == 0x07 }
            var changed = false
            if ((hasVps && !hevc) || (hasSps264 && hevc)) {
                hevc = !hevc
                vps = null
                sps = null
                pps = null
                changed = true
            }

            val slices = ArrayList<AnnexBNal>(nals.size)
            var isSync = false
            var isCra = false
            for (nal in nals) {
                val first = nal[0].toInt() and 0xff
                if (hevc) {
                    when ((first ushr 1) and 0x3f) {
                        32 -> if (!nal.matches(vps)) { vps = nal.snapshot(); changed = true }
                        33 -> if (!nal.matches(sps)) { sps = nal.snapshot(); changed = true }
                        34 -> if (!nal.matches(pps)) { pps = nal.snapshot(); changed = true }
                        in 16..21 -> {
                            isSync = true
                            isCra = ((first ushr 1) and 0x3f) == 21
                            slices.add(nal)
                        }
                        in 0..9 -> slices.add(nal)
                    }
                } else {
                    when (first and 0x1f) {
                        7 -> if (!nal.matches(sps)) { sps = nal.snapshot(); changed = true }
                        8 -> if (!nal.matches(pps)) { pps = nal.snapshot(); changed = true }
                        5 -> { isSync = true; slices.add(nal) }
                        in 1..4 -> slices.add(nal)
                    }
                }
            }

            if (changed) resetLocked()
            if (slices.isEmpty()) return
            if (recovering) {
                // IDR/BLA reset prediction in the bitstream. Keep queued, valid
                // output through those refreshes. CRA can lead an open GOP.
                codec?.let { active ->
                    try {
                        drainLocked(active, waitFirstFrame = false)
                        if (isCra) { active.flush(); receiveTimings.clear(); receivePending = false }
                    } catch (_: Exception) {
                        resetLocked()
                    }
                }
            }
            if (expectKeyframe && !isSync) return
            if (codec == null && !configureLocked()) return

            val decoder = codec ?: return
            try {
                val inputIndex = decoder.dequeueInputBuffer(10_000)
                if (inputIndex < 0) {
                    waitForKeyframeLocked()
                    drainLocked(decoder, waitFirstFrame = false)
                    return
                }
                val buf = checkNotNull(decoder.getInputBuffer(inputIndex))
                buf.clear()
                var total = 0
                if (isSync) {
                    total += putAnnexB(buf, vps)
                    total += putAnnexB(buf, sps)
                    total += putAnnexB(buf, pps)
                }
                for (slice in slices) {
                    total += slice.writeTo(buf)
                }
                ptsUs += 16_667L
                if (receiveStartNs != null && receiveStartNs > 0) {
                    receiveTimings[ptsUs] = receiveStartNs
                    while (receiveTimings.size > 64) receiveTimings.remove(receiveTimings.keys.first())
                    receivePending = true
                }
                if (trial != null && isSync && isHardware(decoder.codecInfo)) {
                    installFrameListener(decoder, null)
                }
                val flags = if (isSync) MediaCodec.BUFFER_FLAG_KEY_FRAME else 0
                if (timing != null) {
                    if (installFrameListener(decoder, hdrRequest)) {
                        frameTimings[ptsUs] = timing
                        while (frameTimings.size > 64) frameTimings.remove(frameTimings.keys.first())
                    }
                }
                decoder.queueInputBuffer(inputIndex, 0, total, ptsUs, flags)
                expectKeyframe = false
                if (isSync) stopRecoveryLocked()
                drainLocked(decoder, waitFirstFrame = isSync || announcedW == 0)
            } catch (_: Throwable) {
                // An acquired input index may be unusable or partially filled.
                resetLocked()
                waitForKeyframeLocked()
            }
        }
    }

    fun decodeAv1(frame: ByteArray, receiveStartNs: Long? = null) {
        synchronized(lock) {
            if (!surfaceReady || frame.size <= 8 || (frame[4].toInt() and 0xff) != 0x81 ||
                (frame[5].toInt() and 0xe0) != 0 || (frame[6].toInt() and 0x7c) != 0x0c
            ) return
            val width = ((frame[0].toInt() and 0xff) shl 8) or (frame[1].toInt() and 0xff)
            val height = ((frame[2].toInt() and 0xff) shl 8) or (frame[3].toInt() and 0xff)
            if (width !in 1..8192 || height !in 1..8192) return
            // MediaCodec's AV1 csd-0 uses an AV1CodecConfigurationRecord,
            // as supplied by Android's MP4 extractor. Samples contain OBUs.
            val sequence = av1SequenceHeader(frame)
            if (sequence != null) {
                val config = frame.copyOfRange(0, 8) + sequence
                if (av1Config?.contentEquals(config) != true) {
                    stopRecoveryLocked()
                    resetLocked()
                    av1Config = config
                }
            }
            val config = av1Config ?: return
            if ((expectKeyframe && sequence == null) || (0 until 8).any { config[it] != frame[it] }) return
            if (codec == null) {
                val format = MediaFormat.createVideoFormat(MediaFormat.MIMETYPE_VIDEO_AV1, width, height)
                format.setInteger(MediaFormat.KEY_PROFILE, MediaCodecInfo.CodecProfileLevel.AV1ProfileMain8)
                format.setByteBuffer("csd-0", ByteBuffer.wrap(config, 4, config.size - 4).slice())
                if (!openDecoder(format, MediaFormat.MIMETYPE_VIDEO_AV1, "AV1")) return
            }
            val decoder = codec ?: return
            try {
                val index = decoder.dequeueInputBuffer(10_000)
                if (index >= 0) {
                    val buffer = decoder.getInputBuffer(index)
                    if (buffer == null || buffer.capacity() < frame.size - 8) {
                        resetLocked()
                        return
                    }
                    buffer.clear()
                    buffer.put(frame, 8, frame.size - 8)
                    ptsUs += 16_667L
                    if (receiveStartNs != null && receiveStartNs > 0) {
                        receiveTimings[ptsUs] = receiveStartNs
                        while (receiveTimings.size > 64) receiveTimings.remove(receiveTimings.keys.first())
                        receivePending = true
                    }
                    val flags = if (sequence != null) MediaCodec.BUFFER_FLAG_KEY_FRAME else 0
                    decoder.queueInputBuffer(index, 0, frame.size - 8, ptsUs, flags)
                    if (sequence != null) stopRecoveryLocked()
                    expectKeyframe = false
                }
                drainLocked(decoder, waitFirstFrame = sequence != null || announcedW == 0)
            } catch (_: Throwable) {
                resetLocked()
            }
        }
    }

    private fun configureLocked(): Boolean {
        val spsBytes = sps ?: return false
        val ppsBytes = pps ?: return false
        val vpsBytes = if (hevc) (vps ?: return false) else null
        val mime = if (hevc) MediaFormat.MIMETYPE_VIDEO_HEVC else MediaFormat.MIMETYPE_VIDEO_AVC
        val format = MediaFormat.createVideoFormat(mime, 1920, 1080)
        if (hevc) {
            val csd0 = ByteArrayOutputStream()
            writeStartCode(csd0, vpsBytes!!)
            writeStartCode(csd0, spsBytes)
            writeStartCode(csd0, ppsBytes)
            format.setByteBuffer("csd-0", ByteBuffer.wrap(csd0.toByteArray()))
        } else {
            val csd0 = ByteArrayOutputStream()
            writeStartCode(csd0, spsBytes)
            val csd1 = ByteArrayOutputStream()
            writeStartCode(csd1, ppsBytes)
            format.setByteBuffer("csd-0", ByteBuffer.wrap(csd0.toByteArray()))
            format.setByteBuffer("csd-1", ByteBuffer.wrap(csd1.toByteArray()))
        }
        return openDecoder(format, mime, if (hevc) "H.265" else "H.264")
    }

    private fun openDecoder(format: MediaFormat, mime: String, videoName: String): Boolean {
        val request = hdrRequest
        if (request != null) {
            val surface = (nativeSurface ?: hdrOutput)?.takeIf { it.isValid } ?: return false
            if (mime != MediaFormat.MIMETYPE_VIDEO_HEVC) return false
            format.setInteger(MediaFormat.KEY_COLOR_STANDARD, MediaFormat.COLOR_STANDARD_BT2020)
            format.setInteger(MediaFormat.KEY_COLOR_TRANSFER, MediaFormat.COLOR_TRANSFER_ST2084)
            format.setInteger(MediaFormat.KEY_COLOR_RANGE, MediaFormat.COLOR_RANGE_LIMITED)
            format.setInteger(MediaFormat.KEY_PRIORITY, 0)
            for (name in hdrHardwareDecoders()) {
                val created = try { MediaCodec.createByCodecName(name) } catch (_: Exception) { continue }
                if (startDecoder(created, format, surface, "H.265 Main 10")) return true
            }
            onHDRUnavailable(request)
            return false
        }
        val trueColor = trueColorRequest
        if (trueColor != null) {
            val surface = (nativeSurface ?: trueColorOutput)?.takeIf { it.isValid } ?: return false
            if (mime != MediaFormat.MIMETYPE_VIDEO_HEVC) return false
            format.setInteger(MediaFormat.KEY_PRIORITY, 0)
            for (name in trueColorDecoders) {
                val created = try { MediaCodec.createByCodecName(name) } catch (_: Exception) { continue }
                if (startDecoder(created, format, surface, "H.265 4:4:4")) return true
            }
            onTrueColorUnavailable(trueColor)
            return false
        }
        val surface = try { videoSurface } catch (_: Throwable) { return false }
        if (!surface.isValid) return false
        format.setInteger(MediaFormat.KEY_PRIORITY, 0)
        if (!softwareDecode && Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            format.setInteger(MediaFormat.KEY_LOW_LATENCY, 1)
        }

        val ok = if (mime == MediaFormat.MIMETYPE_VIDEO_AV1) {
            if (softwareDecode) false
            else av1HardwareDecoders().any { name ->
                val created = try { MediaCodec.createByCodecName(name) } catch (_: Throwable) { null }
                created != null && startDecoder(created, format, surface, videoName)
            }
        } else {
            val created = try {
                val name = findPreferredDecoder(mime, preferSoftware = softwareDecode)
                if (name != null) MediaCodec.createByCodecName(name) else MediaCodec.createDecoderByType(mime)
            } catch (_: Throwable) {
                try {
                    MediaCodec.createDecoderByType(mime)
                } catch (_: Throwable) {
                    null
                }
            }
            created != null && startDecoder(created, format, surface, videoName)
        }
        if (!ok && nativeSurface != null && surface === nativeSurface) {
            nativeSurface = null
            nativeReady = null
            val unavailable = nativeUnavailable
            nativeUnavailable = null
            unavailable?.invoke()
            waitForKeyframeLocked()
        }
        return ok
    }

    private fun startDecoder(
        created: MediaCodec, format: MediaFormat, surface: android.view.Surface, videoName: String,
    ): Boolean {
        return try {
            val request = hdrRequest
            val trueColor = trueColorRequest
            if (request != null || trueColor != null) {
                check(Build.VERSION.SDK_INT >= 29 && created.codecInfo.isHardwareAccelerated)
            }
            created.configure(format, surface, null, 0)
            created.start()
            codec = created
            startOutputThread(created)
            if (request != null) check(installFrameListener(created, request))
            else if (trueColor != null) check(installFrameListener(created, trueColor))
            else if (onFirstSurfaceFrame != null || nativeReady != null) installFrameListener(created, null)
            val hw = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                created.codecInfo.isHardwareAccelerated
            } else {
                !created.name.startsWith("OMX.google.", ignoreCase = true)
            }
            if (onFrameRendered != null && request == null && trueColor == null) installFrameListener(created, null)
            val label = buildString {
                append(videoName)
                append(" · MediaCodec")
                append(if (hw) " (GPU)" else " (CPU)")
            }
            if (label != reportedName) {
                reportedName = label
                if (trueColorRequest == null) onDecoderName(label)
            }
            true
        } catch (_: Throwable) {
            try { created.release() } catch (_: Throwable) {}
            false
        }
    }

    private var renderCallbackThread: HandlerThread? = null
    private var renderCallbackHandler: Handler? = null

    private fun frameListenerHandler(): Handler {
        renderCallbackHandler?.let { return it }
        val thread = HandlerThread("or-frame-rendered").apply { start() }
        val handler = Handler(thread.looper)
        renderCallbackThread = thread
        renderCallbackHandler = handler
        return handler
    }

    // Runs on a dedicated background HandlerThread so 120 Hz hardware
    // presentation receipts never add work to the UI thread.
    private fun installFrameListener(created: MediaCodec, request: String?): Boolean {
        if (frameListenerCodec === created) return true
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.M) return false
        return try {
            val handler = if (onFrameRendered != null) frameListenerHandler() else mainHandler
            created.setOnFrameRenderedListener({ active, timestamp, renderedNs ->
                var timing: FrameLatencyAnchor? = null
                var first: (() -> Unit)? = null
                var isHdr = false
                var isTrueColor = false
                val current = synchronized(lock) {
                    if (codec === active) timing = frameTimings.remove(timestamp)
                    if (codec === active) {
                        first = nativeReady
                        nativeReady = null
                        if (first != null && frameTimings.isEmpty() && onFrameRendered == null &&
                            hdrRequest == null && trueColorRequest == null) {
                            runCatching { active.setOnFrameRenderedListener(null, null) }
                            frameListenerCodec = null
                        }
                    }
                    isHdr = request != null && hdrRequest == request
                    isTrueColor = request != null && trueColorRequest == request
                    codec === active && (request == null || isHdr || isTrueColor)
                }
                timing?.reading(renderedNs, System.nanoTime(), timestamp)?.let(onFrameLatency)
                if (current) {
                    onFrameRendered?.invoke(renderedNs)
                    first?.let { cb -> mainHandler.post(cb) }
                    // MediaCodec rendered to the surface. Flutter composition may be later.
                    onFirstSurfaceFrame?.let { report ->
                        onFirstSurfaceFrame = null
                        mainHandler.post(report)
                    }
                    if (isHdr && request != null) mainHandler.post { onHDRPresented(request, timestamp) }
                    else if (isTrueColor && request != null) mainHandler.post { onTrueColorPresented(request, timestamp) }
                    // D5. Only confirm output from the marked generation.
                    val ready = synchronized(lock) {
                        trial?.takeIf { codec === active && timestamp > it.after &&
                            announcedW == it.width && announcedH == it.height && isHardware(active.codecInfo) }
                            ?.also { trial = null }?.ready
                    }
                    ready?.invoke()
                }
            }, handler)
            frameListenerCodec = created
            true
        } catch (_: Throwable) { false }
    }

    @Volatile private var renderPaused = false

    /**
     * Suppresses output buffer rendering while keeping the codec and reference
     * chain alive (e.g. while a blurred Flutter overlay covers the underlay
     * SurfaceView). Resuming renders the very next decoded frame with no
     * keyframe wait.
     */
    fun setRenderPaused(paused: Boolean) {
        if (renderPaused == paused) return
        renderPaused = paused
        if (paused) synchronized(paceLock) {
            val active = pendingCodec
            while (pending.isNotEmpty()) present(active, pending.removeFirst(), render = false)
            backlog = 0
        }
    }

    private fun drainLocked(decoder: MediaCodec, waitFirstFrame: Boolean) {
        if (outputCodec === decoder) return  // the output thread collects pictures
        val info = MediaCodec.BufferInfo()
        var timeoutUs = if (waitFirstFrame) 15_000L else 0L
        while (true) {
            val outIndex = decoder.dequeueOutputBuffer(info, timeoutUs)
            timeoutUs = 0L
            when {
                outIndex == MediaCodec.INFO_OUTPUT_FORMAT_CHANGED -> formatChanged(decoder)
                outIndex >= 0 -> {
                    noteDecoded(decoder, info.presentationTimeUs)
                    val valid = codec === decoder && rejectedOutput !== decoder
                    val render = valid && !renderPaused
                    decoder.releaseOutputBuffer(outIndex, render)
                    if (render) renderedOutput()
                    else if (valid) onOutput()
                }
                else -> return
            }
        }
    }

    private fun noteDecoded(decoder: MediaCodec, pts: Long) {
        if (!receivePending) return
        val start = synchronized(lock) {
            val found = if (codec === decoder) receiveTimings.remove(pts) else null
            receivePending = receiveTimings.isNotEmpty()
            found
        } ?: return
        val now = System.nanoTime()
        if (now >= start && now - start < 10_000_000_000L) onReceiveInterval((now - start) / 1e6)
    }

    // 流畅优先 (smooth playback): Flutter's surface keeps only the newest
    // picture, so two pictures landing within one refresh showed one and dropped
    // the other. Smooth playback hands at most one picture to the surface per
    // display refresh, keeps the rest in MediaCodec (at most two waiting) and
    // releases the oldest at the next vsync. A backlog that lasts 30 refreshes
    // drops one picture to catch up. Requires the output thread.
    @Volatile private var smooth = false
    private val paceLock = Any()
    private val pending = ArrayDeque<Int>()
    private var pendingCodec: MediaCodec? = null
    private var releasedThisVsync = false
    private var backlog = 0
    private var vsyncPosted = false
    private var pacerThread: HandlerThread? = null
    private var pacer: Handler? = null
    private val onVsync = Choreographer.FrameCallback { vsync() }

    fun setSmooth(on: Boolean) {
        val enabled = on
        if (smooth == enabled) return
        smooth = enabled
        if (!enabled) synchronized(paceLock) {
            // Hand over what is waiting; the surface keeps the newest.
            val decoder = pendingCodec
            while (pending.isNotEmpty()) present(decoder, pending.removeFirst())
            pendingCodec = null
            backlog = 0
        }
    }

    private fun present(decoder: MediaCodec?, index: Int, render: Boolean = true) {
        if (decoder == null) return
        try {
            val draw = render && !renderPaused && codec === decoder
            decoder.releaseOutputBuffer(index, draw)
            if (draw) renderedOutput()
            else if (render && codec === decoder) onOutput()
        } catch (_: Throwable) {}
    }

    private fun pace(decoder: MediaCodec, index: Int) = synchronized(paceLock) {
        if (pendingCodec !== decoder) {
            pending.clear()
            pendingCodec = decoder
        }
        if (pending.isEmpty() && !releasedThisVsync) {
            releasedThisVsync = true
            present(decoder, index)
        } else {
            pending.addLast(index)
            while (pending.size > 2) present(decoder, pending.removeFirst(), render = false)
        }
        requestVsyncLocked()
    }

    private fun requestVsyncLocked() {
        if (vsyncPosted) return
        vsyncPosted = true
        val handler = pacer ?: HandlerThread("openremote-video-pacer").apply {
            priority = Thread.MAX_PRIORITY
            isDaemon = true
            start()
        }.let { thread ->
            pacerThread = thread
            Handler(thread.looper).also { pacer = it }
        }
        handler.post { Choreographer.getInstance().postFrameCallback(onVsync) }
    }

    private fun vsync() = synchronized(paceLock) {
        vsyncPosted = false
        val hadRelease = releasedThisVsync
        releasedThisVsync = false
        if (pending.isNotEmpty()) {
            present(pendingCodec, pending.removeFirst())
            releasedThisVsync = true
            backlog = if (pending.isEmpty()) 0 else backlog + 1
            if (backlog > 30) {
                present(pendingCodec, pending.removeFirst(), render = false)
                backlog = 0
            }
        }
        // Keep ticking while pictures wait or one just went out (so the next
        // arrival in this refresh queues behind it).
        if (releasedThisVsync || pending.isNotEmpty() || hadRelease) requestVsyncLocked()
    }

    private fun startOutputThread(decoder: MediaCodec) {
        outputCodec = decoder
        Thread({
            val info = MediaCodec.BufferInfo()
            while (outputCodec === decoder) {
                try {
                    val outIndex = decoder.dequeueOutputBuffer(info, 20_000L)
                    when {
                        outIndex == MediaCodec.INFO_OUTPUT_FORMAT_CHANGED -> formatChanged(decoder)
                        outIndex >= 0 -> {
                            noteDecoded(decoder, info.presentationTimeUs)
                            val valid = codec === decoder && rejectedOutput !== decoder
                            val render = valid && !renderPaused
                            if (render && smooth) pace(decoder, outIndex) else {
                                decoder.releaseOutputBuffer(outIndex, render)
                                if (render) renderedOutput()
                                else if (valid) onOutput()
                            }
                        }
                    }
                } catch (_: Throwable) {
                    // Stopped or released by resetLocked: done. Otherwise a
                    // Transient surface error.
                    // keep going.
                    if (outputCodec !== decoder) break
                    try { Thread.sleep(2) } catch (_: InterruptedException) { break }
                }
            }
            // If this thread ever stops while its codec runs, input drains again.
            synchronized(lock) { if (outputCodec === decoder) outputCodec = null }
        }, "openremote-video-output").apply {
            priority = Thread.MAX_PRIORITY
            isDaemon = true
        }.start()
    }

    private fun formatChanged(decoder: MediaCodec) {
        val f = decoder.outputFormat
        synchronized(lock) {
            if (codec !== decoder) return
            val trueColor = trueColorRequest
            if (trueColor != null && !AndroidTrueColor.acceptsOutput(f)) {
                if (rejectedOutput !== decoder) {
                    rejectedOutput = decoder
                    onTrueColorUnavailable(trueColor)
                }
                return
            }
        }
        val w = if (f.containsKey("crop-left") && f.containsKey("crop-right")) {
            f.getInteger("crop-right") - f.getInteger("crop-left") + 1
        } else {
            f.getInteger(MediaFormat.KEY_WIDTH)
        }
        val h = if (f.containsKey("crop-top") && f.containsKey("crop-bottom")) {
            f.getInteger("crop-bottom") - f.getInteger("crop-top") + 1
        } else {
            f.getInteger(MediaFormat.KEY_HEIGHT)
        }
        if (w > 0 && h > 0 && (w != announcedW || h != announcedH)) {
            announcedW = w
            announcedH = h
            mainHandler.post {
                if (surfaceReady && trueColorRequest == null) producer.setSize(w, h)
            }
        }
    }

    // A format change can precede the first buffer by several seconds.
    // Do not retire a retained picture until a buffer was actually submitted.
    private var deliveredW = 0
    private var deliveredH = 0
    private fun renderedOutput() {
        val w = announcedW
        val h = announcedH
        if (w > 0 && h > 0 && (deliveredW != w || deliveredH != h)) {
            deliveredW = w
            deliveredH = h
            mainHandler.post { onVideoSize(w, h) }
        }
        onOutput()
    }

    private fun resetLocked() {
        synchronized(paceLock) { pending.clear(); pendingCodec = null }
        frameTimings.clear()
        receiveTimings.clear()
        receivePending = false
        frameListenerCodec = null
        val old = codec
        codec = null
        outputCodec = null
        rejectedOutput = null
        expectKeyframe = true
        if (old != null) {
            try { old.stop() } catch (_: Throwable) {}
            try { old.release() } catch (_: Throwable) {}
        }
    }

    fun release() {
        val threadToQuit: HandlerThread?
        val handlerToClear: Handler?
        synchronized(paceLock) {
            vsyncPosted = false
            handlerToClear = pacer
            pacer = null
            threadToQuit = pacerThread
            pacerThread = null
        }
        handlerToClear?.post {
            try { Choreographer.getInstance().removeFrameCallback(onVsync) } catch (_: Throwable) {}
        }
        threadToQuit?.quitSafely()
        synchronized(lock) {
            surfaceReady = false
            nativeReady = null
            nativeSurface = null
            stopRecoveryLocked()
            resetLocked()
            renderCallbackHandler = null
            renderCallbackThread?.quitSafely()
            renderCallbackThread = null
        }
        // VideoOutput.release() unregisters the Flutter texture and must run on @UiThread.
        mainHandler.post {
            try { producer.release() } catch (_: Throwable) {}
        }
    }

    companion object {
        private val regularCodecInfos: Array<MediaCodecInfo> by lazy {
            try {
                MediaCodecList(MediaCodecList.REGULAR_CODECS).codecInfos
            } catch (_: Throwable) {
                emptyArray()
            }
        }

        private val hevcHardwareSupported: Boolean by lazy {
            regularCodecInfos.any { info ->
                !info.isEncoder &&
                    info.supportedTypes.any { it.equals(MediaFormat.MIMETYPE_VIDEO_HEVC, ignoreCase = true) } &&
                    isHardware(info)
            }
        }

        private val cachedHdrHardwareDecoders: List<String> by lazy {
            if (Build.VERSION.SDK_INT < 34) return@lazy emptyList()
            val mime = MediaFormat.MIMETYPE_VIDEO_HEVC
            try {
                regularCodecInfos.mapNotNull { info ->
                    if (info.isEncoder || !info.isHardwareAccelerated ||
                        info.supportedTypes.none { it.equals(mime, ignoreCase = true) }) return@mapNotNull null
                    val capabilities = info.getCapabilitiesForType(mime)
                    info.name.takeIf {
                        capabilities.profileLevels.any { profile ->
                            profile.profile == MediaCodecInfo.CodecProfileLevel.HEVCProfileMain10HDR10
                        } && capabilities.videoCapabilities.isSizeSupported(1920, 1080)
                    }
                }
            } catch (_: Exception) {
                emptyList()
            }
        }

        private val cachedAv1HardwareDecoders: List<String> by lazy {
            if (Build.VERSION.SDK_INT < Build.VERSION_CODES.Q) return@lazy emptyList()
            val mime = MediaFormat.MIMETYPE_VIDEO_AV1
            try {
                regularCodecInfos.mapNotNull { info ->
                    if (info.isEncoder || !info.isHardwareAccelerated ||
                        info.supportedTypes.none { it.equals(mime, ignoreCase = true) }
                    ) return@mapNotNull null
                    val capabilities = info.getCapabilitiesForType(mime)
                    val main8 = capabilities.profileLevels.any {
                        it.profile == MediaCodecInfo.CodecProfileLevel.AV1ProfileMain8
                    }
                    info.name.takeIf { main8 && capabilities.videoCapabilities.isSizeSupported(1280, 720) }
                }
            } catch (_: Throwable) {
                emptyList()
            }
        }

        fun streamModes(rows: List<*>): List<Map<String, Int>> {
            val mime = MediaFormat.MIMETYPE_VIDEO_HEVC
            val caps = regularCodecInfos.mapNotNull { info ->
                runCatching {
                    if (info.isEncoder || !isHardware(info) ||
                        info.supportedTypes.none { it.equals(mime, true) }) null
                    else info.getCapabilitiesForType(mime).videoCapabilities
                }.getOrNull()
            }
            return rows.mapNotNull { raw ->
                val row = raw as? Map<*, *> ?: return@mapNotNull null
                val w = (row["width"] as? Number)?.toInt() ?: return@mapNotNull null
                val h = (row["height"] as? Number)?.toInt() ?: return@mapNotNull null
                val limit = (row["fps"] as? Number)?.toInt() ?: return@mapNotNull null
                val rate = listOf(240, 165, 144, 120, 90, 60, 45, 30, 15).firstOrNull { fps ->
                    fps <= limit && caps.any { runCatching { it.areSizeAndRateSupported(w, h, fps.toDouble()) }.getOrDefault(false) }
                } ?: return@mapNotNull null
                mapOf("width" to w, "height" to h, "fps" to rate)
            }
        }

        private fun canDecodeHevcHardware(): Boolean = hevcHardwareSupported

        fun canDecodeHevcSoftware(): Boolean = try {
            regularCodecInfos.any { info ->
                !info.isEncoder && isSoftware(info) &&
                    info.supportedTypes.any { it.equals(MediaFormat.MIMETYPE_VIDEO_HEVC, ignoreCase = true) }
            }
        } catch (_: Throwable) {
            false
        }

        fun codecsArgument(softwareDecode: Boolean = false): String {
            if (softwareDecode) {
                val list = buildList {
                    if (canDecodeHevcSoftware()) add("h265")
                    add("h264")
                }
                val joined = list.joinToString(",")
                return "$joined;soft=$joined"
            }
            return buildList {
                if (av1HardwareDecoders().isNotEmpty()) add("av1")
                if (canDecodeHevcHardware()) add("h265")
                add("h264")
            }.joinToString(",")
        }

        /** "codec:hardware" for what this device decodes in hardware. */
        fun decoders(): List<String> = buildList {
            if (canDecodeHevcHardware()) add("h265:hardware")
            if (regularCodecInfos.any { info ->
                    !info.isEncoder && isHardware(info) &&
                        info.supportedTypes.any { it.equals(MediaFormat.MIMETYPE_VIDEO_AVC, ignoreCase = true) }
                }) add("h264:hardware")
            if (av1HardwareDecoders().isNotEmpty()) add("av1:hardware")
        }

        fun hdrSupported(): Boolean = hdrHardwareDecoders().isNotEmpty()

        fun hdrDiagnostics(): Triple<List<String>, String, String> {
            if (Build.VERSION.SDK_INT < 34) {
                return Triple(emptyList(), "os_too_old", "Android 14 (API 34)+ required for HDR10 display output")
            }
            val decoders = hdrHardwareDecoders()
            return if (decoders.isNotEmpty()) {
                Triple(decoders, "ok", decoders.joinToString(", "))
            } else {
                Triple(emptyList(), "hw_decode_unsupported", "No hardware HEVC Main 10 HDR10 decoder found")
            }
        }

        private fun hdrHardwareDecoders(): List<String> = cachedHdrHardwareDecoders

        private fun av1HardwareDecoders(): List<String> = cachedAv1HardwareDecoders

        private fun isHardware(info: android.media.MediaCodecInfo): Boolean {
            return if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                info.isHardwareAccelerated
            } else {
                !info.name.startsWith("OMX.google.", ignoreCase = true) &&
                    !info.name.startsWith("c2.android.", ignoreCase = true)
            }
        }

        private fun isSoftware(info: android.media.MediaCodecInfo): Boolean {
            return if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                info.isSoftwareOnly || !info.isHardwareAccelerated
            } else {
                info.name.startsWith("OMX.google.", ignoreCase = true) ||
                    info.name.startsWith("c2.android.", ignoreCase = true)
            }
        }

        private fun findPreferredDecoder(mime: String, preferSoftware: Boolean = false): String? {
            return try {
                val matching = regularCodecInfos.filter { info ->
                    !info.isEncoder && info.supportedTypes.any { it.equals(mime, ignoreCase = true) }
                }
                if (preferSoftware) {
                    matching.firstOrNull { isSoftware(it) }?.name ?: matching.firstOrNull()?.name
                } else {
                    matching.firstOrNull { isHardware(it) }?.name ?: matching.firstOrNull()?.name
                }
            } catch (_: Throwable) {
                null
            }
        }

        private fun av1SequenceHeader(frame: ByteArray): ByteArray? {
            var offset = 8
            while (offset < frame.size) {
                val start = offset
                val header = frame[offset++].toInt() and 0xff
                if ((header and 0x83) != 2) return null
                if ((header and 4) != 0) offset++
                var length = 0
                var sized = false
                for (shift in 0 until 28 step 7) {
                    if (offset >= frame.size) return null
                    val part = frame[offset++].toInt() and 0xff
                    length = length or ((part and 0x7f) shl shift)
                    if ((part and 0x80) == 0) {
                        sized = true
                        break
                    }
                }
                if (!sized || length > frame.size - offset) return null
                offset += length
                if (((header ushr 3) and 15) == 1) return frame.copyOfRange(start, offset)
            }
            return null
        }

        private fun writeStartCode(out: ByteArrayOutputStream, nal: ByteArray) {
            out.write(0); out.write(0); out.write(0); out.write(1)
            out.write(nal)
        }

        private fun putAnnexB(buf: ByteBuffer, nal: ByteArray?): Int {
            if (nal == null || nal.isEmpty()) return 0
            buf.put(0); buf.put(0); buf.put(0); buf.put(1)
            buf.put(nal)
            return nal.size + 4
        }
    }
}

// Ranges borrow the access unit only during decode(). MediaCodec owns the
// bytes after put(), and parameter sets retained across frames use snapshot().
internal class AnnexBNal(private val data: ByteArray, private val start: Int, private val end: Int) {
    val size: Int get() = end - start
    operator fun get(index: Int): Byte = data[start + index]

    fun snapshot(): ByteArray = data.copyOfRange(start, end)

    fun matches(saved: ByteArray?): Boolean {
        if (saved == null || saved.size != size) return false
        for (i in saved.indices) if (saved[i] != data[start + i]) return false
        return true
    }

    fun writeTo(destination: ByteBuffer): Int {
        destination.put(0); destination.put(0); destination.put(0); destination.put(1)
        destination.put(data, start, size)
        return size + 4
    }
}

internal fun splitNalUnits(data: ByteArray): List<AnnexBNal> {
    val result = ArrayList<AnnexBNal>()
    var begin = -1
    var i = 0
    while (i + 2 < data.size) {
        if (data[i].toInt() == 0 && data[i + 1].toInt() == 0) {
            val startLen = when {
                data[i + 2].toInt() == 1 -> 3
                i + 3 < data.size && data[i + 2].toInt() == 0 && data[i + 3].toInt() == 1 -> 4
                else -> 0
            }
            if (startLen != 0) {
                if (begin >= 0 && i > begin) {
                    result.add(AnnexBNal(data, begin, i))
                }
                begin = i + startLen
                i += startLen
                continue
            }
        }
        i++
    }
    if (begin >= 0 && begin < data.size) {
        result.add(AnnexBNal(data, begin, data.size))
    }
    return result
}
