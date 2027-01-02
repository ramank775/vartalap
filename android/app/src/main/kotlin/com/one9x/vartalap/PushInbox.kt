package com.one9x.vartalap

import android.content.Context
import android.os.Handler
import android.os.Looper
import android.os.Process
import android.os.SystemClock
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.embedding.engine.dart.DartExecutor
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel
import java.io.Serializable
import java.util.concurrent.CountDownLatch
import kotlin.concurrent.thread
import org.unifiedpush.android.connector.FailedReason
import org.unifiedpush.android.connector.PushService
import org.unifiedpush.android.connector.data.PushEndpoint
import org.unifiedpush.android.connector.data.PushMessage
import org.unifiedpush.flutter.connector.*

/**
 * Every push event (FCM or a UnifiedPush app) that is not dealt with here
 * ([withoutEngine]) goes into the push plugin's
 * one inbox, `Plugin.calls`, read by the engine whose Dart side
 * initialized the plugin last (unifiedpush_android 3.5.0). Once that
 * engine is gone (the app's, after its activity finishes) nobody reads it,
 * and the plugin starts a new engine only for the first event of a
 * process. So before each event: if nobody reads the inbox, start our wake
 * engine; the inbox replays what it holds once that engine initializes.
 *
 * A WorkManager job's engine never initializes push (`initializeApp`
 * `pushEvents: false`), so it never takes the inbox.
 */
object PushInbox {
    private var wake: FlutterEngine? = null
    private var wakeStartedAt = 0L

    /** The last wake for the tester log, ms since 1970: when Google took it
     *  (0: not Google's) and when it got here. */
    @Volatile
    private var sentAt = 0L

    @Volatile
    private var receivedAt = 0L

    fun received(sent: Long = 0) {
        sentAt = sent
        receivedAt = System.currentTimeMillis()
    }

    fun arrived() = "sent=$sentAt received=$receivedAt"

    /** What happened before Dart could log anything: `PushService.logWake`. */
    private fun times(): String {
        val boot = System.currentTimeMillis() - SystemClock.elapsedRealtime()
        return "${arrived()} " +
            "process=${boot + Process.getStartElapsedRealtime()} engine=${boot + wakeStartedAt}"
    }

    /** Set while a wake is waited for (FcmWakeService). */
    @Volatile
    var wakeDone: CountDownLatch? = null

    /** Dart says it is done with a wake (`PluginUnifiedPush.wakeDone`), or
     *  asks for its [times]. */
    fun listen(messenger: BinaryMessenger) =
        MethodChannel(messenger, "vartalap/wake").apply {
            setMethodCallHandler { call, result ->
                if (call.method == "times") {
                    result.success(times())
                } else {
                    wakeDone?.countDown()
                    result.success(null)
                }
            }
        }

    /** The app's own engine, once it has a screen. */
    @Volatile
    private var app: MethodChannel? = null

    fun listenApp(messenger: BinaryMessenger) {
        app = listen(messenger)
    }

    /** Set by MainActivity. */
    @Volatile
    var onScreen = false

    /** A wake or a button stored something: the app, if it runs, may have read
     *  its database before. Main thread only. */
    fun stored() {
        app?.invokeMethod("stored", null)
    }

    /** Has the app do what a notification's button says. [taken]: whether it
     *  will, once; false too for no word from it. Main thread only. */
    fun toApp(action: String, channel: String, reply: String?, taken: (Boolean) -> Unit) {
        var said = false
        fun say(it: Boolean) {
            if (!said) taken(it)
            said = true
        }
        Handler(Looper.getMainLooper()).postDelayed({ say(false) }, 2000)
        val app = app ?: return say(false)
        app.invokeMethod("act", listOf(action, channel, reply), object : MethodChannel.Result {
            override fun success(result: Any?) = say(result == true)
            override fun error(code: String, message: String?, details: Any?) = say(false)
            override fun notImplemented() = say(false)
        })
    }

