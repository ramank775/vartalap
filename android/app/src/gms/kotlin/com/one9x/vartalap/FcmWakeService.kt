package com.one9x.vartalap

import android.os.Handler
import android.util.Log
import android.os.Looper
import android.os.SystemClock
import com.google.firebase.messaging.FirebaseMessagingService
import com.google.firebase.messaging.RemoteMessage
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import org.unifiedpush.flutter.connector.Call
import org.unifiedpush.flutter.connector.PLUGIN_ARG_INSTANCE
import org.unifiedpush.flutter.connector.PLUGIN_ARG_MESSAGE_CONTENT
import org.unifiedpush.flutter.connector.PLUGIN_ARG_MESSAGE_DECRYPTED
import org.unifiedpush.flutter.connector.PLUGIN_CALL_MESSAGE
import org.unifiedpush.flutter.connector.Plugin

/**
 * Decision 209: an FCM wake takes the path a UnifiedPush message does
 * (the plugin's UnifiedPushService.onMessage), so the Dart side has one
 * wake handler: start the background engine if the app is not running,
 * then hand the plugin a message. The wake carries nothing else. Most of
 * them need no engine at all ([PushInbox.withoutEngine]).
 */
class FcmWakeService : FirebaseMessagingService() {
    override fun onMessageReceived(message: RemoteMessage) {
        // Priority 2 sent as 1: Google downgraded our high-priority wakes,
        // which it does to apps whose wakes end without a notification
        // (decision 212). `adb logcat -s VartalapPush` shows it.
        Log.i("VartalapPush", "wake: priority ${message.priority} sent as " +
            "${message.originalPriority}, ${System.currentTimeMillis() - message.sentTime} ms after send")
        PushInbox.received(message.sentTime)
        val came = SystemClock.elapsedRealtime()
        if (PushInbox.withoutEngine(this)) return
        val done = CountDownLatch(1)
        PushInbox.wakeDone = done
        Handler(Looper.getMainLooper()).post {
            PushInbox.ensureReader(applicationContext)
            Plugin.calls.tryEmit(
                Call(
                    PLUGIN_CALL_MESSAGE,
                    mapOf(
                        PLUGIN_ARG_INSTANCE to "default",
                        PLUGIN_ARG_MESSAGE_CONTENT to ByteArray(0),
                        PLUGIN_ARG_MESSAGE_DECRYPTED to true
                    )
                )
            )
        }
        // Keeps this service, and so the process, alive while the Dart wake
        // pulls (5 s budget), posts notifications and sends the receipts, so
        // Android does not freeze it halfway. No longer than that: Firebase
        // hands over one message at a time, so the next one waits for this.
        // A fixed 9 s here made each further message to a closed app, and
        // its double tick, up to 9 s late.
        // What the try without an engine took counts, but for the 5 s the
        // app's own fetch may need.
        val took = SystemClock.elapsedRealtime() - came
        done.await(maxOf(5000, 9000 - took), TimeUnit.MILLISECONDS)
    }

    // ponytail: a rotated token is posted on the next app start
    // (PushService.refresh); until then the server's push gets 404 and
    // drops the old one. Post it from here if that gap shows.
    override fun onNewToken(token: String) {}
}
