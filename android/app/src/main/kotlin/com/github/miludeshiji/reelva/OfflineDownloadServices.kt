package com.github.miludeshiji.reelva

import android.annotation.SuppressLint
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.app.job.JobInfo
import android.app.job.JobParameters
import android.app.job.JobScheduler
import android.app.job.JobService
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.os.Build
import android.os.Handler
import android.os.IBinder
import android.os.Looper
import android.os.PowerManager
import android.util.Log
import com.github.dart_lang.jni_flutter.JniFlutterPlugin
import com.it_nomads.fluttersecurestorage.FlutterSecureStoragePlugin
import io.flutter.FlutterInjector
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.embedding.engine.dart.DartExecutor
import io.flutter.plugin.common.MethodChannel

private const val transferId = 7163
private const val channelId = "offline_downloads"

internal object OfflineDownloadScheduler {
    val listeners = mutableSetOf<() -> Unit>()
    var worker: OfflineDownloadEngine? = null

    fun changed() = listeners.toList().forEach { it() }

    fun wake(): Boolean {
        val active = worker ?: return false
        active.wake()
        return true
    }

    @SuppressLint("MissingPermission")
    fun schedule(context: Context): Boolean {
        if (wake()) return true
        return try {
            if (Build.VERSION.SDK_INT >= 34) {
                val scheduler = context.getSystemService(JobScheduler::class.java)
                if (scheduler.getPendingJob(transferId) != null) return true
                val job = JobInfo.Builder(
                    transferId, ComponentName(context, OfflineDownloadJobService::class.java)
                ).setRequiredNetworkType(JobInfo.NETWORK_TYPE_ANY)
                    .setUserInitiated(true)
                    .build()
                scheduler.schedule(job) == JobScheduler.RESULT_SUCCESS
            } else {
                val intent = Intent(context, OfflineDownloadForegroundService::class.java)
                if (Build.VERSION.SDK_INT >= 26) context.startForegroundService(intent)
                else context.startService(intent)
                true
            }
        } catch (error: RuntimeException) {
            Log.w("ReelvaDownloads", "无法启动系统下载任务: ${error.javaClass.simpleName}")
            false
        }
    }
}

/** Android 14 起由 JobScheduler 在 Activity 之外提供执行和通知。 */
class OfflineDownloadJobService : JobService() {
    private var parameters: JobParameters? = null
    private var download: OfflineDownloadEngine? = null

    override fun onStartJob(params: JobParameters): Boolean {
        if (Build.VERSION.SDK_INT < 34) return false
        setNotification(
            params, transferId, transferNotification(this), JOB_END_NOTIFICATION_POLICY_REMOVE,
        )
        parameters = params
        download = OfflineDownloadEngine.start(this) { hasNewWork ->
            download = null
            if (parameters === params) {
                parameters = null
                jobFinished(params, hasNewWork)
            }
        }
        if (download == null) parameters = null
        return download != null
    }

    override fun onStopJob(params: JobParameters): Boolean {
        if (parameters !== params) return false
        parameters = null
        download?.requestStop()
        return params.stopReason != JobParameters.STOP_REASON_USER &&
            params.stopReason != JobParameters.STOP_REASON_CANCELLED_BY_APP
    }

    override fun onDestroy() {
        parameters = null
        download?.requestStop()
        download = null
        super.onDestroy()
    }
}

/** Android 7–13 由 dataSync 前台服务持有传输引擎和唤醒锁。 */
class OfflineDownloadForegroundService : Service() {
    private var download: OfflineDownloadEngine? = null
    private var wakeLock: PowerManager.WakeLock? = null

    override fun onBind(intent: Intent?): IBinder? = null

    @SuppressLint("WakelockTimeout")
    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        startForeground(transferId, transferNotification(this))
        if (download == null) {
            wakeLock = getSystemService(PowerManager::class.java)
                .newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "Reelva:OfflineDownload")
                .apply { acquire() }
            startWorker()
        } else {
            download?.wake()
        }
        return START_STICKY
    }

    private fun startWorker() {
        download = OfflineDownloadEngine.start(this) { hasNewWork ->
            download = null
            if (hasNewWork) startWorker() else stopSelf()
        }
        if (download == null) stopSelf()
    }

    override fun onDestroy() {
        download?.requestStop()
        download = null
        wakeLock?.release()
        wakeLock = null
        stopForeground(STOP_FOREGROUND_REMOVE)
        super.onDestroy()
    }
}

