package com.phyluke.filespace

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.net.wifi.WifiManager
import android.os.Build
import android.os.IBinder
import android.os.Handler
import android.os.Looper
import android.os.PowerManager
import android.util.Log
import io.flutter.plugin.common.MethodChannel
import java.util.concurrent.Executors

class TransferForegroundService : Service() {
  private var lastNotifyMs: Long = 0L
  private var lastUpdateIntentMs: Long = 0L
  private val notifyIntervalMs = 500L
    companion object {
        const val CHANNEL_NAME = "filespace/transfer_service"
        private const val NOTIFICATION_CHANNEL_ID = "filespace.transfers"
        private const val NOTIFICATION_ID = 41726
        private const val ACTION_START = "com.phyluke.filespace.transfer.START"
        private const val ACTION_UPDATE = "com.phyluke.filespace.transfer.UPDATE"
        private const val ACTION_CANCEL = "com.phyluke.filespace.transfer.CANCEL"
        private const val ACTION_STOP = "com.phyluke.filespace.transfer.STOP"
        @Volatile private var flutterChannel: MethodChannel? = null
        @Volatile private var activeService: TransferForegroundService? = null
        private val mainHandler = Handler(Looper.getMainLooper())
        private val lockExecutor = Executors.newSingleThreadExecutor()

        fun attachFlutterChannel(channel: MethodChannel) {
            flutterChannel = channel
        }

        fun start(context: Context, operation: String, fileName: String, itemCount: Int) {
            val intent = Intent(context, TransferForegroundService::class.java).apply {
                action = ACTION_START
                putExtra("operation", operation)
                putExtra("fileName", fileName)
                putExtra("itemCount", itemCount)
            }
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                context.startForegroundService(intent)
            } else {
                context.startService(intent)
            }
        }

        fun update(context: Context, fileName: String, progress: Double, itemIndex: Int, itemCount: Int) {
            // Progress is handled in-process. Starting a service for every
            // chunk queues work on Android's main thread.
            val update = Runnable {
                activeService?.applyProgress(fileName, progress, itemIndex, itemCount)
            }
            if (Looper.myLooper() == Looper.getMainLooper()) update.run()
            else mainHandler.post(update)
        }

