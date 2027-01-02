package com.one9x.vartalap

import android.content.Context
import android.os.Handler
import android.os.Looper
import androidx.work.ListenableWorker
import androidx.work.Worker
import androidx.work.WorkerFactory
import androidx.work.WorkerParameters
import dev.fluttercommunity.workmanager.BackgroundWorker
import java.util.concurrent.FutureTask
import java.util.concurrent.TimeUnit
import java.util.concurrent.TimeoutException

/** WorkManager makes its workers through this ([Application]). */
class Jobs : WorkerFactory() {
    override fun createWorker(context: Context, name: String, job: WorkerParameters): ListenableWorker? =
        if (name == BackgroundWorker::class.java.name) Job(context, job) else null
}

/**
 * The app's two background jobs (`backgroundJob` in lib/main.dart), by the core
 * in Rust. The plugin's own worker, which starts Flutter, does what that cannot.
 */
private class Job(context: Context, private val job: WorkerParameters) : Worker(context, job) {
    @Volatile
    private var flutter: BackgroundWorker? = null

    override fun doWork(): Result {
        // the app has its socket, and says itself what came
        if (PushInbox.onScreen) return Result.success()
        val what = when (job.inputData.getString(BackgroundWorker.DART_TASK_KEY)) {
            "send-queued" -> "send"
            "check-messages" -> "check"
            else -> null
        }
        val main = Handler(Looper.getMainLooper())
        val done = what?.let { NativeWake.job(applicationContext, it) }
        if (done != null) {
            main.post(PushInbox::stored)
            return if (done) Result.success() else Result.retry()
        }
        val start = FutureTask {
            BackgroundWorker(applicationContext, job).also { flutter = it }.startWork()
        }
        main.post(start)
        val end = start.get()
        // its end never comes once it is stopped
        while (!isStopped) {
            try {
                return end.get(1, TimeUnit.SECONDS)
            } catch (again: TimeoutException) {
            }
        }
        return Result.failure()
    }

    override fun onStopped() {
        flutter?.onStopped()
    }
}