/** 独立 Flutter 引擎复用现有 Dart 源、认证和文件读写实现。 */
internal class OfflineDownloadEngine private constructor(
    private val context: Context,
    private val onFinished: (Boolean) -> Unit,
) {
    companion object {
        fun start(context: Context, onFinished: (Boolean) -> Unit): OfflineDownloadEngine? {
            if (OfflineDownloadScheduler.worker != null) return null
            val worker = OfflineDownloadEngine(context.applicationContext, onFinished)
            OfflineDownloadScheduler.worker = worker
            return try {
                worker.start()
                worker
            } catch (error: RuntimeException) {
                worker.dispose()
                Log.e("ReelvaDownloads", "无法启动下载引擎: ${error.javaClass.simpleName}")
                null
            }
        }
    }

    private val handler = Handler(Looper.getMainLooper())
    private var engine: FlutterEngine? = null
    private var channel: MethodChannel? = null
    private var openList: OpenListBridge? = null
    private var revision = 0L
    private var drainedRevision: Long? = null
    private var stopping = false
    private var ready = false

    private val stopTimeout = Runnable { finish() }
    private val startTimeout = Runnable {
        if (!ready) finish()
    }

    private fun start() {
        val flutter = FlutterEngine(context, emptyArray<String>(), false)
        engine = flutter
        // 仅载入后台访问所需的既有插件。
        flutter.plugins.add(JniFlutterPlugin())
        flutter.plugins.add(FlutterSecureStoragePlugin())
        val messenger = flutter.dartExecutor.binaryMessenger
        openList = OpenListBridge(messenger)
        channel = MethodChannel(messenger, "reelva/offline_worker").apply {
            setMethodCallHandler { call, result ->
                when (call.method) {
                    "ready" -> {
                        ready = true
                        handler.removeCallbacks(startTimeout)
                        result.success(revision)
                        if (stopping) handler.post { channel?.invokeMethod("stop", null) }
                    }
                    "progress" -> {
                        if (!stopping) {
                            val name = call.argument<String>("name")
                            val bytes = call.argument<Number>("bytes")?.toLong() ?: 0
                            val total = call.argument<Number>("total")?.toLong()
                            context.getSystemService(NotificationManager::class.java).notify(
                                transferId, transferNotification(context, name, bytes, total),
                            )
                        }
                        OfflineDownloadScheduler.changed()
                        result.success(null)
                    }
                    "drained" -> {
                        val observed = (call.arguments as? Number)?.toLong()
                        if (observed == revision) drainedRevision = revision
                        result.success(revision)
                    }
                    "finished" -> {
                        result.success(null)
                        handler.post { finish() }
                    }
                    else -> result.notImplemented()
                }
            }
        }
        val bundle = FlutterInjector.instance().flutterLoader().findAppBundlePath()
        flutter.dartExecutor.executeDartEntrypoint(
            DartExecutor.DartEntrypoint(bundle, "offlineDownloadMain"),
        )
        handler.postDelayed(startTimeout, 20_000)
    }

    fun wake() {
        revision++
        if (ready && !stopping && drainedRevision == null) channel?.invokeMethod("wake", revision)
    }

    fun requestStop() {
        if (stopping) return
        stopping = true
        if (ready) channel?.invokeMethod("stop", null)
        handler.postDelayed(stopTimeout, 4000)
    }

    private fun finish() {
        if (OfflineDownloadScheduler.worker !== this) return
        val hasNewWork = !stopping && drainedRevision?.let { it != revision } == true
        dispose()
        OfflineDownloadScheduler.changed()
        onFinished(hasNewWork)
    }

    private fun dispose() {
        handler.removeCallbacks(startTimeout)
        handler.removeCallbacks(stopTimeout)
        channel?.setMethodCallHandler(null)
        channel = null
        openList?.close()
        openList = null
        engine?.destroy()
        engine = null
        OfflineDownloadScheduler.worker = null
    }
}

private fun transferNotification(
    context: Context, name: String? = null, bytes: Long = 0, total: Long? = null,
): Notification {
    val manager = context.getSystemService(NotificationManager::class.java)
    val builder = if (Build.VERSION.SDK_INT >= 26) {
        manager.createNotificationChannel(
            NotificationChannel(channelId, "离线下载", NotificationManager.IMPORTANCE_LOW),
        )
        Notification.Builder(context, channelId)
    } else {
        @Suppress("DEPRECATION")
        Notification.Builder(context)
    }
    val returnToApp = Intent(context, MainActivity::class.java)
        .setAction(Intent.ACTION_MAIN)
        .addCategory(Intent.CATEGORY_LAUNCHER)
        .addFlags(Intent.FLAG_ACTIVITY_CLEAR_TOP or Intent.FLAG_ACTIVITY_SINGLE_TOP)
    val content = PendingIntent.getActivity(
        context, transferId, returnToApp, PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT,
    )
    val progress = if (total != null && total > 0)
        (1000 * bytes.toDouble() / total).toInt().coerceIn(0, 1000) else 0
    return builder
        .setSmallIcon(android.R.drawable.stat_sys_download)
        .setContentTitle("Reelva 离线下载")
        .setContentText(name ?: "正在处理下载队列")
        .setContentIntent(content)
        .setProgress(1000, progress, total == null || total <= 0)
        .setOnlyAlertOnce(true)
        .setOngoing(true)
        .build()
}
