package com.opensesame.companion.ble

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
import androidx.core.app.NotificationCompat
import androidx.core.content.ContextCompat
import com.opensesame.companion.MainActivity
import com.opensesame.companion.R
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.flow.collectLatest
import kotlinx.coroutines.launch

/**
 * Foreground connectedDevice service keeping BLE proximity heartbeats alive reliably
 * across screen-off and Chinese Android OEM ROMs (Xiaomi / Huawei / OPPO / vivo).
 */
class SesameGuardService : Service() {
    private val serviceScope = CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate)
    private var collectorJob: Job? = null

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onCreate() {
        super.onCreate()
        createNotificationChannel()
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        if (!MultiComputerBleManager.hasBlePermissions(this)) {
            stopSelf()
            return START_NOT_STICKY
        }

        val ble = MultiComputerBleManager.getInstance(this)
        val initialNotif = buildNotification(ble.uiState.value)

        try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                startForeground(
                    NOTIFICATION_ID,
                    initialNotif,
                    ServiceInfo.FOREGROUND_SERVICE_TYPE_CONNECTED_DEVICE
                )
            } else {
                startForeground(NOTIFICATION_ID, initialNotif)
            }
        } catch (_: SecurityException) {
            stopSelf()
            return START_NOT_STICKY
        }

        ble.start()

        collectorJob?.cancel()
        collectorJob = serviceScope.launch {
            var lastText = ""
            ble.uiState.collectLatest { snap ->
                if (snap.pairedComputers.isEmpty()) {
                    stopSelf()
                    return@collectLatest
                }
                val summary = buildNotificationBody(snap)
                if (summary != lastText) {
                    lastText = summary
                    val nm = getSystemService(Context.NOTIFICATION_SERVICE) as? NotificationManager
                    nm?.notify(NOTIFICATION_ID, buildNotification(snap))
                }
            }
        }

        return START_STICKY
    }

    override fun onDestroy() {
        collectorJob?.cancel()
        serviceScope.cancel()
        super.onDestroy()
    }

    private fun createNotificationChannel() {
        val nm = getSystemService(Context.NOTIFICATION_SERVICE) as? NotificationManager ?: return
        val channel = NotificationChannel(
            CHANNEL_ID,
            "芝麻后台守护",
            NotificationManager.IMPORTANCE_LOW
        ).apply {
            description = "保持与已认主电脑的加密蓝牙近场守护连接"
            setShowBadge(false)
            enableLights(false)
            enableVibration(false)
        }
        nm.createNotificationChannel(channel)
    }

    private fun buildNotificationBody(snap: CompanionUiSnapshot): String {
        if (!snap.bluetoothEnabled) return "手机蓝牙已关闭，请开启蓝牙恢复守护"
        val connectedNames = snap.pairedComputers
            .filter { snap.liveStates[it.macId]?.isConnected == true }
            .map { it.macName }
        return if (connectedNames.isNotEmpty()) {
            "正在守护 ${connectedNames.joinToString("、")}"
        } else {
            "等待靠近 ${snap.pairedComputers.joinToString("、") { it.macName }}"
        }
    }

    private fun buildNotification(snap: CompanionUiSnapshot): Notification {
        val openIntent = Intent(this, MainActivity::class.java).apply {
            flags = Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_CLEAR_TOP
        }
        val pi = PendingIntent.getActivity(
            this,
            0,
            openIntent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
        )
        return NotificationCompat.Builder(this, CHANNEL_ID)
            .setSmallIcon(R.drawable.ic_stat_sesame)
            .setContentTitle("芝麻 · 近场加密守护中")
            .setContentText(buildNotificationBody(snap))
            .setContentIntent(pi)
            .setOngoing(true)
            .setSilent(true)
            .setPriority(NotificationCompat.PRIORITY_LOW)
            .build()
    }

    companion object {
        private const val CHANNEL_ID = "opensesame_guard_channel"
        private const val NOTIFICATION_ID = 1001

        fun startIfPermitted(context: Context) {
            if (!MultiComputerBleManager.hasBlePermissions(context)) return
            val ble = MultiComputerBleManager.getInstance(context)
            if (ble.uiState.value.pairedComputers.isEmpty()) return
            val intent = Intent(context, SesameGuardService::class.java)
            try {
                ContextCompat.startForegroundService(context, intent)
            } catch (_: Exception) {
            }
        }

        fun stop(context: Context) {
            context.stopService(Intent(context, SesameGuardService::class.java))
        }
    }
}
