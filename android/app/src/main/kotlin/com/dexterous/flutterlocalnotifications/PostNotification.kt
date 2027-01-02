package com.dexterous.flutterlocalnotifications

import android.content.Context
import android.content.Intent
import com.dexterous.flutterlocalnotifications.models.NotificationDetails

/**
 * The plugin's `show` without Flutter, so a push wake's notifications are the
 * app's own, buttons and all. In the plugin's package because it keeps this to
 * itself. [arguments]: what Dart would hand it.
 */
fun postNotification(context: Context, arguments: Map<String, Any?>) =
    FlutterLocalNotificationsPlugin.showNotification(context, NotificationDetails.from(arguments))

/** A notification's button: its id, the chat, and what was typed. */
class Tap(val action: String?, val channel: String?, val input: String?)

/** Null: not a button (a notification swiped away). */
fun tapped(intent: Intent): Tap? {
    if (intent.action != ActionBroadcastReceiver.ACTION_TAPPED) return null
    val said = FlutterLocalNotificationsPlugin.extractNotificationResponseMap(intent)
    return Tap(said["actionId"] as String?, said["payload"] as String?, said["input"] as String?)
}
