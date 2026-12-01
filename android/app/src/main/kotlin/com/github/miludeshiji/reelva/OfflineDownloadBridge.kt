package com.github.miludeshiji.reelva

import android.Manifest
import android.app.Activity
import android.content.pm.PackageManager
import android.os.Build
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel

/** Activity 只负责由用户发起系统调度以及接收队列变更。 */
class OfflineDownloadBridge(
    private val activity: Activity,
    messenger: BinaryMessenger,
) : AutoCloseable {
    private val channel = MethodChannel(messenger, "reelva/offline_downloads")
    private val listener: () -> Unit = { channel.invokeMethod("changed", null) }
    private var requestedNotifications = false

    init {
        OfflineDownloadScheduler.listeners.add(listener)
        channel.setMethodCallHandler { call, result ->
            when (call.method) {
                "schedule" -> {
                    val scheduled = OfflineDownloadScheduler.schedule(activity.applicationContext)
                    result.success(scheduled)
                    if (scheduled && call.argument<Boolean>("requestNotifications") == true) {
                        requestNotifications()
                    }
                }
                "wake" -> result.success(OfflineDownloadScheduler.wake())
                else -> result.notImplemented()
            }
        }
    }

    private fun requestNotifications() {
        if (Build.VERSION.SDK_INT < 33 || requestedNotifications ||
            activity.checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) ==
            PackageManager.PERMISSION_GRANTED
        ) return
        requestedNotifications = true
        activity.requestPermissions(arrayOf(Manifest.permission.POST_NOTIFICATIONS), 7164)
    }

    override fun close() {
        OfflineDownloadScheduler.listeners.remove(listener)
        channel.setMethodCallHandler(null)
    }
}
