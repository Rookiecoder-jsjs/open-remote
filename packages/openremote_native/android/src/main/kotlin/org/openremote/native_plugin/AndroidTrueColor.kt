// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

package org.openremote.native_plugin

import android.graphics.SurfaceTexture
import android.media.MediaCodec
import android.media.MediaCodecInfo.CodecCapabilities
import android.media.MediaCodecList
import android.media.MediaFormat
import android.opengl.EGL14
import android.opengl.EGLConfig
import android.opengl.GLES11Ext
import android.opengl.GLES20
import android.os.Build
import android.os.Handler
import android.util.Base64
import android.util.Log
import android.view.Surface
import java.nio.ByteBuffer
import java.util.concurrent.CompletableFuture
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit

/** Android has no public HEVC Main 4:4:4 profile flag. Test the hardware output itself. */
internal object AndroidTrueColor {
    const val codec = "h265-444"
    data class ProbeResult(
        val decoders: List<String>,
        val reason: String,
        val detail: String,
    )
    private const val width = 640
    private const val height = 480
    private const val firstPictureOffset = 87  // The VPS, SPS and PPS precede the IDR.
    private const val mime = MediaFormat.MIMETYPE_VIDEO_HEVC
    // Single limited-range BT.709 HEVC 8-bit 4:4:4 IDR. Two patches have constant
    // luma and alternating chroma, first by column, then by row.
    private val pattern = "AAAAAUABDAH//wQIAAADAJ4IAAADAABalZgJAAAAAUIBAQQIAAADAJ4IAAADAABakACgQDwssrNJJlc1AgIBBAAAAwAEAAAD" +
        "AGQgAAAAAUQBwXKGDEIkAAABKAGvPuwIBRfPC8D/dC2MAXwJYNgAAAMAAAMAAAMAAAMAAAMAAAMAAAMAAAMBtupEgwVH/Uqd" +
        "Z7PNUBOyRP5ozGdnZ0K98SXMseMdh5WF4LBKBc09SafNK+bi5Vt+gF7Bsk6OsuLzLJ7R/I3iEndrsNOe98Xz8BvRblj1Mphy" +
        "w4uitE8axdw4f0Dt+BN+DLYAT19IRngLrwXBgKWFyL3sdOTfBNqXA2qU9mDxrb/5sycmHvguwG75mLwC2Vz//ThcL22sVMpd" +
        "NV70hmZVYI0VXHDSNlbSAMhpGGEDI56KxmfzVhP4xBmkHxeq4Haoz1RGCqE94XsaQedlhZ8sXfdrglS0PeklGdgiLYLst6h1" +
        "35ARGAwIsvCcLpjAAAogsXbgAAADABI0ZHSkSgiPui14Se1Z/8kGYtVnlrneWEnTgh167doNmRMjzgZzcvWXjbTBVLBSQ67I" +
        "wCZjQAAAAwAQgAAAAwAAAwAAAwAAAwAAAwAAAwADhg=="
    private val available by lazy {
        CompletableFuture.supplyAsync {
            if (Build.VERSION.SDK_INT < 29) {
                return@supplyAsync ProbeResult(
                    emptyList(),
                    "os_too_old",
                    "Android 10 (API 29)+ required for HEVC 4:4:4 probe",
                )
            }
            val deadline = System.nanoTime() + TimeUnit.MILLISECONDS.toNanos(1400)
            val candidates = MediaCodecList(MediaCodecList.REGULAR_CODECS).codecInfos.asSequence()
                .filter { !it.isEncoder && !it.isAlias && it.isHardwareAccelerated }
                .filter { it.supportedTypes.any { type -> type.equals(mime, ignoreCase = true) } }
                .toList()
            if (candidates.isEmpty()) {
                return@supplyAsync ProbeResult(emptyList(), "hw_decode_unsupported", "No hardware HEVC decoder found")
            }
            val passed = mutableListOf<String>()
            var lastReason = "probe_failed"
            var lastDetail = "No hardware decoder accepted HEVC 4:4:4"
            for (info in candidates) {
                if (System.nanoTime() >= deadline) {
                    if (passed.isEmpty()) {
                        lastReason = "probe_timeout"
                        lastDetail = "Probe deadline exceeded before testing ${info.name}"
                    }
                    break
                }
                val (ok, reason, detail) = probe(info.name, deadline)
                if (ok) {
                    passed.add(info.name)
                } else {
                    lastReason = reason
                    lastDetail = detail
                }
            }
            if (passed.isNotEmpty()) {
                ProbeResult(passed, "ok", passed.joinToString(", "))
            } else {
                ProbeResult(emptyList(), lastReason, lastDetail)
            }
        }
    }

