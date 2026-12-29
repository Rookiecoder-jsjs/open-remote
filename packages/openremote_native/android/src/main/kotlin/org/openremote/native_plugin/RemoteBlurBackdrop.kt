// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

package org.openremote.native_plugin

import android.app.Activity
import android.app.Dialog
import android.graphics.Color
import android.graphics.PixelFormat
import android.graphics.drawable.GradientDrawable
import android.os.Build
import android.util.Log
import android.view.Gravity
import android.view.View
import android.view.Window
import android.view.WindowManager
import kotlin.math.ceil
import kotlin.math.roundToInt

/**
 * Manages non-touchable Android 12+ (API 31+) [TYPE_APPLICATION_MEDIA] blur
 * windows positioned directly between [RemoteVideoUnderlay] (SurfaceView, Z=-2)
 * and the translucent [FlutterSurfaceView] (Z=+1).
 *
 * Uses SurfaceFlinger's native GPU background blur (`Window.setBackgroundBlurRadius`)
 * so floating panels (side panel, bottom sheet, dock, capsules) blur the
 * underlying hardware video directly in real time with zero PixelCopy readback,
 * zero resolution loss, and zero color shift.
 */
internal class RemoteBlurBackdrop {

    private data class PanelSpec(
        val x: Int,
        val y: Int,
        val width: Int,
        val height: Int,
        val radius: Float,
        val blurPx: Int,
    )

    private class BackdropSlot(
        val dialog: Dialog,
        val background: GradientDrawable,
        var last: PanelSpec? = null,
    )

    private var activity: Activity? = null
    private val slots = ArrayList<BackdropSlot>()
    private var pendingPanels: List<Map<*, *>>? = null
    private var preferredModeId: Int = 0
    private var preferredRefreshRate: Float = 0f

    fun setActivity(next: Activity?) {
        if (activity === next) return
        clear()
        activity = next
        pendingPanels = null
    }

    /**
     * Keeps every TYPE_APPLICATION_MEDIA blur window voting for the same display
     * mode / refresh rate as MainActivity so OEM LTPO/VRR schedulers (e.g. OPPO
     * ColorOS ADFR) do not drop the display from 120 Hz to 60/90 Hz when untouched.
     */
    fun setRefreshRate(modeId: Int, rate: Float) {
        if (preferredModeId == modeId && preferredRefreshRate == rate) return
        preferredModeId = modeId
        preferredRefreshRate = rate
        for (slot in slots) {
            applyRefreshRate(slot.dialog.window)
        }
    }

    private fun applyRefreshRate(win: Window?) {
        if (win == null) return
        runCatching {
            val attrs = win.attributes
            if (attrs.preferredDisplayModeId != preferredModeId ||
                attrs.preferredRefreshRate != preferredRefreshRate
            ) {
                attrs.preferredDisplayModeId = preferredModeId
                attrs.preferredRefreshRate = preferredRefreshRate
                win.attributes = attrs
            }
            if (Build.VERSION.SDK_INT >= 35) {
                win.decorView.setRequestedFrameRate(
                    if (preferredRefreshRate > 0f) preferredRefreshRate
                    else View.REQUESTED_FRAME_RATE_CATEGORY_DEFAULT,
                )
            }
        }
    }

