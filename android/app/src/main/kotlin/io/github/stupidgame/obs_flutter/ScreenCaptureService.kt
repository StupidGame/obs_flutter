package io.github.stupidgame.obs_flutter

import android.app.Activity
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Intent
import android.content.pm.ServiceInfo
import android.os.Build
import android.os.IBinder
import android.os.ResultReceiver

class ScreenCaptureService : Service() {
    override fun onBind(intent: Intent?): IBinder? = null

    @Suppress("DEPRECATION")
    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        val ready = intent?.getParcelableExtra<ResultReceiver>("ready")
        try {
            val channelId = "screen_capture"
            getSystemService(NotificationManager::class.java).createNotificationChannel(
                NotificationChannel(channelId, "画面キャプチャ", NotificationManager.IMPORTANCE_LOW),
            )
            val open = PendingIntent.getActivity(
                this, 0, Intent(this, MainActivity::class.java), PendingIntent.FLAG_IMMUTABLE,
            )
            val notification = Notification.Builder(this, channelId)
                .setSmallIcon(android.R.drawable.ic_menu_camera)
                .setContentTitle("OBS Flutter")
                .setContentText("画面キャプチャ中")
                .setContentIntent(open)
                .setOngoing(true)
                .build()
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                startForeground(
                    1,
                    notification,
                    ServiceInfo.FOREGROUND_SERVICE_TYPE_MEDIA_PROJECTION or
                        ServiceInfo.FOREGROUND_SERVICE_TYPE_MICROPHONE,
                )
            } else if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                startForeground(1, notification, ServiceInfo.FOREGROUND_SERVICE_TYPE_MEDIA_PROJECTION)
            } else {
                startForeground(1, notification)
            }
            ready?.send(Activity.RESULT_OK, null)
        } catch (_: Exception) {
            ready?.send(Activity.RESULT_CANCELED, null)
            stopSelf()
        }
        return START_NOT_STICKY
    }
}
