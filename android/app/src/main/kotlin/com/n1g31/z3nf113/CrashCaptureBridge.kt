package com.n1g31.z3nf113

import android.content.Context
import android.os.Environment
import android.util.Log
import java.io.File
import xcrash.XCrash

/**
 * Local native crash capture (xCrash). Tombstones are written to
 * `Z3nF113/crash` on the device only; nothing is uploaded.
 *
 * Called from `MainActivity.onCreate` before `super` so crashes during engine
 * startup / libflutter.so loading are captured as well.
 */
object CrashCaptureBridge {
    private const val TAG = "CrashCaptureBridge"

    fun init(context: Context) {
        try {
            val logDir = File(Environment.getExternalStorageDirectory(), "Z3nF113/crash")
            if (!logDir.exists()) logDir.mkdirs()
            XCrash.init(
                context.applicationContext,
                XCrash.InitParameters()
                    .setLogDir(logDir.absolutePath)
                    .setAnrCheckProcessState(false)
                    .setNativeDumpAllThreads(true)
                    .setNativeDumpAllThreadsCountMax(50)
                    // ART abort dumps are long; 200 lines would cut off the root cause
                    // (e.g. JNI DETECTED ERROR) at the top, so keep 1000.
                    .setNativeLogcatMainLines(1000)
                    .setJavaLogcatMainLines(1000),
            )
        } catch (t: Throwable) {
            Log.e(TAG, "xCrash init failed", t)
        }
    }
}
