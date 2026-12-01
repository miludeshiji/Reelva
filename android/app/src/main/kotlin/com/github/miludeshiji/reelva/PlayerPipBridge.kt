package com.github.miludeshiji.reelva

import android.app.Activity
import android.app.AppOpsManager
import android.app.PendingIntent
import android.app.PictureInPictureParams
import android.app.RemoteAction
import android.content.ActivityNotFoundException
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.content.pm.PackageManager
import android.graphics.Rect
import android.graphics.drawable.Icon
import android.net.Uri
import android.os.Build
import android.os.Process
import android.provider.Settings
import android.util.Rational
import android.view.View
import androidx.core.content.ContextCompat
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel

internal class PlayerPipBridge(
    private val activity: Activity,
    messenger: BinaryMessenger
) {
    private data class Options(
        val available: Boolean = false,
        val autoEnter: Boolean = false,
        val playing: Boolean = false,
        val width: Int = 16,
        val height: Int = 9,
        val bounds: Rect? = null
    )

    private enum class Window(val wireName: String) {
        NORMAL("normal"), ENTERING("entering"), ACTIVE("active"), RETURNING("returning")
    }

    private val channel = MethodChannel(messenger, "reelva/player_pip")
    private val toggleAction = "${activity.packageName}.PLAYER_PIP_PLAY_PAUSE"
    private val supported = Build.VERSION.SDK_INT >= Build.VERSION_CODES.O &&
        activity.packageManager.hasSystemFeature(PackageManager.FEATURE_PICTURE_IN_PICTURE)
    private val appOps = activity.getSystemService(Context.APP_OPS_SERVICE) as AppOpsManager
    private val opListener = AppOpsManager.OnOpChangedListener { _, _ ->
        activity.runOnUiThread {
            if (disposed) return@runOnUiThread
            refreshParams()
            emit("state")
        }
    }
    private val receiver = object : BroadcastReceiver() {
        override fun onReceive(context: Context, intent: Intent) {
            if (intent.action == toggleAction && window == Window.ACTIVE && inPip()) {
                emit("playPause")
            }
        }
    }
    private var disposed = false
    private var options = Options()
    private var window = Window.NORMAL
    private var stopped = false
    private var resumed = false
    private var suppressAutoEnter = false

    init {
        channel.setMethodCallHandler(::handle)
        if (supported) {
            ContextCompat.registerReceiver(
                activity, receiver, IntentFilter(toggleAction), ContextCompat.RECEIVER_NOT_EXPORTED
            )
            appOps.startWatchingMode(
                AppOpsManager.OPSTR_PICTURE_IN_PICTURE, activity.packageName, opListener
            )
        }
    }

    @Suppress("DEPRECATION")
    private fun allowed(): Boolean = supported &&
        appOps.checkOpNoThrow(
            AppOpsManager.OPSTR_PICTURE_IN_PICTURE, Process.myUid(), activity.packageName
        ) == AppOpsManager.MODE_ALLOWED

    private fun inPip(): Boolean = supported && activity.isInPictureInPictureMode

    private fun shouldAutoEnter() =
        options.available && options.playing && options.autoEnter && !suppressAutoEnter && allowed()

    private fun state() = mapOf(
        "supported" to supported,
        "allowed" to allowed(),
        "window" to if (inPip()) Window.ACTIVE.wireName else window.wireName
    )

    private fun emit(method: String) {
        channel.invokeMethod(method, state())
    }

    private fun handle(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "status" -> result.success(state())
            "configure" -> {
                val bounds = call.argument<List<Int>>("bounds")
                val next = Options(
                    available = call.argument<Boolean>("available") == true,
                    autoEnter = call.argument<Boolean>("autoEnter") == true,
                    playing = call.argument<Boolean>("playing") == true,
                    width = (call.argument<Int>("width") ?: 16).coerceAtLeast(1),
                    height = (call.argument<Int>("height") ?: 9).coerceAtLeast(1),
                    bounds = bounds?.let { Rect(it[0], it[1], it[2], it[3]) }
                )
                if (next != options) {
                    options = next
                    refreshParams()
                }
                result.success(null)
            }
            "enter" -> result.success(enter())
            "settings" -> {
                val uri = Uri.parse("package:${activity.packageName}")
                suspendAutoEnter()
                try {
                    try {
                        activity.startActivity(Intent("android.settings.PICTURE_IN_PICTURE_SETTINGS", uri))
                    } catch (_: ActivityNotFoundException) {
                        activity.startActivity(Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS, uri))
                    }
                    result.success(null)
                } catch (_: ActivityNotFoundException) {
                    result.error("PIP_SETTINGS_UNAVAILABLE", "无法打开画中画设置", null)
                }
            }
            else -> result.notImplemented()
        }
    }

    fun onUserLeaveHint() {
        if (window != Window.NORMAL || !shouldAutoEnter()) return
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.S) {
            enter()
        } else {
            // Android 12+ 由系统自动进入，先通知 Flutter 停止显示大窗控件。
            setWindow(Window.ENTERING)
        }
    }

    fun onEntering() {
        if (window == Window.NORMAL) setWindow(Window.ENTERING)
    }

    fun onModeChanged(active: Boolean) {
        if (active) {
            setWindow(Window.ACTIVE)
        } else if (window == Window.ACTIVE || window == Window.RETURNING) {
            when {
                stopped || activity.isFinishing -> notifyClosed()
                resumed -> setWindow(Window.NORMAL)
                else -> setWindow(Window.RETURNING)
            }
        } else {
            setWindow(Window.NORMAL)
        }
    }

    fun onResume() {
        stopped = false
        resumed = true
        suppressAutoEnter = false
        window = if (inPip()) Window.ACTIVE else Window.NORMAL
        refreshParams()
        emit("state")
    }

    fun onStart() {
        if (!stopped) return
        stopped = false
        if (inPip()) setWindow(Window.ACTIVE, force = true)
    }

    fun onPause() {
        resumed = false
    }

    fun onStop() {
        stopped = true
        if (window == Window.RETURNING || (window == Window.ACTIVE && (!inPip() || activity.isFinishing))) {
            notifyClosed()
        } else {
            // 锁屏也可能停止 Activity，但系统仍保留着小窗。
            if (!inPip()) window = Window.NORMAL
            emit("background")
        }
    }

    fun onDestroy() {
        if (!activity.isChangingConfigurations &&
            (window == Window.ACTIVE || window == Window.RETURNING || inPip())
        ) {
            notifyClosed()
        }
    }

    fun suspendAutoEnter() {
        suppressAutoEnter = true
        refreshParams()
    }

    private fun notifyClosed() {
        options = Options()
        window = Window.NORMAL
        refreshParams()
        emit("closed")
    }

    private fun setWindow(next: Window, force: Boolean = false) {
        if (window == next && !force) return
        window = next
        emit("state")
    }

    private fun enter(): Boolean {
        if (!options.available || !allowed() || activity.isFinishing || stopped) return false
        if (inPip()) return true
        setWindow(Window.ENTERING)
        val entered = try {
            activity.enterPictureInPictureMode(params())
        } catch (_: IllegalStateException) {
            false
        } catch (_: IllegalArgumentException) {
            false
        } catch (_: SecurityException) {
            false
        }
        if (!entered) setWindow(Window.NORMAL)
        return entered
    }

    private fun refreshParams() {
        if (!supported || activity.isFinishing) return
        try {
            activity.setPictureInPictureParams(params())
        } catch (_: IllegalStateException) {
            // Activity 处于切换中时，onResume 会重新应用参数。
        } catch (_: IllegalArgumentException) {
            // 系统可能在画中画内忽略视频方向变动。
        } catch (_: SecurityException) {
            // 系统可以在刷新参数时收回权限。
        }
    }

    private fun params(): PictureInPictureParams {
        val ratio = (options.width.toDouble() / options.height).coerceIn(1 / 2.38, 2.38)
        val label = if (options.playing) "暂停" else "播放"
        val icon = if (options.playing) android.R.drawable.ic_media_pause else android.R.drawable.ic_media_play
        val intent = PendingIntent.getBroadcast(
            activity,
            0,
            Intent(toggleAction).setPackage(activity.packageName),
            PendingIntent.FLAG_IMMUTABLE
        )
        val action = RemoteAction(Icon.createWithResource(activity, icon), label, label, intent)
        val builder = PictureInPictureParams.Builder()
            .setAspectRatio(Rational((ratio * 10_000).toInt(), 10_000))
            .setActions(if (options.available) listOf(action) else emptyList())
        val view = activity.findViewById<View>(android.R.id.content)
        val windowBounds = Rect()
        val hint = options.bounds?.let(::Rect)
        if (hint != null && view?.getGlobalVisibleRect(windowBounds) == true && !inPip()) {
            hint.offset(windowBounds.left, windowBounds.top)
            if (hint.intersect(windowBounds)) builder.setSourceRectHint(hint)
        }
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            builder.setAutoEnterEnabled(shouldAutoEnter())
        }
        return builder.build()
    }

    fun close() {
        disposed = true
        channel.setMethodCallHandler(null)
        if (supported) {
            appOps.stopWatchingMode(opListener)
            activity.unregisterReceiver(receiver)
        }
    }
}