    /**
     * Deals with a wake without Flutter ([NativeWake]) if no engine is there to:
     * one that runs already is as quick, and the app on screen shows what came.
     * False: an engine has to. Not on the main thread, which it would block.
     */
    fun withoutEngine(context: Context): Boolean {
        if (Plugin.calls.subscriptionCount.value > 0) return false
        val done = NativeWake.run(context.applicationContext) ?: return false
        Handler(Looper.getMainLooper()).post {
            // the app may have been opened meanwhile, and not know of it
            stored()
            if (done.media.length() > 0) ensureReader(context, "--gallery=${done.media}")
        }
        return true
    }

    /** Main thread only. [work]: something for the engine to do, if it is
     *  started for it. */
    fun ensureReader(context: Context, work: String? = null) {
        if (Plugin.calls.subscriptionCount.value > 0) return
        val now = SystemClock.elapsedRealtime()
        // ponytail: a wake engine still starting reads nothing yet; 30 s for
        // its Dart side to initialize before it counts as gone.
        if (wake != null && now - wakeStartedAt < 30_000) return
        // An earlier wake engine that lost the inbox to the app's engine,
        // since gone: it reads nothing and never will again.
        wake?.destroy()
        wake = FlutterEngine(context.applicationContext).apply {
            localizationPlugin.sendLocalesToFlutter(context.resources.configuration)
            // A contact's "turn on my live location" arrives on a wake.
            LiveLocationService.register(this, context)
            // A photo that comes goes to the gallery (Media visibility).
            MethodChannel(dartExecutor.binaryMessenger, "vartalap/media").setMethodCallHandler {
                call, result -> MediaPrep.handle(context.applicationContext, call, result)
            }
            listen(dartExecutor.binaryMessenger)
            dartExecutor.executeDartEntrypoint(
                DartExecutor.DartEntrypoint.createDefault(),
                listOfNotNull("--unifiedpush-bg", work)
            )
        }
        wakeStartedAt = now
    }
}

/**
 * The service for UnifiedPush apps (foss builds). The plugin's own starts an
 * engine as soon as it is created; this one tries without first
 * ([PushInbox.withoutEngine]), and else makes sure the inbox has a reader
 * before each event it hands on, in the plugin's words. Replaces the plugin's
 * in AndroidManifest.xml.
 */
class WakePushService : PushService() {
    private fun handOn(method: String, instance: String, vararg data: Pair<String, Serializable?>) {
        Handler(Looper.getMainLooper()).post {
            PushInbox.ensureReader(this)
            // never suspends: the inbox keeps the last 20 for a reader to come
            Plugin.calls.tryEmit(Call(method, mapOf(PLUGIN_ARG_INSTANCE to instance, *data)))
        }
    }

    override fun onMessage(message: PushMessage, instance: String) {
        PushInbox.received()
        thread {
            if (PushInbox.withoutEngine(this)) return@thread
            handOn(
                PLUGIN_CALL_MESSAGE, instance,
                PLUGIN_ARG_MESSAGE_CONTENT to message.content,
                PLUGIN_ARG_MESSAGE_DECRYPTED to message.decrypted
            )
        }
    }

    override fun onNewEndpoint(endpoint: PushEndpoint, instance: String) = handOn(
        PLUGIN_CALL_NEW_ENDPOINT, instance,
        PLUGIN_ARG_ENDPOINT_URL to endpoint.url,
        PLUGIN_ARG_ENDPOINT_KEY_PUBKEY to endpoint.pubKeySet?.pubKey,
        PLUGIN_ARG_ENDPOINT_KEY_AUTH to endpoint.pubKeySet?.auth,
        PLUGIN_ARG_ENDPOINT_TEMP to endpoint.temporary
    )

    override fun onRegistrationFailed(reason: FailedReason, instance: String) =
        handOn(PLUGIN_CALL_REGISTRATION_FAILED, instance, PLUGIN_ARG_REASON to reason.name)

    override fun onUnregistered(instance: String) =
        handOn(PLUGIN_CALL_UNREGISTERED, instance)

    override fun onTempUnavailable(instance: String) =
        handOn(PLUGIN_CALL_TEMP_UNAVAILABLE, instance)
}
