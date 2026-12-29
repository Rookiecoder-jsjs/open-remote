// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

package org.openremote.native_plugin

import android.os.Handler
import android.os.Looper
import android.view.Choreographer

/**
 * Measures the real panel VSync refresh rate via [Choreographer] while video
 * frames are arriving. Automatically pauses after 1.5 s without frame activity
 * so static desktops allow LTPO/ADFR displays to idle cleanly.
 */
internal class LiveRefreshMonitor(
    private val mainHandler: Handler = Handler(Looper.getMainLooper()),
) {
    private val lock = Any()
    private var hzSum = 0.0
    private var hzCount = 0
    private var stopped = false
    private var running = false
    private var lastActivityNs = 0L
    private var lastFrameTimeNs = 0L

    private val callback = object : Choreographer.FrameCallback {
        override fun doFrame(frameTimeNanos: Long) {
            val keepGoing = synchronized(lock) {
                if (stopped) {
                    running = false
                    lastFrameTimeNs = 0L
                    return@synchronized false
                }
                val prev = lastFrameTimeNs
                lastFrameTimeNs = frameTimeNanos
                if (prev > 0L) {
                    val dtNs = frameTimeNanos - prev
                    if (dtNs in 2_000_000L..250_000_000L) {
                        hzSum += 1e9 / dtNs.toDouble()
                        hzCount++
                    }
                }
                val active = System.nanoTime() - lastActivityNs <= 1_500_000_000L
                if (!active) {
                    running = false
                    lastFrameTimeNs = 0L
                }
                active
            }
            if (keepGoing) {
                Choreographer.getInstance().postFrameCallback(this)
            }
        }
    }

    fun noteFrame(nowNs: Long = System.nanoTime()) {
        val shouldStart = synchronized(lock) {
            if (stopped) return
            lastActivityNs = nowNs
            if (running) {
                false
            } else {
                running = true
                lastFrameTimeNs = 0L
                true
            }
        }
        if (shouldStart) {
            mainHandler.post {
                val active = synchronized(lock) { !stopped && running }
                if (active) Choreographer.getInstance().postFrameCallback(callback)
            }
        }
    }

    fun takeAverageHz(): Double? = synchronized(lock) {
        if (hzCount <= 0) return null
        val avg = hzSum / hzCount
        hzSum = 0.0
        hzCount = 0
        avg
    }

    fun stop() {
        synchronized(lock) {
            stopped = true
            running = false
            lastFrameTimeNs = 0L
            hzSum = 0.0
            hzCount = 0
        }
        mainHandler.post {
            runCatching { Choreographer.getInstance().removeFrameCallback(callback) }
        }
    }
}
