package com.fluttercandies.photo_manager.permission

import android.app.Activity
import android.app.Application
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Build
import android.provider.MediaStore
import android.provider.Settings
import androidx.core.content.PermissionChecker
import androidx.core.content.PermissionChecker.PERMISSION_GRANTED
import com.fluttercandies.photo_manager.core.entity.PermissionResult
import com.fluttercandies.photo_manager.util.LogUtils
import com.fluttercandies.photo_manager.util.ResultHandler

class PermissionsUtils {
    /** Activity used to request permissions */
    private var mActivity: Activity? = null

    private var context: Application? = null

    /** Is requesting permission */
    var isRequesting = false
        private set

    private val delegate: PermissionDelegate = PermissionDelegate.create()

    /**
     * List of permissions that need to be applied for
     */
    private val needToRequestPermissionsList: MutableList<String> = ArrayList()

    /**
     * List of permissions denied authorization
     */
    private val deniedPermissionsList: MutableList<String> = ArrayList()

    /**
     * List of allowed permissions
     */
    private val grantedPermissionsList: MutableList<String> = ArrayList()

    /**
     * Authorization listening callback
     */
    var permissionsListener: PermissionsListener? = null

    /**
     * Set the Activity used for permission operations
     *
     * @param activity Activity used for permission operations
     * @return This [PermissionsUtils] instance, for chaining
     */
    fun withActivity(activity: Activity?): PermissionsUtils {
        mActivity = activity
        context = activity?.application
        return this
    }

    fun getActivity(): Activity? {
        return mActivity
    }

    fun setListener(listener: PermissionsListener?): PermissionsUtils {
        permissionsListener = listener
        return this
    }

    /**
     * Request permissions without a denial dialog
     *
     * @param applicationContext [Application.getApplicationContext]
     * @param requestType type of request, see [com.fluttercandies.photo_manager.core.utils.RequestTypeUtils]
     * @param mediaLocation Whether to request media location permission.
     *
     * @return This [PermissionsUtils] instance, for chaining
     */
    fun requestPermission(
        applicationContext: Context,
        requestType: Int,
        mediaLocation: Boolean,
    ): PermissionsUtils {
        delegate.requestPermission(
            this,
            applicationContext,
            requestType,
            mediaLocation,
        )
        return this
    }

    /**
     * Wrapper for [PermissionChecker.checkCallingOrSelfPermission]
     */
    fun checkCallingOrSelfPermission(permission: String): Boolean {
        if (context == null) {
            throw NullPointerException("Context for the permission request is not exist.")
        }
        return PERMISSION_GRANTED == PermissionChecker.checkCallingOrSelfPermission(
            context!!,
            permission
        )
    }

    /**
     * Handle the permission result
     * Some ROMs handle permissions specially: after the first denial, no second prompt appears (or there is no "don't ask again"), so a denial immediately invokes onDenied.
     *
     * @param requestCode Request code used when requesting permissions
     * @param permissions Array of requested permissions
     * @param grantResults Permission grant results
     * @return This [PermissionsUtils] instance, for chaining
     */
    fun dealResult(
        requestCode: Int,
        permissions: Array<String>,
        grantResults: IntArray
    ): PermissionsUtils {
        if (requestCode == PermissionDelegate.CODE_REQUEST || requestCode == PermissionDelegate.CODE_REQUEST_LIMITED) {
            for (i in permissions.indices) {
                LogUtils.info("Returned permissions: " + permissions[i])
                if (grantResults[i] == PackageManager.PERMISSION_DENIED) {
                    deniedPermissionsList.add(permissions[i])
                } else if (grantResults[i] == PackageManager.PERMISSION_GRANTED) {
                    grantedPermissionsList.add(permissions[i])
                }
            }

            LogUtils.debug("dealResult: ")
            LogUtils.debug("  permissions: $permissions")
            LogUtils.debug("  grantResults: $grantResults")
            LogUtils.debug("  deniedPermissionsList: $deniedPermissionsList")
            LogUtils.debug("  grantedPermissionsList: $grantedPermissionsList")

            if (delegate.isHandlePermissionResult()) {
                delegate.handlePermissionResult(
                    this,
                    context!!,
                    permissions,
                    grantResults,
                    needToRequestPermissionsList,
                    deniedPermissionsList,
                    grantedPermissionsList,
                    requestCode,
                )
            } else {
                if (deniedPermissionsList.isNotEmpty()) {
                    // Notify the listener that the user denied permission
                    permissionsListener!!.onDenied(
                        deniedPermissionsList,
                        grantedPermissionsList,
                        needToRequestPermissionsList
                    )
                } else {
                    // Notify the listener that the user granted permission
                    permissionsListener!!.onGranted(needToRequestPermissionsList)
                }
            }
        }
        resetStatus()
        isRequesting = false
        return this
    }

    /**
     * Reset state
     */
    private fun resetStatus() {
        if (deniedPermissionsList.isNotEmpty()) deniedPermissionsList.clear()
        if (needToRequestPermissionsList.isNotEmpty()) needToRequestPermissionsList.clear()
    }

    /**
     * Jump to the application settings interface
     *
     * @param context context
     */
    fun getAppDetailSettingIntent(context: Context?) {
        val localIntent = Intent()
        localIntent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
        localIntent.addFlags(Intent.FLAG_ACTIVITY_NO_HISTORY)
        localIntent.addFlags(Intent.FLAG_ACTIVITY_EXCLUDE_FROM_RECENTS)
        localIntent.addCategory(Intent.CATEGORY_DEFAULT)
        localIntent.action = "android.settings.APPLICATION_DETAILS_SETTINGS"
        localIntent.data = Uri.fromParts("package", context!!.packageName, null)
        context.startActivity(localIntent)
    }

    fun haveLocationPermission(applicationContext: Context): Boolean {
        return delegate.haveMediaLocation(applicationContext)
    }

    fun setNeedToRequestPermissionsList(permission: MutableList<String>) {
        needToRequestPermissionsList.clear()
        needToRequestPermissionsList.addAll(permission)
    }

    fun presentLimited(type: Int, resultHandler: ResultHandler) {
        delegate.presentLimited(this, context!!, type, resultHandler)
    }

    /**
     * Whether the app currently holds the special MANAGE_MEDIA permission.
     *
     * Available on Android 12 (API 31) and above; returns false on older
     * versions. When granted, MediaStore create*Request intents (delete,
     * trash, favorite, write) skip the system confirmation dialog.
     */
    fun canManageMedia(applicationContext: Context): Boolean {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.S) {
            return false
        }
        return MediaStore.canManageMedia(applicationContext)
    }

    /**
     * Opens the system Settings page where the user can toggle the
     * MANAGE_MEDIA permission for this app. No-op on Android below 12.
     *
     * Returns true if the intent was launched. Callers should re-check
     * [canManageMedia] after the user returns from Settings.
     */
    fun requestManageMedia(applicationContext: Context): Boolean {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.S) {
            return false
        }
        val intent = Intent(Settings.ACTION_REQUEST_MANAGE_MEDIA).apply {
            data = Uri.fromParts("package", applicationContext.packageName, null)
            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
        }
        val target = mActivity ?: applicationContext
        return try {
            target.startActivity(intent)
            true
        } catch (e: Exception) {
            LogUtils.error("Failed to launch ACTION_REQUEST_MANAGE_MEDIA", e)
            false
        }
    }

    fun getAuthValue(requestType: Int, mediaLocation: Boolean): PermissionResult {
        return delegate.getAuthValue(context!!, requestType, mediaLocation)
    }
}