    /** Run the check once per app process, off the main thread. */
    fun prepare() {
        available
    }

    fun whenReady(handler: Handler, complete: (List<String>) -> Unit) {
        whenReadyResult(handler) { result -> complete(result.decoders) }
    }

    fun whenReadyResult(handler: Handler, complete: (ProbeResult) -> Unit) {
        // Both callbacks run on the same Handler, even when the probe is cached.
        var waiting = true
        val fallback = Runnable {
            waiting = false
            complete(ProbeResult(emptyList(), "probe_timeout", "HEVC 4:4:4 probe exceeded 1800ms"))
        }
        handler.postDelayed(fallback, 1800)
        available.whenComplete { result, _ ->
            handler.post {
                if (waiting) {
                    waiting = false
                    handler.removeCallbacks(fallback)
                    complete(result ?: ProbeResult(emptyList(), "probe_failed", "HEVC 4:4:4 probe failed"))
                }
            }
        }
    }

    // The opaque surface format is normal. Reject drivers that explicitly
    // announce subsampled output, including after an in-stream size change.
    fun acceptsOutput(format: MediaFormat): Boolean {
        if (!format.containsKey(MediaFormat.KEY_COLOR_FORMAT)) return true
        return when (format.getInteger(MediaFormat.KEY_COLOR_FORMAT)) {
            CodecCapabilities.COLOR_FormatYUV420Planar,
            CodecCapabilities.COLOR_FormatYUV420PackedPlanar,
            CodecCapabilities.COLOR_FormatYUV420SemiPlanar,
            CodecCapabilities.COLOR_FormatYUV420PackedSemiPlanar,
            CodecCapabilities.COLOR_FormatYUV420Flexible,
            CodecCapabilities.COLOR_FormatYUVP010,
            CodecCapabilities.COLOR_QCOM_FormatYUV420SemiPlanar,
            CodecCapabilities.COLOR_TI_FormatYUV420PackedSemiPlanar,
            CodecCapabilities.COLOR_FormatYUV422Planar,
            CodecCapabilities.COLOR_FormatYUV422PackedPlanar,
            CodecCapabilities.COLOR_FormatYUV422SemiPlanar,
            CodecCapabilities.COLOR_FormatYUV422PackedSemiPlanar,
            CodecCapabilities.COLOR_FormatYUV422Flexible -> false
            else -> true
        }
    }

    private fun probe(name: String, deadline: Long): Triple<Boolean, String, String> {
        return try {
            ProbeSurface().use { output ->
                val data = Base64.decode(pattern, Base64.DEFAULT)
                val format = MediaFormat.createVideoFormat(mime, width, height)
                format.setByteBuffer("csd-0", ByteBuffer.wrap(data, 0, firstPictureOffset))
                val decoder = MediaCodec.createByCodecName(name)
                try {
                    check(decoder.codecInfo.isHardwareAccelerated)
                    decoder.configure(format, output.surface, null, 0)
                    decoder.start()
                    val index = decoder.dequeueInputBuffer(100_000)
                    if (index < 0) return Triple(false, "probe_failed", "$name: no input buffer")
                    checkNotNull(decoder.getInputBuffer(index)).put(data)
                    decoder.queueInputBuffer(index, 0, data.size, 1000,
                        MediaCodec.BUFFER_FLAG_KEY_FRAME or MediaCodec.BUFFER_FLAG_END_OF_STREAM)
                    val info = MediaCodec.BufferInfo()
                    val expires = minOf(deadline, System.nanoTime() + TimeUnit.MILLISECONDS.toNanos(400))
                    while (System.nanoTime() < expires) {
                        val frame = decoder.dequeueOutputBuffer(info, 10_000)
                        if (frame == MediaCodec.INFO_OUTPUT_FORMAT_CHANGED &&
                            !acceptsOutput(decoder.outputFormat)) {
                            return Triple(false, "probe_chroma_subsampled", "$name: subsampled output format")
                        }
                        if (frame < 0) continue
                        decoder.releaseOutputBuffer(frame, info.size != 0)
                        if (info.size != 0) {
                            val (fullChroma, detail) = output.checkFullChroma(name)
                            return if (fullChroma) {
                                Triple(true, "ok", detail)
                            } else {
                                Triple(false, "probe_chroma_subsampled", detail)
                            }
                        }
                        if (info.flags and MediaCodec.BUFFER_FLAG_END_OF_STREAM != 0) break
                    }
                    Triple(false, "probe_timeout", "$name: no decoded frame in 400ms")
                } finally {
                    decoder.release()
                }
            }
        } catch (e: Exception) {
            Log.d("OpenRemote", "HEVC 4:4:4 probe rejected ${name}: ${e.javaClass.simpleName}")
            Triple(false, "hw_decode_unsupported", "$name: ${e.javaClass.simpleName}")
        }
    }