        fun stop(context: Context) {
            context.startService(Intent(context, TransferForegroundService::class.java).apply {
                action = ACTION_STOP
            })
        }
    }

    private var operation = "Copying"
    private var fileName = "Preparing transfer"
    private var progress = 0.0
    private var itemIndex = 1
    private var itemCount = 1
    private var wakeLock: PowerManager.WakeLock? = null
    private var wifiLock: WifiManager.WifiLock? = null

    override fun onCreate() {
        super.onCreate()
        activeService = this
        createNotificationChannel()
    }

    private fun applyProgress(name: String, value: Double, index: Int, count: Int) {
        fileName = name
        progress = value.coerceIn(0.0, 1.0)
        itemCount = count.coerceAtLeast(1)
        itemIndex = index.coerceIn(1, itemCount)
        if (shouldEmitProgressNotify()) {
            getSystemService(NotificationManager::class.java)?.notify(
                NOTIFICATION_ID, buildNotification(),
            )
        }
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
    val actionName = intent?.action
    if (actionName?.endsWith(".UPDATE") == true) {
      val now = android.os.SystemClock.elapsedRealtime()
      val isTerminal = intent.getBooleanExtra("terminal", false) || intent.getBooleanExtra("done", false)
      if (!isTerminal && now - lastUpdateIntentMs < 500L) {
        return START_NOT_STICKY
      }
      lastUpdateIntentMs = now
    }
        when (intent?.action) {
            ACTION_START -> {
                operation = intent.getStringExtra("operation") ?: "Copying"
                fileName = intent.getStringExtra("fileName") ?: "Preparing transfer"
                itemCount = intent.getIntExtra("itemCount", 1).coerceAtLeast(1)
                itemIndex = 1
                progress = 0.0
                startForeground(NOTIFICATION_ID, buildNotification())
                lockExecutor.execute { acquireLocks() }
            }
            ACTION_UPDATE -> {
                fileName = intent.getStringExtra("fileName") ?: fileName
                progress = intent.getDoubleExtra("progress", progress).coerceIn(0.0, 1.0)
                itemIndex = intent.getIntExtra("itemIndex", itemIndex).coerceIn(1, itemCount)
                itemCount = intent.getIntExtra("itemCount", itemCount).coerceAtLeast(1)
                if (shouldEmitProgressNotify()) getSystemService(NotificationManager::class.java)?.notify(
                    NOTIFICATION_ID,
                    buildNotification(),
                )
            }
            ACTION_CANCEL -> {
                fileName = "Cancelling transfer…"
                if (shouldEmitProgressNotify()) getSystemService(NotificationManager::class.java)?.notify(
                    NOTIFICATION_ID,
                    buildNotification(cancelEnabled = false),
                )
                flutterChannel?.invokeMethod("cancelTransfer", null)
            }
            ACTION_STOP -> stopTransfer()
            else -> if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                stopSelf(startId)
            }
        }
        return START_NOT_STICKY
    }

    @Suppress("DEPRECATION")
    private fun acquireLocks() {
        releaseLocks()
        try {
            val powerManager = getSystemService(PowerManager::class.java)
            wakeLock = powerManager?.newWakeLock(
                PowerManager.PARTIAL_WAKE_LOCK,
                "FileSpace:Transfer",
            )?.apply {
                setReferenceCounted(false)
                acquire()
            }
        } catch (error: Exception) {
            Log.w("FileSpaceTransfer", "Could not acquire wake lock", error)
        }
        try {
            val wifiManager = applicationContext.getSystemService(WIFI_SERVICE) as? WifiManager
            val lockMode = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                WifiManager.WIFI_MODE_FULL_LOW_LATENCY
            } else {
                WifiManager.WIFI_MODE_FULL_HIGH_PERF
            }
            wifiLock = wifiManager?.createWifiLock(lockMode, "FileSpace:Transfer")?.apply {
                setReferenceCounted(false)
                acquire()
            }
        } catch (error: Exception) {
            Log.w("FileSpaceTransfer", "Could not acquire Wi-Fi lock", error)
        }
    }

    private fun releaseLocks() {
        try {
            wifiLock?.let { if (it.isHeld) it.release() }
        } catch (error: Exception) {
            Log.w("FileSpaceTransfer", "Could not release Wi-Fi lock", error)
        } finally {
            wifiLock = null
        }
        try {
            wakeLock?.let { if (it.isHeld) it.release() }
        } catch (error: Exception) {
            Log.w("FileSpaceTransfer", "Could not release wake lock", error)
        } finally {
            wakeLock = null
        }
    }

    private fun stopTransfer() {
        lockExecutor.execute { releaseLocks() }
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.N) {
            stopForeground(STOP_FOREGROUND_REMOVE)
        } else {
            @Suppress("DEPRECATION")
            stopForeground(true)
        }
        stopSelf()
    }

    private fun createNotificationChannel() {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) return
        val channel = NotificationChannel(
            NOTIFICATION_CHANNEL_ID,
            "File transfers",
            NotificationManager.IMPORTANCE_LOW,
        ).apply {
            description = "Progress and cancellation for FileSpace transfers"
            setShowBadge(false)
        }
        getSystemService(NotificationManager::class.java)?.createNotificationChannel(channel)
    }

    @Suppress("DEPRECATION")
    private fun buildNotification(cancelEnabled: Boolean = true): Notification {
        val openAppIntent = Intent(this, MainActivity::class.java).apply {
            flags = Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_CLEAR_TOP
        }
        val openAppPendingIntent = PendingIntent.getActivity(
            this,
            41727,
            openAppIntent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )
        val cancelIntent = Intent(this, TransferForegroundService::class.java).apply {
            action = ACTION_CANCEL
        }
        val cancelPendingIntent = PendingIntent.getService(
            this,
            41728,
            cancelIntent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )
        val percent = (progress * 100).toInt()
        val message = "$fileName · $percent% · $itemIndex/$itemCount"
        val builder = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            Notification.Builder(this, NOTIFICATION_CHANNEL_ID)
        } else {
            Notification.Builder(this)
        }
        builder
            .setSmallIcon(android.R.drawable.stat_sys_download)
            .setContentTitle("$operation in progress")
            .setContentText(message)
            .setStyle(Notification.BigTextStyle().bigText(message))
            .setContentIntent(openAppPendingIntent)
            .setOnlyAlertOnce(true)
            .setOngoing(true)
            .setCategory(Notification.CATEGORY_PROGRESS)
            .setProgress(100, percent, false)
        if (cancelEnabled) {
            builder.addAction(
                android.R.drawable.ic_menu_close_clear_cancel,
                "Cancel",
                cancelPendingIntent,
            )
        }
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) {
            builder.setPriority(Notification.PRIORITY_LOW)
        }
        return builder.build()
    }

    override fun onTaskRemoved(rootIntent: Intent?) {
        // Keep a user-started transfer alive if FileSpace is removed from Recents.
        super.onTaskRemoved(rootIntent)
    }

    override fun onDestroy() {
        if (activeService === this) activeService = null
        lockExecutor.execute { releaseLocks() }
        super.onDestroy()
    }

    override fun onBind(intent: Intent?): IBinder? = null
  private fun shouldEmitProgressNotify(force: Boolean = false): Boolean {
    val now = android.os.SystemClock.elapsedRealtime()
    if (force || now - lastNotifyMs >= notifyIntervalMs) {
      lastNotifyMs = now
      return true
    }
    return false
  }


  private fun releaseWifiLockIfHeld() {
    try {
      if (wifiLock?.isHeld == true) releaseWifiLockIfHeld()
    } catch (_: Throwable) {}
  }
}
