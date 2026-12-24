package app.unbounddrive.unbounddrive

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.os.Build
import android.os.IBinder
import android.os.PowerManager
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel

/**
 * Shows uploads in the notification bar. As long as it runs, Android neither
 * freezes nor stops the app while another app is open or the screen is off.
 */
class UploadService : Service() {
    companion object {
        private const val CHANNEL = "uploads"
        private const val PROGRESS = 1

        /** Not the same: Android removes the other one some time after the service has ended. */
        private const val RESULT = 2

        private var running: UploadService? = null
        private var isWanted = false
        private var latest: Notification? = null

        fun show(context: Context, content: UploadContent) {
            val notification = content.build(context, isRunning = true)
            latest = notification
            val service = running
            if (service != null) {
                service.keepAwake()
                manager(context).notify(PROGRESS, notification)
            } else if (!isWanted) {
                isWanted = true
                manager(context).cancel(RESULT)
                val start = Intent(context, UploadService::class.java)
                try {
                    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) context.startForegroundService(start)
                    else context.startService(start)
                } catch (_: IllegalStateException) {
                    // Android 12 allows it only while the app is on the screen
                    isWanted = false
                    manager(context).notify(PROGRESS, notification)
                }
            }
        }

        /** Leaves [content] as a normal notification, or nothing if it is null. */
        fun finish(context: Context, content: UploadContent?) {
            isWanted = false
            latest = null
            running?.end() // one that is still starting ends in onStartCommand
            manager(context).cancel(PROGRESS)
            if (content != null) manager(context).notify(RESULT, content.build(context, isRunning = false))
        }

        private fun manager(context: Context) = context.getSystemService(NotificationManager::class.java)

        fun createChannel(context: Context) {
            if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) return
            manager(context).createNotificationChannel(
                NotificationChannel(CHANNEL, "Uploads", NotificationManager.IMPORTANCE_LOW).apply {
                    description = "Progress of files on their way to your vault"
                    setShowBadge(false)
                },
            )
        }

        fun builder(context: Context): Notification.Builder =
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) Notification.Builder(context, CHANNEL)
            else @Suppress("DEPRECATION") Notification.Builder(context)
    }

    private var wakeLock: PowerManager.WakeLock? = null
    private var lastStart = 0

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        lastStart = startId
        // Required after every start, also if the upload has ended meanwhile
        val notification = latest ?: UploadContent("Upload complete", "", "", 100, "done").build(this, isRunning = true)
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            startForeground(PROGRESS, notification, ServiceInfo.FOREGROUND_SERVICE_TYPE_DATA_SYNC)
        } else {
            startForeground(PROGRESS, notification)
        }
        if (isWanted) {
            running = this
            keepAwake()
        } else {
            end()
        }
        return START_NOT_STICKY
    }

    /** Ends by itself, should the app stop reporting. */
    private fun keepAwake() {
        val lock = wakeLock ?: getSystemService(PowerManager::class.java)
            .newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "UnboundDrive:upload")
            .apply { setReferenceCounted(false) }
            .also { wakeLock = it }
        lock.acquire(3 * 60 * 1000L)
    }

    private fun end() {
        running = null
        stopForeground(STOP_FOREGROUND_REMOVE)
        stopSelf(lastStart) // not if another upload has just started it again
    }

    /** Android 15 allows six hours a day. The upload goes on while the app is open. */
    override fun onTimeout(startId: Int, fgsType: Int) {
        isWanted = false
        end()
    }

    override fun onDestroy() {
        if (running === this) {
            running = null
            isWanted = false
        }
        wakeLock?.takeIf { it.isHeld }?.release()
        super.onDestroy()
    }
}

/** [percent] is -1 while nothing is known. [state] is "running", "done" or "failed". */
class UploadContent(
    private val title: String,
    private val text: String,
    private val numbers: String,
    private val percent: Int,
    private val state: String,
) {
    fun build(context: Context, isRunning: Boolean): Notification {
        val open = PendingIntent.getActivity(
            context,
            0,
            context.packageManager.getLaunchIntentForPackage(context.packageName),
            PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT,
        )
        val icon = when (state) {
            "done" -> android.R.drawable.stat_sys_upload_done
            "failed" -> android.R.drawable.stat_notify_error
            else -> android.R.drawable.stat_sys_upload
        }
        val builder = UploadService.builder(context)
            .setSmallIcon(icon)
            .setColor(0xFF4F46E5.toInt())
            .setContentTitle(title)
            .setContentText(text)
            .setSubText(numbers.ifEmpty { null }) // also visible while it is folded
            .setStyle(Notification.BigTextStyle().bigText(text))
            .setContentIntent(open)
            .setOnlyAlertOnce(true)
            .setOngoing(isRunning)
            .setAutoCancel(!isRunning)
            // File names are private: a locked phone that hides details shows this instead
            .setVisibility(Notification.VISIBILITY_PRIVATE)
            .setPublicVersion(
                UploadService.builder(context).setSmallIcon(icon).setContentTitle("UnboundDrive")
                    .setContentText(if (state == "running") "Uploading to your vault" else "Upload finished").build(),
            )
        if (state == "running") builder.setProgress(100, percent.coerceAtLeast(0), percent < 0)
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            builder.setForegroundServiceBehavior(Notification.FOREGROUND_SERVICE_IMMEDIATE)
        }
        return builder.build()
    }
}

class UploadChannel(private val context: Context) : MethodChannel.MethodCallHandler {
    companion object {
        const val NAME = "app.unbounddrive/uploads"
    }

    init {
        UploadService.createChannel(context)
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        val content = UploadContent(
            title = call.argument<String>("title") ?: "",
            text = call.argument<String>("text") ?: "",
            numbers = call.argument<String>("numbers") ?: "",
            percent = call.argument<Int>("percent") ?: -1,
            state = call.argument<String>("state") ?: "running",
        )
        when (call.method) {
            "show" -> UploadService.show(context, content)
            "finish" -> UploadService.finish(context, content)
            "hide" -> UploadService.finish(context, null)
            else -> {
                result.notImplemented()
                return
            }
        }
        result.success(null)
    }

    /** Uploads end together with the app's screen. */
    fun close() = UploadService.finish(context, null)
}
