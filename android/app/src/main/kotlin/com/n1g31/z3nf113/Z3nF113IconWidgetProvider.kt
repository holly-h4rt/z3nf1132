package com.n1g31.z3nf113

import android.app.PendingIntent
import android.appwidget.AppWidgetManager
import android.appwidget.AppWidgetProvider
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.os.Build
import android.widget.RemoteViews
import java.io.File

/**
 * 1×1 launcher widget: uses a user-imported image as the home-screen icon;
 * tapping it launches the app.
 *
 * Why a widget instead of replacing the main icon:
 * Android's home-screen launcher icon must be a **compile-time resource**
 * packed into the APK (`android:icon` can only reference a resource ID).
 * There is no public API that allows a runtime image to replace it.
 * Widgets are drawn by the launcher itself and the image is delivered via
 * RemoteViews, so any user picture can be shown — this is the only
 * universal way around the restriction (pinned Shortcuts are blocked on
 * some ROMs; widgets work on every launcher).
 */
class Z3nF113IconWidgetProvider : AppWidgetProvider() {

    override fun onUpdate(
        context: Context,
        appWidgetManager: AppWidgetManager,
        appWidgetIds: IntArray
    ) {
        for (appWidgetId in appWidgetIds) {
            appWidgetManager.updateAppWidget(appWidgetId, buildViews(context))
        }
    }

    companion object {
        /** Matches the storage convention used by Flutter's shared_preferences
         *  (file + key prefix). */
        private const val PREFS_NAME = "FlutterSharedPreferences"
        private const val PREF_KEY_CUSTOM_ICON_PATH = "flutter.custom_app_icon_path"

        /**
         * On the highest-density screens a 1×1 widget is ~240 px; 256 is
         * sharp enough and still far below the binder transaction limit
         * (~1 MB), so TransactionTooLargeException will not occur.
         */
        private const val IMAGE_SIZE = 256

        /**
         * Resolve the user-custom icon file:
         * Prefer the path saved by the Flutter side; if that is missing fall
         * back to the conventional directory so that when the widget is
         * launched alone by the system (process restart, Dart not yet
         * running) the image is still available.
         */
        fun resolveCustomIconFile(context: Context): File? {
            val saved = try {
                context.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
                    .getString(PREF_KEY_CUSTOM_ICON_PATH, null)
            } catch (e: Exception) {
                null
            }
            if (!saved.isNullOrEmpty()) {
                val file = File(saved)
                if (file.exists()) return file
            }
            val fallback = File(context.filesDir, "custom_icons/custom_app_icon.png")
            return if (fallback.exists()) fallback else null
        }

        fun buildViews(context: Context): RemoteViews {
            val views = RemoteViews(context.packageName, R.layout.widget_launcher_icon)

            resolveCustomIconFile(context)?.let { iconFile ->
                IconImageLoader.loadSquare(iconFile, IMAGE_SIZE)?.let { bitmap ->
                    views.setImageViewBitmap(R.id.widget_icon_image, bitmap)
                }
            }

            // Launch the app on click (API 31+ requires explicit mutability).
            val launchIntent = Intent(context, MainActivity::class.java).apply {
                action = Intent.ACTION_MAIN
                flags = Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_CLEAR_TOP
            }
            val pendingFlags = PendingIntent.FLAG_UPDATE_CURRENT or
                (if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) PendingIntent.FLAG_IMMUTABLE else 0)
            val pendingIntent = PendingIntent.getActivity(context, 0, launchIntent, pendingFlags)
            views.setOnClickPendingIntent(R.id.widget_icon_root, pendingIntent)

            return views
        }

        /** After the image is changed, refresh every instance of this widget
         *  already on the home screen. */
        fun refreshAll(context: Context) {
            try {
                val manager = AppWidgetManager.getInstance(context)
                val ids = manager.getAppWidgetIds(
                    ComponentName(context, Z3nF113IconWidgetProvider::class.java)
                )
                if (ids.isEmpty()) return
                val views = buildViews(context)
                for (id in ids) {
                    manager.updateAppWidget(id, views)
                }
            } catch (e: Exception) {
                e.printStackTrace()
            }
        }
    }
}
