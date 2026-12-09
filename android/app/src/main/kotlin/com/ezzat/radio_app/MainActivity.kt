package com.ezzat.radio_app

import android.Manifest
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Intent
import android.net.Uri
import android.content.pm.PackageManager
import android.os.Build
import com.ryanheise.audioservice.AudioServiceActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

// audio_service needs its own Activity base class for background playback.
class MainActivity : AudioServiceActivity() {

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "radio/system")
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    // Android 13+: runtime permission for the player notification.
                    "requestNotifications" -> {
                        if (Build.VERSION.SDK_INT >= 33 &&
                            checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) !=
                            PackageManager.PERMISSION_GRANTED
                        ) {
                            requestPermissions(
                                arrayOf(Manifest.permission.POST_NOTIFICATIONS), 1001
                            )
                        }
                        result.success(null)
                    }
                    // Our own process's log, for the in-app diagnostics screen.
                    "logcat" -> {
                        Thread {
                            val text = try {
                                val p = Runtime.getRuntime().exec(
                                    arrayOf("logcat", "-d", "-t", "600", "--pid=${android.os.Process.myPid()}")
                                )
                                p.inputStream.bufferedReader().readText()
                            } catch (e: Exception) {
                                "logcat failed: $e"
                            }
                            runOnUiThread { result.success(text) }
                        }.start()
                    }
                    // "New version available" notification; tap opens the APK link.
                    "notifyUpdate" -> {
                        val ctx = applicationContext
                        val url = call.argument<String>("url") ?: ""
                        val nm = ctx.getSystemService(NOTIFICATION_SERVICE) as NotificationManager
                        if (Build.VERSION.SDK_INT >= 26) {
                            nm.createNotificationChannel(
                                NotificationChannel("updates", "تحديثات التطبيق",
                                    NotificationManager.IMPORTANCE_DEFAULT)
                            )
                        }
                        val pi = PendingIntent.getActivity(
                            ctx, 2001,
                            Intent(Intent.ACTION_VIEW, Uri.parse(url))
                                .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK),
                            PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT
                        )
                        @Suppress("DEPRECATION")
                        val b = if (Build.VERSION.SDK_INT >= 26)
                            Notification.Builder(ctx, "updates") else Notification.Builder(ctx)
                        b.setSmallIcon(R.drawable.ic_stat_radio)
                            .setContentTitle(call.argument<String>("title"))
                            .setContentText(call.argument<String>("text"))
                            .setContentIntent(pi)
                            .setAutoCancel(true)
                        nm.notify(2001, b.build())
                        result.success(null)
                    }
                    else -> result.notImplemented()
                }
            }
    }
}