    // Same SurfaceTexture consumer as the live Flutter texture. The probe
    // reads 16 pixels once. Live video goes directly from MediaCodec to Flutter.
    private class ProbeSurface : AutoCloseable {
        private val display = EGL14.eglGetDisplay(EGL14.EGL_DEFAULT_DISPLAY)
        private var context = EGL14.EGL_NO_CONTEXT
        private var target = EGL14.EGL_NO_SURFACE
        private var texture: SurfaceTexture? = null
        private val ready = CountDownLatch(1)
        lateinit var surface: Surface
            private set

        init {
            try {
                val version = IntArray(2)
                check(EGL14.eglInitialize(display, version, 0, version, 1))
                val attributes = intArrayOf(
                    EGL14.EGL_RED_SIZE, 8, EGL14.EGL_GREEN_SIZE, 8, EGL14.EGL_BLUE_SIZE, 8,
                    EGL14.EGL_RENDERABLE_TYPE, EGL14.EGL_OPENGL_ES2_BIT,
                    EGL14.EGL_SURFACE_TYPE, EGL14.EGL_PBUFFER_BIT, EGL14.EGL_NONE,
                )
                val configs = arrayOfNulls<EGLConfig>(1)
                val count = IntArray(1)
                check(EGL14.eglChooseConfig(display, attributes, 0, configs, 0, 1, count, 0) && count[0] > 0)
                val config = configs[0]
                context = EGL14.eglCreateContext(display, config, EGL14.EGL_NO_CONTEXT,
                    intArrayOf(EGL14.EGL_CONTEXT_CLIENT_VERSION, 2, EGL14.EGL_NONE), 0)
                target = EGL14.eglCreatePbufferSurface(display, config,
                    intArrayOf(EGL14.EGL_WIDTH, width, EGL14.EGL_HEIGHT, height, EGL14.EGL_NONE), 0)
                check(EGL14.eglMakeCurrent(display, target, target, context))
                val names = IntArray(1)
                GLES20.glGenTextures(1, names, 0)
                GLES20.glBindTexture(GLES11Ext.GL_TEXTURE_EXTERNAL_OES, names[0])
                GLES20.glTexParameteri(GLES11Ext.GL_TEXTURE_EXTERNAL_OES, GLES20.GL_TEXTURE_MIN_FILTER, GLES20.GL_NEAREST)
                GLES20.glTexParameteri(GLES11Ext.GL_TEXTURE_EXTERNAL_OES, GLES20.GL_TEXTURE_MAG_FILTER, GLES20.GL_NEAREST)
                GLES20.glTexParameteri(GLES11Ext.GL_TEXTURE_EXTERNAL_OES, GLES20.GL_TEXTURE_WRAP_S, GLES20.GL_CLAMP_TO_EDGE)
                GLES20.glTexParameteri(GLES11Ext.GL_TEXTURE_EXTERNAL_OES, GLES20.GL_TEXTURE_WRAP_T, GLES20.GL_CLAMP_TO_EDGE)
                val input = SurfaceTexture(names[0]).apply {
                    setDefaultBufferSize(width, height)
                    setOnFrameAvailableListener({ ready.countDown() }, Handler(android.os.Looper.getMainLooper()))
                }
                texture = input
                surface = Surface(input)
            } catch (e: Exception) {
                close()
                throw e
            }
        }

