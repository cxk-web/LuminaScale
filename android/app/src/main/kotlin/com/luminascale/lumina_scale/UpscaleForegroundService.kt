package com.luminascale.lumina_scale

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.os.Build
import android.os.IBinder
import android.os.PowerManager
import java.io.File
import org.json.JSONObject

/**
 * Keeps long-running batch upscale/interpolation tasks alive in Android background
 * while exposing live progress notifications and thermal throttling guards.
 */
class UpscaleForegroundService : Service() {

    companion object {
        const val CHANNEL_ID = "lumina_processing_channel"
        const val NOTIFICATION_ID = 4201
        const val EXTRA_TITLE = "title"
        const val EXTRA_DETAIL = "detail"
        const val EXTRA_PROGRESS = "progress"

        @Volatile
        var currentThermalLevel: Int = 0

        @Volatile
        var isRunning: Boolean = false

        fun updateProgressNotification(
            context: Context,
            title: String,
            detail: String,
            progress: Int
        ) {
            if (!isRunning) return
            val mgr = context.getSystemService(Context.NOTIFICATION_SERVICE) as? NotificationManager
                ?: return
            val builder = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                Notification.Builder(context, CHANNEL_ID)
            } else {
                @Suppress("DEPRECATION")
                Notification.Builder(context)
            }
            val n = builder
                .setContentTitle(title)
                .setContentText(detail)
                .setSmallIcon(R.mipmap.ic_launcher)
                .setOngoing(true)
                .setProgress(100, progress.coerceIn(0, 100), progress <= 0)
                .build()
            runCatching { mgr.notify(NOTIFICATION_ID, n) }
        }
    }

    private var thermalListener: PowerManager.OnThermalStatusChangedListener? = null
    private var english = false

    override fun onCreate() {
        super.onCreate()
        english = runCatching {
            val prefs = File(filesDir, "models_cache/user_preferences.json")
            JSONObject(prefs.readText()).optString("language") == "en"
        }.getOrDefault(false)
        createChannel(english)
        registerThermalGuard()
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        val title = intent?.getStringExtra(EXTRA_TITLE)
            ?: if (english) "LuminaScale processing" else "LuminaScale 处理中"
        val detail = intent?.getStringExtra(EXTRA_DETAIL)
            ?: if (english) "Local GPU upscaling and interpolation..." else "正在进行本地 GPU 超分/插帧..."
        val progress = intent?.getIntExtra(EXTRA_PROGRESS, 0) ?: 0
        val notification = buildNotification(title, detail, progress)
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.VANILLA_ICE_CREAM) {
            startForeground(
                NOTIFICATION_ID,
                notification,
                ServiceInfo.FOREGROUND_SERVICE_TYPE_MEDIA_PROCESSING
            )
        } else if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            startForeground(
                NOTIFICATION_ID,
                notification,
                ServiceInfo.FOREGROUND_SERVICE_TYPE_DATA_SYNC
            )
        } else {
            startForeground(NOTIFICATION_ID, notification)
        }
        isRunning = true
        return START_NOT_STICKY
    }

    override fun onDestroy() {
        isRunning = false
        unregisterThermalGuard()
        super.onDestroy()
    }

    // Android 15 (API 35+) compliance: cancel active background workers cleanly on FGS timeout
    override fun onTimeout(startId: Int, fgsType: Int) {
        isRunning = false
        MediaCodecBridge.cancelAllJobs()
        stopForeground(STOP_FOREGROUND_REMOVE)
        stopSelf(startId)
    }

    override fun onBind(intent: Intent?): IBinder? = null

    private fun createChannel(english: Boolean) {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            val channel = NotificationChannel(
                CHANNEL_ID,
                if (english) "AI upscaling and interpolation" else "AI 超分与插帧任务进度",
                NotificationManager.IMPORTANCE_LOW
            )
            val mgr = getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
            mgr.createNotificationChannel(channel)
        }
    }

    private fun buildNotification(title: String, detail: String, progress: Int): Notification {
        val builder = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            Notification.Builder(this, CHANNEL_ID)
        } else {
            @Suppress("DEPRECATION")
            Notification.Builder(this)
        }
        return builder
            .setContentTitle(title)
            .setContentText(detail)
            .setSmallIcon(R.mipmap.ic_launcher)
            .setOngoing(true)
            .setProgress(100, progress.coerceIn(0, 100), progress <= 0)
            .build()
    }

    private fun registerThermalGuard() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            val pm = getSystemService(Context.POWER_SERVICE) as PowerManager
            currentThermalLevel = pm.currentThermalStatus
            val listener = PowerManager.OnThermalStatusChangedListener { status ->
                currentThermalLevel = status
            }
            thermalListener = listener
            pm.addThermalStatusListener(listener)
        }
    }

    private fun unregisterThermalGuard() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            val pm = getSystemService(Context.POWER_SERVICE) as PowerManager
            thermalListener?.let { pm.removeThermalStatusListener(it) }
            thermalListener = null
        }
    }
}
