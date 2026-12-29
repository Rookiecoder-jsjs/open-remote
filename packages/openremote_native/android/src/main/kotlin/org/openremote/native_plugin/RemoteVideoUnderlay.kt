// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

package org.openremote.native_plugin

import android.app.Activity
import android.content.Context
import android.graphics.Color
import android.graphics.PixelFormat
import android.graphics.drawable.ColorDrawable
import android.graphics.drawable.Drawable
import android.hardware.display.DisplayManager
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.util.Log
import android.view.Display
import android.view.SurfaceHolder
import android.view.SurfaceView
import android.view.View
import android.view.ViewGroup
import android.widget.FrameLayout

/**
 * Activity-level underlay [SurfaceView] placed behind the translucent
 * `FlutterSurfaceView` so Flutter never drops into Hybrid Composition
 * (`FlutterImageView`). Unifies SDR, HEVC 4:4:4, and HDR10 rendering directly
 * through SurfaceFlinger while keeping UI animations, native blur, and S8
 * refresh-rate voting active across all color modes.
 */
internal class RemoteVideoUnderlay(
    private val onSurfaceReady: () -> Unit,
) : SurfaceHolder.Callback, DisplayManager.DisplayListener {

    private data class Bounds(
        val left: Int,
        val top: Int,
        val width: Int,
        val height: Int,
        val clipLeft: Int,
        val clipTop: Int,
        val clipWidth: Int,
        val clipHeight: Int,
    )

    private var activity: Activity? = null
    private var container: FrameLayout? = null
    private var surfaceView: SurfaceView? = null
    private var savedWindowBackground: Drawable? = null
    private var windowMadeTransparent = false
    private var surfaceAvailable = false
    private var activeSession: RemoteViewerSession? = null
    private var activeGeneration = 0L
    private var attachedGeneration = -1L
    private var lastBounds: Bounds? = null
    private var displayManager: DisplayManager? = null
    private var listeningDisplays = false

    val displayHeadroom: Float
        get() = if (Build.VERSION.SDK_INT >= 34) {
            surfaceView?.display?.hdrSdrRatio ?: 1f
        } else {
            1f
        }

    val currentDisplay: Display?
        get() = surfaceView?.display

    fun setActivity(next: Activity?) {
        if (activity === next) return
        val previousSession = activeSession
        val previousGen = activeGeneration
        val previousBounds = lastBounds
        teardownViews(lost = next == null)
        activity = next
        if (next != null && previousSession != null && previousBounds != null) {
            attach(
                session = previousSession,
                generation = previousGen,
                left = previousBounds.left,
                top = previousBounds.top,
                width = previousBounds.width,
                height = previousBounds.height,
                clipLeft = previousBounds.clipLeft,
                clipTop = previousBounds.clipTop,
                clipWidth = previousBounds.clipWidth,
                clipHeight = previousBounds.clipHeight,
            )
        }
    }

    fun attach(
        session: RemoteViewerSession,
        generation: Long,
        left: Int,
        top: Int,
        width: Int,
        height: Int,
        clipLeft: Int,
        clipTop: Int,
        clipWidth: Int,
        clipHeight: Int,
    ) {
        val currentActivity = activity ?: return
        if (width <= 0 || height <= 0 || clipWidth <= 0 || clipHeight <= 0) return
        val sessionChanged = activeSession !== session
        if (sessionChanged) {
            activeSession?.detachUnderlay(this, lost = false)
            attachedGeneration = -1L
        }
        activeSession = session
        activeGeneration = generation
        val bounds = Bounds(left, top, width, height, clipLeft, clipTop, clipWidth, clipHeight)
        ensureViews(currentActivity)
        applyBounds(bounds)
        val view = surfaceView ?: return
        if (surfaceAvailable && view.holder.surface.isValid && (sessionChanged || attachedGeneration != generation)) {
            attachedGeneration = generation
            onSurfaceReady()
            session.attachUnderlay(this, generation, view.holder.surface, onReady = onSurfaceReady)
        }
    }

    fun detach(session: RemoteViewerSession) {
        if (activeSession !== session) return
        activeSession = null
        activeGeneration = 0L
        attachedGeneration = -1L
        lastBounds = null
        session.detachUnderlay(this, lost = false)
        // Hiding the container tears down the underlay Surface so no extra
        // SurfaceFlinger layer remains when no session uses the underlay.
        container?.visibility = View.GONE
        surfaceView?.visibility = View.GONE
        restoreWindowBackground()
    }

    fun dispose() {
        val session = activeSession
        activeSession = null
        activeGeneration = 0L
        attachedGeneration = -1L
        lastBounds = null
        session?.detachUnderlay(this, lost = false)
        teardownViews(lost = false)
        activity = null
    }

    private fun ensureViews(currentActivity: Activity) {
        makeWindowTransparent(currentActivity)
        if (container != null && surfaceView != null) {
            if (container?.visibility != View.VISIBLE) container?.visibility = View.VISIBLE
            if (surfaceView?.visibility != View.VISIBLE) surfaceView?.visibility = View.VISIBLE
            return
        }
        val root = currentActivity.findViewById<ViewGroup>(android.R.id.content) ?: return
        val host = FrameLayout(currentActivity).apply {
            isClickable = false
            isFocusable = false
            clipChildren = true
            clipToPadding = true
            setBackgroundColor(Color.TRANSPARENT)
            importantForAccessibility = View.IMPORTANT_FOR_ACCESSIBILITY_NO_HIDE_DESCENDANTS
        }
        val view = SurfaceView(currentActivity).apply {
            isClickable = false
            isFocusable = false
            setZOrderOnTop(false)
            setZOrderMediaOverlay(false)
            importantForAccessibility = View.IMPORTANT_FOR_ACCESSIBILITY_NO_HIDE_DESCENDANTS
        }
        view.holder.addCallback(this)
        host.addView(view, FrameLayout.LayoutParams(1, 1))
        // Add after FlutterView so SurfaceView punches its transparent hole in
        // DecorView last, while setZOrderOnTop(false) keeps its SurfaceFlinger
        // layer behind the translucent FlutterSurfaceView (setZOrderOnTop(true)).
        root.addView(host, FrameLayout.LayoutParams(1, 1))
        container = host
        surfaceView = view
        registerDisplayListener(currentActivity)
    }

    private fun registerDisplayListener(currentActivity: Activity) {
        if (listeningDisplays || Build.VERSION.SDK_INT < 34) return
        val dm = currentActivity.getSystemService(DisplayManager::class.java) ?: return
        displayManager = dm
        dm.registerDisplayListener(this, Handler(Looper.getMainLooper()))
        listeningDisplays = true
    }

    private fun unregisterDisplayListener() {
        if (!listeningDisplays) return
        displayManager?.unregisterDisplayListener(this)
        displayManager = null
        listeningDisplays = false
    }

    private fun makeWindowTransparent(currentActivity: Activity) {
        if (windowMadeTransparent) return
        val window = currentActivity.window ?: return
        savedWindowBackground = window.decorView.background
        // Clear NormalTheme's opaque windowBackground (#141518 / #F2F4F7) so
        // DecorView (Z=0) never covers the underlay SurfaceView (Z=-2) behind
        // FlutterSurfaceView (Z=+1).
        window.setBackgroundDrawable(ColorDrawable(Color.TRANSPARENT))
        window.setFormat(PixelFormat.TRANSLUCENT)
        windowMadeTransparent = true
    }

    private fun restoreWindowBackground() {
        if (!windowMadeTransparent) return
        val window = activity?.window
        if (window != null) {
            window.setBackgroundDrawable(savedWindowBackground)
        }
        savedWindowBackground = null
        windowMadeTransparent = false
    }

    private fun applyBounds(bounds: Bounds) {
        if (bounds == lastBounds) return
        val host = container ?: return
        val view = surfaceView ?: return
        lastBounds = bounds
        val hostLp = (host.layoutParams as? FrameLayout.LayoutParams) ?: FrameLayout.LayoutParams(bounds.clipWidth, bounds.clipHeight)
        hostLp.width = bounds.clipWidth
        hostLp.height = bounds.clipHeight
        hostLp.leftMargin = bounds.clipLeft
        hostLp.topMargin = bounds.clipTop
        host.layoutParams = hostLp

        val relLeft = bounds.left - bounds.clipLeft
        val relTop = bounds.top - bounds.clipTop
        val viewLp = (view.layoutParams as? FrameLayout.LayoutParams) ?: FrameLayout.LayoutParams(bounds.width, bounds.height)
        viewLp.width = bounds.width
        viewLp.height = bounds.height
        viewLp.leftMargin = relLeft
        viewLp.topMargin = relTop
        view.layoutParams = viewLp
    }

    private fun teardownViews(lost: Boolean) {
        unregisterDisplayListener()
        val view = surfaceView
        val host = container
        surfaceAvailable = false
        attachedGeneration = -1L
        surfaceView = null
        container = null
        lastBounds = null
        if (view != null) {
            view.holder.removeCallback(this)
        }
        if (lost) {
            activeSession?.detachUnderlay(this, lost = true)
        }
        if (host != null) {
            (host.parent as? ViewGroup)?.removeView(host)
        }
        restoreWindowBackground()
    }

    override fun surfaceCreated(holder: SurfaceHolder) {
        surfaceAvailable = true
        val session = activeSession ?: return
        val gen = activeGeneration
        if (!holder.surface.isValid) return
        attachedGeneration = gen
        // Vote S8 refresh rate on the newly created video SurfaceView so OPPO
        // ADFR / LTPO honors the session's target frame rate (e.g. 120 Hz).
        onSurfaceReady()
        Log.i("OpenRemote", "native-video underlay surfaceCreated gen=$gen")
        session.attachUnderlay(this, gen, holder.surface, onReady = onSurfaceReady)
    }

    override fun surfaceChanged(holder: SurfaceHolder, format: Int, width: Int, height: Int) {
        if (activeSession != null && holder.surface.isValid) {
            onSurfaceReady()
        }
    }

    override fun surfaceDestroyed(holder: SurfaceHolder) {
        surfaceAvailable = false
        attachedGeneration = -1L
        activeSession?.detachUnderlay(this, lost = true)
    }

    override fun onDisplayAdded(displayId: Int) {}

    override fun onDisplayRemoved(displayId: Int) {
        activeSession?.onUnderlayDisplayChanged(supportsDisplayHdr10(surfaceView?.display))
    }

    override fun onDisplayChanged(displayId: Int) {
        activeSession?.onUnderlayDisplayChanged(supportsDisplayHdr10(surfaceView?.display))
    }

    companion object {
        fun supportsDisplayHdr10(display: Display?): Boolean =
            if (Build.VERSION.SDK_INT >= 34) {
                display?.hdrCapabilities?.supportedHdrTypes?.contains(Display.HdrCapabilities.HDR_TYPE_HDR10) == true
            } else {
                false
            }

        fun hasHdr10Display(context: Context): Boolean =
            Build.VERSION.SDK_INT >= 34 &&
                context.getSystemService(DisplayManager::class.java)?.displays?.any(::supportsDisplayHdr10) == true
    }
}
