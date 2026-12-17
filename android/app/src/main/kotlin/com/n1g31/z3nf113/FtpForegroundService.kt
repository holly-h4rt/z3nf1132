package com.n1g31.z3nf113

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.os.Build
import android.os.IBinder
import io.flutter.plugin.common.MethodChannel

class FtpForegroundService : Service() {
    companion object {
        private const val CHANNEL_ID = "ftp_server_channel"
        private const val NOTIFICATION_ID = 1002

        /**
         * Dart side FTP channel. When the system calls onTimeout due to the expiration of the dataSync 6-hour quota,
         * First, return Dart to close the real FTP socket, and then remove the notification + stopSelf (issue #92).
         * Assigned by MainActivity after the engine is ready.
         */
        @Volatile
        var timeoutChannel: MethodChannel? = null
    }

    override fun onCreate() {
        super.onCreate()
        createNotificationChannel()
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        // Compatible with callers stopped via startService(action=stop)
        if (intent?.getStringExtra("action") == "stop") {
            shutdown()
            return START_NOT_STICKY
        }

        val ip = intent?.getStringExtra("ip") ?: "127.0.0.1"
        val port = intent?.getIntExtra("port", 9999) ?: 9999
        val title = intent?.getStringExtra("title") ?: "Z3nF113 FTP Server"
        val contentText = intent?.getStringExtra("contentText") ?: "Running at ftp://$ip:$port"

        val notificationIntent = Intent(this, MainActivity::class.java).apply {
            this.setFlags(Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_CLEAR_TOP)
        }

        val pendingIntent = PendingIntent.getActivity(
            this,
            0,
            notificationIntent,
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M)
                PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT
            else
                PendingIntent.FLAG_UPDATE_CURRENT
        )

        val iconResId = resources.getIdentifier("ic_launcher", "mipmap", packageName).let {
            if (it != 0) it else android.R.drawable.ic_dialog_info
        }

        val builder = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            Notification.Builder(this, CHANNEL_ID)
        } else {
            @Suppress("DEPRECATION")
            Notification.Builder(this)
        }

        val notification = builder
            .setContentTitle(title)
            .setContentText(contentText)
            .setSmallIcon(iconResId)
            .setContentIntent(pendingIntent)
            .setOngoing(true)
            .build()

        startForeground(NOTIFICATION_ID, notification)

        // issue #92: Android 15+/target 35 onwards dataSync foreground service runs in the background every 24 hours
        // After a total of 6 hours, the system will ask you to stop. You must stopSelf within a few seconds in onTimeout, otherwise
        // The system throws ForegroundServiceDidNotStopInTimeException and kills the process directly.
        // The socket of FTP is on the Dart side. Rebuilding the service after the process is killed will only leave a "ghost notification".
        // Therefore it is no longer STICKY and must be re-enabled by the user.
        return START_NOT_STICKY
    }

    /**
     * API 35+ system callbacks (lower versions will never be called, no version judgment is required).
     * DataSync type 6-hour quota expires: first notify Dart to shut down the FTP service,
     * Then remove the notification + stopSelf immediately to avoid being hard killed by the system.
     */
    override fun onTimeout(startId: Int, reason: Int) {
        try {
            timeoutChannel?.invokeMethod("onServiceTimeout", mapOf("reason" to reason))
        } catch (_: Exception) {
        }
        shutdown(startId)
    }

    private fun shutdown(startId: Int? = null) {
        try {
            stopForeground(STOP_FOREGROUND_REMOVE)
        } catch (_: Exception) {
        }
        if (startId != null) {
            stopSelf(startId)
        } else {
            stopSelf()
        }
    }

    override fun onDestroy() {
        // Any destruction path must remove the foreground notification, otherwise the system will think that the service is still running.
        try {
            stopForeground(STOP_FOREGROUND_REMOVE)
        } catch (_: Exception) {
        }
        super.onDestroy()
    }

    override fun onBind(intent: Intent?): IBinder? {
        return null
    }

    private fun createNotificationChannel() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            val name = "Z3nF113 FTP Server"
            val descriptionText = "Z3nF113 FTP Service"
            val importance = NotificationManager.IMPORTANCE_LOW
            val channel = NotificationChannel(CHANNEL_ID, name, importance).apply {
                description = descriptionText
                setShowBadge(false)
            }
            val notificationManager = getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
            notificationManager.createNotificationChannel(channel)
        }
    }
}