    fun isSupported(): Boolean {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.S) return false
        val act = activity ?: return false
        return runCatching { act.windowManager.isCrossWindowBlurEnabled }.getOrDefault(false)
    }

    fun setPanels(rawPanels: List<Map<*, *>>) {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.S) {
            clear()
            return
        }
        val act = activity
        if (act == null || act.isFinishing || act.isDestroyed) {
            clear()
            return
        }
        if (rawPanels.isEmpty()) {
            pendingPanels = null
            clear()
            return
        }
        val decor = act.window?.decorView
        val token = decor?.windowToken
        if (token == null) {
            pendingPanels = rawPanels
            decor?.post {
                val queued = pendingPanels ?: return@post
                pendingPanels = null
                setPanels(queued)
            }
            return
        }
        pendingPanels = null
        if (!isSupported()) {
            clear()
            return
        }

        val density = act.resources.displayMetrics.density
        val origin = IntArray(2)
        decor.getLocationOnScreen(origin)
        val specs = ArrayList<PanelSpec>(rawPanels.size)
        for (raw in rawPanels) {
            val x = ((raw["x"] as? Number)?.toDouble() ?: continue) * density
            val y = ((raw["y"] as? Number)?.toDouble() ?: continue) * density
            val w = ((raw["width"] as? Number)?.toDouble() ?: continue) * density
            val h = ((raw["height"] as? Number)?.toDouble() ?: continue) * density
            val r = ((raw["radius"] as? Number)?.toDouble() ?: 0.0) * density
            val rTL = (((raw["radiusTL"] as? Number)?.toDouble())?.times(density) ?: r).toFloat().coerceAtLeast(0f)
            val rTR = (((raw["radiusTR"] as? Number)?.toDouble())?.times(density) ?: r).toFloat().coerceAtLeast(0f)
            val rBR = (((raw["radiusBR"] as? Number)?.toDouble())?.times(density) ?: r).toFloat().coerceAtLeast(0f)
            val rBL = (((raw["radiusBL"] as? Number)?.toDouble())?.times(density) ?: r).toFloat().coerceAtLeast(0f)
            val opacity = ((raw["opacity"] as? Number)?.toDouble() ?: 1.0).coerceIn(0.0, 1.0)
            // Round shared edges identically, including at fractional density.
            val left = x.roundToInt()
            val top = y.roundToInt()
            val wi = (x + w).roundToInt() - left
            val hi = (y + h).roundToInt() - top
            // Android's backgroundBlurRadius is a Kawase blur radius in px
            // (~2.5-3x Gaussian sigma); 32dp * density matches Flutter's sigma=20.
            val blurPx = (32.0 * density * opacity).roundToInt().coerceIn(0, 150)
            if (wi <= 1 || hi <= 1 || blurPx <= 0) continue
            // DecorView.updateBackgroundBlurCorners only accepts a round-rect
            // outline. GradientDrawable.cornerRadii yields a path, even for four
            // identical numbers, so the system silently uses a square blur.
            val radius = maxOf(rTL, rTR, rBR, rBL).coerceAtMost(minOf(wi, hi) * 0.5f)
            val panel = PanelSpec(
                x = origin[0] + left,
                y = origin[1] + top,
                width = wi,
                height = hi,
                radius = radius,
                blurPx = blurPx,
            )
            specs.add(panel)
            if (radius == 0f) continue

            // The phone rail and bottom sheet have one flat edge. Fill just
            // that edge inside the panel, never extending into the next view.
            val edge = ceil(radius).toInt()
            val flat = when {
                rTR == 0f && rBR == 0f -> panel.copy(x = panel.x + wi - edge, width = edge, radius = 0f)
                rBL == 0f && rBR == 0f -> panel.copy(y = panel.y + hi - edge, height = edge, radius = 0f)
                rTL == 0f && rBL == 0f -> panel.copy(width = edge, radius = 0f)
                rTL == 0f && rTR == 0f -> panel.copy(height = edge, radius = 0f)
                else -> null
            }
            if (flat != null) specs.add(flat)
        }

        while (slots.size > specs.size) {
            dismissSlot(slots.removeAt(slots.lastIndex))
        }
        for (i in specs.indices) {
            val spec = specs[i]
            val slot = if (i < slots.size) {
                slots[i]
            } else {
                createSlot(act, token, spec)?.also { slots.add(it) } ?: continue
            }
            applySpec(slot, spec, token)
        }
    }

    private fun createSlot(act: Activity, token: android.os.IBinder, initial: PanelSpec): BackdropSlot? {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.S) return null
        return try {
            val dialog = Dialog(act, android.R.style.Theme_Translucent_NoTitleBar)
            dialog.requestWindowFeature(Window.FEATURE_NO_TITLE)
            dialog.setCancelable(false)
            dialog.setCanceledOnTouchOutside(false)
            val view = View(act).apply {
                isClickable = false
                isFocusable = false
                importantForAccessibility = View.IMPORTANT_FOR_ACCESSIBILITY_NO
            }
            dialog.setContentView(view)
            val bg = GradientDrawable().apply {
                shape = GradientDrawable.RECTANGLE
                setColor(Color.TRANSPARENT)
                cornerRadius = initial.radius
            }
            val win = dialog.window ?: return null
            win.setDimAmount(0f)
            win.clearFlags(WindowManager.LayoutParams.FLAG_DIM_BEHIND)
            win.addFlags(
                WindowManager.LayoutParams.FLAG_NOT_TOUCHABLE or
                    WindowManager.LayoutParams.FLAG_NOT_FOCUSABLE or
                    WindowManager.LayoutParams.FLAG_NOT_TOUCH_MODAL or
                    WindowManager.LayoutParams.FLAG_LAYOUT_IN_SCREEN or
                    WindowManager.LayoutParams.FLAG_LAYOUT_NO_LIMITS,
            )
            win.setBackgroundDrawable(bg)
            win.setBackgroundBlurRadius(initial.blurPx)
            win.attributes = win.attributes.apply {
                type = WindowManager.LayoutParams.TYPE_APPLICATION_MEDIA
                this.token = token
                gravity = Gravity.TOP or Gravity.LEFT
                format = PixelFormat.TRANSLUCENT
                x = initial.x
                y = initial.y
                width = initial.width
                height = initial.height
                windowAnimations = 0
                preferredDisplayModeId = preferredModeId
                preferredRefreshRate = this@RemoteBlurBackdrop.preferredRefreshRate
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                    layoutInDisplayCutoutMode =
                        WindowManager.LayoutParams.LAYOUT_IN_DISPLAY_CUTOUT_MODE_ALWAYS
                }
            }
            if (Build.VERSION.SDK_INT >= 35) {
                runCatching {
                    view.setRequestedFrameRate(
                        if (preferredRefreshRate > 0f) preferredRefreshRate
                        else View.REQUESTED_FRAME_RATE_CATEGORY_DEFAULT,
                    )
                    win.decorView.setRequestedFrameRate(
                        if (preferredRefreshRate > 0f) preferredRefreshRate
                        else View.REQUESTED_FRAME_RATE_CATEGORY_DEFAULT,
                    )
                }
            }
            dialog.show()
            Log.i("OpenRemote", "native-blur createSlot rect=(${initial.x},${initial.y},${initial.width}x${initial.height}) r=${initial.radius} blur=${initial.blurPx}")
            BackdropSlot(dialog, bg, initial)
        } catch (e: Throwable) {
            Log.w("OpenRemote", "native-blur createSlot failed: ${e.message}")
            null
        }
    }

    private fun applySpec(slot: BackdropSlot, spec: PanelSpec, token: android.os.IBinder) {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.S) return
        val prev = slot.last
        if (prev == spec) return
        val win = slot.dialog.window ?: return
        try {
            if (prev?.radius != spec.radius) {
                slot.background.cornerRadius = spec.radius
                win.decorView.invalidateOutline()
            }
            if (prev == null || prev.blurPx != spec.blurPx) {
                win.setBackgroundBlurRadius(spec.blurPx)
            }
            win.attributes = win.attributes.apply {
                type = WindowManager.LayoutParams.TYPE_APPLICATION_MEDIA
                this.token = token
                gravity = Gravity.TOP or Gravity.LEFT
                x = spec.x
                y = spec.y
                width = spec.width
                height = spec.height
                preferredDisplayModeId = preferredModeId
                preferredRefreshRate = this@RemoteBlurBackdrop.preferredRefreshRate
            }
            slot.last = spec
        } catch (e: Throwable) {
            Log.w("OpenRemote", "native-blur applySpec failed: ${e.message}")
        }
    }

    fun clear() {
        for (slot in slots) dismissSlot(slot)
        slots.clear()
    }

    private fun dismissSlot(slot: BackdropSlot) {
        runCatching {
            if (slot.dialog.isShowing) slot.dialog.dismiss()
        }
    }
}
