package com.offline.interpreter.service

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Intent
import android.content.pm.ServiceInfo
import android.os.IBinder
import android.os.PowerManager
import androidx.core.app.NotificationCompat
import com.offline.interpreter.MainActivity
import kotlinx.coroutines.flow.MutableSharedFlow
import kotlinx.coroutines.flow.SharedFlow
import kotlinx.coroutines.flow.asSharedFlow

/**
 * 息屏保活前台服务（microphone | mediaPlayback）：
 * 支持通知栏一键「暂停 / 恢复」与「停止」盲操，并实时回传给 ViewModel。
 */
class TranslationForegroundService : Service() {

    enum class ControlAction { PAUSE, RESUME, STOP }

    companion object {
        const val CHANNEL_ID = "offline_interpreter_channel"
        const val NOTIFICATION_ID = 1001

        const val ACTION_START = "com.offline.interpreter.action.START"
        const val ACTION_UPDATE = "com.offline.interpreter.action.UPDATE"
        const val ACTION_PAUSE = "com.offline.interpreter.action.PAUSE"
        const val ACTION_RESUME = "com.offline.interpreter.action.RESUME"
        const val ACTION_STOP = "com.offline.interpreter.action.STOP"

        const val EXTRA_TARGET_LANG = "extra_target_lang"
        const val EXTRA_OUTPUT_MODE = "extra_output_mode"
        const val EXTRA_IS_PAUSED = "extra_is_paused"
        const val EXTRA_FROM_NOTIFICATION = "extra_from_notification"

        private val _controlEvents = MutableSharedFlow<ControlAction>(extraBufferCapacity = 8)
        val controlEvents: SharedFlow<ControlAction> = _controlEvents.asSharedFlow()
    }

    private var wakeLock: PowerManager.WakeLock? = null
    private var currentTargetLang: String = "中文"
    private var currentOutputMode: String = "仅字幕模式"
    private var isPaused: Boolean = false

    override fun onCreate() {
        super.onCreate()
        createNotificationChannel()
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        intent?.getStringExtra(EXTRA_TARGET_LANG)?.let { currentTargetLang = it }
        intent?.getStringExtra(EXTRA_OUTPUT_MODE)?.let { currentOutputMode = it }
        val fromNotification = intent?.getBooleanExtra(EXTRA_FROM_NOTIFICATION, false) == true

        when (intent?.action) {
            ACTION_STOP -> {
                if (fromNotification) {
                    _controlEvents.tryEmit(ControlAction.STOP)
                }
                releaseWakeLock()
                stopForeground(STOP_FOREGROUND_REMOVE)
                stopSelf()
                return START_NOT_STICKY
            }
            ACTION_PAUSE -> {
                isPaused = true
                if (fromNotification) {
                    _controlEvents.tryEmit(ControlAction.PAUSE)
                }
                releaseWakeLock()
                updateNotification()
            }
            ACTION_RESUME -> {
                isPaused = false
                if (fromNotification) {
                    _controlEvents.tryEmit(ControlAction.RESUME)
                }
                acquireWakeLock()
                startForegroundWithNotification()
            }
            ACTION_UPDATE -> {
                if (intent.hasExtra(EXTRA_IS_PAUSED)) {
                    isPaused = intent.getBooleanExtra(EXTRA_IS_PAUSED, isPaused)
                }
                updateNotification()
            }
            else -> {
                isPaused = intent?.getBooleanExtra(EXTRA_IS_PAUSED, false) == true
                acquireWakeLock()
                startForegroundWithNotification()
            }
        }
        return START_STICKY
    }

    override fun onDestroy() {
        releaseWakeLock()
        super.onDestroy()
    }

    override fun onBind(intent: Intent?): IBinder? = null

    private fun startForegroundWithNotification() {
        startForeground(
            NOTIFICATION_ID,
            buildNotification(),
            ServiceInfo.FOREGROUND_SERVICE_TYPE_MICROPHONE or
                ServiceInfo.FOREGROUND_SERVICE_TYPE_MEDIA_PLAYBACK
        )
    }

    private fun updateNotification() {
        val mgr = getSystemService(NotificationManager::class.java)
        mgr.notify(NOTIFICATION_ID, buildNotification())
    }

    private fun acquireWakeLock() {
        if (wakeLock?.isHeld == true) return
        val pm = getSystemService(POWER_SERVICE) as PowerManager
        wakeLock = pm.newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "OfflineInterpreter::TranslationLock")
            .apply { acquire(2 * 60 * 60 * 1000L) }
    }

    private fun releaseWakeLock() {
        wakeLock?.let {
            if (it.isHeld) it.release()
        }
        wakeLock = null
    }

    private fun createNotificationChannel() {
        val mgr = getSystemService(NotificationManager::class.java)
        val channel = NotificationChannel(
            CHANNEL_ID,
            "离线听译后台控制",
            NotificationManager.IMPORTANCE_LOW
        ).apply {
            description = "息屏或切后台时持续听译并提供快捷暂停与停止控制"
        }
        mgr.createNotificationChannel(channel)
    }

    private fun buildNotification(): Notification {
        val openIntent = PendingIntent.getActivity(
            this,
            0,
            Intent(this, MainActivity::class.java).apply {
                flags = Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_CLEAR_TOP
            },
            PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT
        )
        val toggleActionIntent = PendingIntent.getService(
            this,
            1,
            Intent(this, TranslationForegroundService::class.java).apply {
                action = if (isPaused) ACTION_RESUME else ACTION_PAUSE
                putExtra(EXTRA_FROM_NOTIFICATION, true)
            },
            PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT
        )
        val stopIntent = PendingIntent.getService(
            this,
            2,
            Intent(this, TranslationForegroundService::class.java).apply {
                action = ACTION_STOP
                putExtra(EXTRA_FROM_NOTIFICATION, true)
            },
            PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT
        )

        val title = if (isPaused) {
            "离线听译已暂停"
        } else {
            "离线听译中 · 自动识别 ➔ $currentTargetLang"
        }
        val content = if (isPaused) {
            "点击“恢复”继续听译，或点击“停止”结束会话"
        } else {
            "$currentOutputMode · 纯离线运行"
        }

        return NotificationCompat.Builder(this, CHANNEL_ID)
            .setContentTitle(title)
            .setContentText(content)
            .setSmallIcon(android.R.drawable.ic_btn_speak_now)
            .setOngoing(true)
            .setContentIntent(openIntent)
            .addAction(
                if (isPaused) android.R.drawable.ic_media_play else android.R.drawable.ic_media_pause,
                if (isPaused) "恢复" else "暂停",
                toggleActionIntent
            )
            .addAction(android.R.drawable.ic_menu_close_clear_cancel, "停止", stopIntent)
            .build()
    }
}
