// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

package org.openremote.native_plugin

import android.content.Context
import android.view.SurfaceHolder
import android.view.SurfaceView
import android.view.View
import io.flutter.plugin.common.StandardMessageCodec
import io.flutter.plugin.platform.PlatformView
import io.flutter.plugin.platform.PlatformViewFactory

internal class RemoteVideoViewFactory(private val lookup: (String) -> RemoteViewerSession?) :
    PlatformViewFactory(StandardMessageCodec.INSTANCE) {
    override fun create(context: Context, viewId: Int, arguments: Any?): PlatformView {
        val args = arguments as? Map<*, *>
        val session = (args?.get("id") as? String)?.let(lookup)
        val generation = (args?.get("generation") as? Number)?.toLong() ?: 0
        return RemoteVideoSurface(context, session, generation)
    }
}

/** The holder owns the Surface. The decoder only borrows it while attached. */
internal class RemoteVideoSurface(
    context: Context, private val session: RemoteViewerSession?, val generation: Long,
) : PlatformView, SurfaceHolder.Callback {
    private val view = SurfaceView(context).apply {
        isClickable = false
        isFocusable = false
        importantForAccessibility = View.IMPORTANT_FOR_ACCESSIBILITY_NO_HIDE_DESCENDANTS
    }

    init { view.holder.addCallback(this) }

    override fun getView(): View = view

    override fun surfaceCreated(holder: SurfaceHolder) {
        session?.attachVideo(this, holder.surface)
    }

    override fun surfaceChanged(holder: SurfaceHolder, format: Int, width: Int, height: Int) {}

    override fun surfaceDestroyed(holder: SurfaceHolder) {
        session?.detachVideo(this, lost = true)
    }

    override fun dispose() {
        view.holder.removeCallback(this)
        session?.detachVideo(this, lost = false)
    }
}
