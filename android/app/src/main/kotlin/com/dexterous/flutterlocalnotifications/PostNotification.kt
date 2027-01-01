package com.dexterous.flutterlocalnotifications

import android.content.Context
import com.dexterous.flutterlocalnotifications.models.NotificationDetails

/**
 * The plugin's `show` without Flutter, so a push wake's notifications are the
 * app's own, buttons and all. In the plugin's package because it keeps this to
 * itself. [arguments]: what Dart would hand it.
 */
fun postNotification(context: Context, arguments: Map<String, Any?>) =
    FlutterLocalNotificationsPlugin.showNotification(context, NotificationDetails.from(arguments))