        fun checkFullChroma(name: String): Pair<Boolean, String> {
            if (!ready.await(100, TimeUnit.MILLISECONDS)) return false to "$name: surface frame timeout"
            val source = checkNotNull(texture)
            source.updateTexImage()
            val matrix = FloatArray(16)
            source.getTransformMatrix(matrix)
            val quad = ByteBuffer.allocateDirect(8 * 4).order(java.nio.ByteOrder.nativeOrder()).asFloatBuffer()
            quad.put(floatArrayOf(-1f, -1f, 1f, -1f, -1f, 1f, 1f, 1f)).position(0)
            val program = GLES20.glCreateProgram()
            GLES20.glAttachShader(program, shader(GLES20.GL_VERTEX_SHADER, """
                attribute vec2 p;
                uniform mat4 transform;
                varying vec2 uv;
                void main() {
                    gl_Position = vec4(p, 0.0, 1.0);
                    uv = (transform * vec4(p * 0.5 + 0.5, 0.0, 1.0)).xy;
                }
            """.trimIndent()))
            GLES20.glAttachShader(program, shader(GLES20.GL_FRAGMENT_SHADER, """
                #extension GL_OES_EGL_image_external : require
                precision mediump float;
                uniform samplerExternalOES picture;
                varying vec2 uv;
                void main() { gl_FragColor = texture2D(picture, uv); }
            """.trimIndent()))
            GLES20.glLinkProgram(program)
            val linked = IntArray(1)
            GLES20.glGetProgramiv(program, GLES20.GL_LINK_STATUS, linked, 0)
            check(linked[0] == GLES20.GL_TRUE)
            GLES20.glUseProgram(program)
            GLES20.glUniformMatrix4fv(GLES20.glGetUniformLocation(program, "transform"), 1, false, matrix, 0)
            val position = GLES20.glGetAttribLocation(program, "p")
            GLES20.glVertexAttribPointer(position, 2, GLES20.GL_FLOAT, false, 0, quad)
            GLES20.glEnableVertexAttribArray(position)
            GLES20.glViewport(0, 0, width, height)
            GLES20.glDrawArrays(GLES20.GL_TRIANGLE_STRIP, 0, 4)
            val horizontal = chromaContrast(40, 234, 8, 1)
            val vertical = chromaContrast(120, 234, 1, 8)
            // The software reference is above 250 on both axes for 4:4:4 and
            // below 1 for 4:2:0. Also reject 4:2:2 and renderer errors.
            Log.d("OpenRemote", "HEVC 4:4:4 surface chroma contrast: x=$horizontal y=$vertical")
            val ok = GLES20.glGetError() == GLES20.GL_NO_ERROR && horizontal >= 100 && vertical >= 100
            return ok to "$name (contrast x=$horizontal, y=$vertical)"
        }

        private fun chromaContrast(x: Int, y: Int, w: Int, h: Int): Int {
            val pixels = ByteBuffer.allocateDirect(32)
            GLES20.glReadPixels(x, y, w, h, GLES20.GL_RGBA, GLES20.GL_UNSIGNED_BYTE, pixels)
            val chroma = IntArray(8) { (pixels[it * 4].toInt() and 255) - (pixels[it * 4 + 2].toInt() and 255) }
            return kotlin.math.abs((0 until 8 step 2).sumOf { chroma[it] - chroma[it + 1] }) / 4
        }

        private fun shader(type: Int, text: String): Int {
            val id = GLES20.glCreateShader(type)
            GLES20.glShaderSource(id, text)
            GLES20.glCompileShader(id)
            val compiled = IntArray(1)
            GLES20.glGetShaderiv(id, GLES20.GL_COMPILE_STATUS, compiled, 0)
            check(compiled[0] == GLES20.GL_TRUE)
            return id
        }

        override fun close() {
            if (::surface.isInitialized) surface.release()
            texture?.release()
            if (display != EGL14.EGL_NO_DISPLAY) {
                EGL14.eglMakeCurrent(display, EGL14.EGL_NO_SURFACE, EGL14.EGL_NO_SURFACE, EGL14.EGL_NO_CONTEXT)
                if (target != EGL14.EGL_NO_SURFACE) EGL14.eglDestroySurface(display, target)
                if (context != EGL14.EGL_NO_CONTEXT) EGL14.eglDestroyContext(display, context)
                EGL14.eglTerminate(display)
                EGL14.eglReleaseThread()
            }
        }
    }
}
