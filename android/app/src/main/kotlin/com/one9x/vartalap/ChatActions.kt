package com.one9x.vartalap

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.os.Handler
import android.os.Looper
import androidx.annotation.RequiresApi
import androidx.core.app.AppComponentFactory
import com.dexterous.flutterlocalnotifications.ActionBroadcastReceiver
import com.dexterous.flutterlocalnotifications.tapped
import kotlin.concurrent.thread

/**
 * A chat notification's Mark as read and Reply. The plugin's own receiver, which
 * the buttons name, starts Flutter for each tap; this one stands in for it
 * ([Parts]). The app does it while it is on screen, or else the core in Rust
 * does. What neither can, the plugin's does as before.
 */
class ChatActions : ActionBroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        val tap = tapped(intent)
        val channel = tap?.channel
        val action = tap?.action
        if (channel == null || (action != "read" && action != "reply")) {
            return super.onReceive(context, intent)
        }
        val reply = if (action == "reply") tap.input ?: "" else null
        val pending = goAsync()
        val main = Handler(Looper.getMainLooper())
        // on the main thread, once
        fun end(done: Boolean) {
            if (!done) super.onReceive(context, intent)
            pending.finish()
        }
        if (PushInbox.onScreen) {
            PushInbox.toApp(action, channel, reply, ::end)
        } else {
            thread {
                val done = NativeWake.act(context.applicationContext, channel, reply)
                main.post {
                    if (done) PushInbox.stored()
                    end(done)
                }
            }
        }
    }
}

/** Android makes the app's receivers through this. Before Android 9 it does not
 *  ask, and the plugin's receiver stays. */
@RequiresApi(28)
class Parts : AppComponentFactory() {
    override fun instantiateReceiverCompat(loader: ClassLoader, name: String, intent: Intent?): BroadcastReceiver =
        if (name == ActionBroadcastReceiver::class.java.name) {
            ChatActions()
        } else {
            super.instantiateReceiverCompat(loader, name, intent)
        }
}
