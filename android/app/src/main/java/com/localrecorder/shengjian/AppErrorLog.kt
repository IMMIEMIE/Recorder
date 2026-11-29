package com.localrecorder.shengjian

import android.content.Context
import android.os.Handler
import android.os.Looper
import com.localrecorder.diagnostics.ErrorLogEntry
import com.localrecorder.diagnostics.ErrorLogEvent
import com.localrecorder.diagnostics.ErrorLogStore
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import java.io.File
import java.util.concurrent.Executors

/**
 * The local error log (docs/ERROR-LOG.md) in `filesDir/logs/`, excluded from backup and device transfer.
 * All file work runs on one background thread; callbacks and [count] are delivered on the main thread.
 */
class AppErrorLog(context: Context) {
    private val executor = Executors.newSingleThreadExecutor { Thread(it, "error-log").apply { isDaemon = true } }
    private val main = Handler(Looper.getMainLooper())
    private val _count = MutableStateFlow(0)
    val count: StateFlow<Int> = _count.asStateFlow()
    private lateinit var store: ErrorLogStore

    init {
        val directory = File(context.filesDir, "logs")
        val version = try {
            context.packageManager.getPackageInfo(context.packageName, 0).versionName.orEmpty()
        } catch (_: Exception) {
            ""
        }
        executor.execute {
            // Opening the store prunes expired days (the launch pruning point).
            store = ErrorLogStore(directory, System::currentTimeMillis, version)
            publish(store.count())
        }
    }

    fun record(event: ErrorLogEvent) = executor.execute {
        if (store.record(event)) publish(store.count())
    }

    /** Prunes, then reads the newest entries first (the viewer opening is a pruning point). */
    fun load(done: (List<ErrorLogEntry>) -> Unit) = executor.execute {
        val entries = store.entries()
        val total = store.count()
        main.post {
            _count.value = total
            done(entries)
        }
    }

    fun clear(done: () -> Unit) = executor.execute {
        store.clear()
        main.post {
            _count.value = 0
            done()
        }
    }

    private fun publish(total: Int) = main.post { _count.value = total }
}
