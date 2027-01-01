package com.one9x.vartalap

import android.Manifest
import android.content.ClipData
import android.content.ActivityNotFoundException
import android.content.Intent
import android.content.pm.PackageManager
import android.graphics.drawable.ColorDrawable
import android.location.LocationManager
import android.net.Uri
import android.os.Bundle
import android.os.CancellationSignal
import android.os.PowerManager
import android.provider.CalendarContract
import android.provider.ContactsContract
import android.provider.Settings
import android.provider.Telephony
import android.telephony.TelephonyManager
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import androidx.core.content.ContextCompat
import androidx.core.content.FileProvider
import androidx.core.location.LocationManagerCompat
import java.io.File
import kotlin.concurrent.thread

class MainActivity: FlutterActivity() {
    private var share: MethodChannel? = null

    override fun onCreate(savedInstanceState: Bundle?) {
        thread { NativeWake.fetch(applicationContext) }
        super.onCreate(savedInstanceState)
        SharedFiles.start(this, if (savedInstanceState == null) intent else null)
    }

    override fun onStart() {
        super.onStart()
        PushInbox.onScreen = true
    }

    override fun onStop() {
        PushInbox.onScreen = false
        super.onStop()
    }

    // A share while we run (ShareActivity): Dart comes to take it.
    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        if (SharedFiles.offer(intent)) share?.invokeMethod("ready", null)
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        val messenger = flutterEngine.dartExecutor.binaryMessenger
        // Share-to: what another app shared, copied for Dart (SharedFiles.kt).
        share = MethodChannel(messenger, "vartalap/share").apply {
            setMethodCallHandler { call, result ->
                if (call.method == "unpack") {
                    WhatsAppExport.unpack(this@MainActivity, call, result) { invokeMethod("unpacked", it) }
                } else {
                    SharedFiles.take(this@MainActivity, call, result)
                }
            }
        }
        // Live location: start the sharing service, hear what it changed.
        LiveLocationService.register(flutterEngine, this)
        // What a crash report says of the phone (lib/services/crash_reports.dart).
        MethodChannel(messenger, "vartalap/crash")
            .setMethodCallHandler { _, result ->
                result.success(mapOf(
                    "android" to "${android.os.Build.VERSION.RELEASE} (API ${android.os.Build.VERSION.SDK_INT})",
                    "model" to "${android.os.Build.MANUFACTURER} ${android.os.Build.MODEL}"
                ))
            }
        // OTP device attestation (decision 278, KeyAttestation.kt).
        MethodChannel(messenger, "vartalap/attest")
            .setMethodCallHandler { call, result ->
                KeyAttestation.handle(call.method, call.arguments as ByteArray, result)
            }
        // SIM country for the phone screen's default country; needs no permission.
        MethodChannel(messenger, "vartalap/sim")
            .setMethodCallHandler { _, result ->
                val tm = getSystemService(TELEPHONY_SERVICE) as TelephonyManager
                result.success(tm.simCountryIso.ifEmpty { tm.networkCountryIso })
            }
        // The push chooser: is Google push possible (gms build with Play
        // services), and what is a distributor called. Distributors are
        // visible to us through the UnifiedPush connector's <queries>.
        PushInbox.listenApp(messenger)
        MethodChannel(messenger, "vartalap/push")
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "googleAvailable" -> result.success(GooglePush.available(this))
                    "googleToken" -> GooglePush.token(this) { result.success(it) }
                    "appLabel" -> result.success(try {
                        packageManager.getApplicationLabel(
                            packageManager.getApplicationInfo(call.arguments as String, 0)
                        ).toString()
                    } catch (e: PackageManager.NameNotFoundException) {
                        null
                    })
                    else -> result.notImplemented()
                }
            }
        // Left out of battery optimization, so the message check and the
        // queued sends run on time. "ask": the system dialog where the
        // build declares the permission (foss), else the app's settings
        // page, where the user picks Unrestricted.
        MethodChannel(messenger, "vartalap/battery")
            .setMethodCallHandler { call, result ->
                val direct = checkSelfPermission(
                    Manifest.permission.REQUEST_IGNORE_BATTERY_OPTIMIZATIONS
                ) == PackageManager.PERMISSION_GRANTED
                when (call.method) {
                    "state" -> result.success(mapOf(
                        "allowed" to (getSystemService(POWER_SERVICE) as PowerManager)
                            .isIgnoringBatteryOptimizations(packageName),
                        "direct" to direct
                    ))
                    "ask" -> {
                        val action = if (direct)
                            Settings.ACTION_REQUEST_IGNORE_BATTERY_OPTIMIZATIONS
                        else Settings.ACTION_APPLICATION_DETAILS_SETTINGS
                        result.success(try {
                            startActivity(Intent(action, Uri.parse("package:$packageName"))); true
                        } catch (e: ActivityNotFoundException) {
                            false
                        })
                    }
                    else -> result.notImplemented()
                }
            }
        // Open a downloaded attachment in whatever app handles its type.
        // false = nothing installed can; the caller offers "Save to…".
        MethodChannel(messenger, "vartalap/files")
            .setMethodCallHandler { call, result ->
                val uri = FileProvider.getUriForFile(
                    this, "$packageName.files", File(call.argument<String>("path")!!)
                )
                val view = Intent(Intent.ACTION_VIEW)
                    .setDataAndType(uri, call.argument<String>("mime"))
                    .addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
                result.success(try {
                    startActivity(view); true
                } catch (e: ActivityNotFoundException) {
                    false
                })
            }
        // A photo made ready to send, a video's thumbnail (SYNC_PROTOCOL
        // §25.4), a photo or video saved to the gallery.
        MethodChannel(messenger, "vartalap/media")
            .setMethodCallHandler { call, result -> MediaPrep.handle(this, call, result) }
        // Where the phone is now, from the platform LocationManager —
        // not Play services' fused provider, so FOSS builds have it too.
        // null = location off, permission missing, or no fix in time.
        MethodChannel(messenger, "vartalap/location")
            .setMethodCallHandler { _, result ->
                val lm = getSystemService(LOCATION_SERVICE) as LocationManager
                // "fused" here is the platform's own (Android 12+), not
                // Play services'; GPS alone can take 30 s indoors.
                val provider = listOf("fused", LocationManager.GPS_PROVIDER, LocationManager.NETWORK_PROVIDER)
                    .firstOrNull { lm.allProviders.contains(it) && lm.isProviderEnabled(it) }
                if (provider == null) {
                    result.success(null)
                    return@setMethodCallHandler
                }
                try {
                    // A fix from the last two minutes is good enough to share.
                    val recent = lm.getLastKnownLocation(provider)
                    if (recent != null && System.currentTimeMillis() - recent.time < 120_000) {
                        result.success(mapOf(
                            "lat" to recent.latitude, "lng" to recent.longitude, "accuracy" to recent.accuracy.toDouble()
                        ))
                        return@setMethodCallHandler
                    }
                    LocationManagerCompat.getCurrentLocation(
                        lm, provider, CancellationSignal(), ContextCompat.getMainExecutor(this)
                    ) { loc ->
                        result.success(loc?.let {
                            mapOf("lat" to it.latitude, "lng" to it.longitude, "accuracy" to it.accuracy.toDouble())
                        })
                    }
                } catch (e: SecurityException) {
                    result.success(null)
                }
            }
        // The window behind Flutter wears the app theme's surface: Android
        // 15+ tints the 3-button nav bar from it, so a white window under
        // the dark theme left a light bar.
        MethodChannel(messenger, "vartalap/window")
            .setMethodCallHandler { call, result ->
                window.setBackgroundDrawable(ColorDrawable((call.arguments as Number).toInt()))
                result.success(null)
            }
        // Chat backup (decision 344): the file it is written to and read from.
        MethodChannel(messenger, "vartalap/backup").apply {
            setMethodCallHandler { call, result ->
                ChatBackup.handle(this@MainActivity, call, result) { invokeMethod("progress", it) }
            }
        }
        // Secure messages (decision 222): the screen lock, no screenshots.
        MethodChannel(messenger, "vartalap/secure")
            .setMethodCallHandler { call, result -> SecureScreen.handle(this, call, result) }
        // Pre-filled hand-offs to the system apps, from shared contact
        // and event cards and crash reports. false = no app installed takes it.
        MethodChannel(messenger, "vartalap/intents")
            .setMethodCallHandler { call, result ->
                val intent = when (call.method) {
                    "addEvent" -> Intent(Intent.ACTION_INSERT)
                        .setData(CalendarContract.Events.CONTENT_URI)
                        .putExtra(CalendarContract.Events.TITLE, call.argument<String>("title"))
                        .putExtra(CalendarContract.EXTRA_EVENT_BEGIN_TIME, call.argument<Number>("begin")!!.toLong())
                        .putExtra(CalendarContract.Events.EVENT_LOCATION, call.argument<String>("location"))
                        .putExtra(CalendarContract.Events.DESCRIPTION, call.argument<String>("description"))
                        .apply {
                            call.argument<Number>("end")?.let {
                                putExtra(CalendarContract.EXTRA_EVENT_END_TIME, it.toLong())
                            }
                        }
                    // The plain Insert extras: every contacts app reads
                    // these, unlike a structured name inside Insert.DATA.
                    "addContact" -> Intent(Intent.ACTION_INSERT, ContactsContract.Contacts.CONTENT_URI)
                        .putExtra(ContactsContract.Intents.Insert.NAME, call.argument<String>("name"))
                        .putExtra(ContactsContract.Intents.Insert.EMAIL, call.argument<String>("email"))
                        .apply {
                            val phones = call.argument<List<String>>("phones").orEmpty()
                            listOf(
                                ContactsContract.Intents.Insert.PHONE,
                                ContactsContract.Intents.Insert.SECONDARY_PHONE,
                                ContactsContract.Intents.Insert.TERTIARY_PHONE,
                            ).zip(phones).forEach { (key, number) -> putExtra(key, number) }
                        }
                    // A crash report (lib/services/crash_reports.dart): an
                    // email app, as Android's docs address one; else the
                    // share sheet, whose chooser always opens.
                    "email" -> Intent(Intent.ACTION_SENDTO, Uri.parse("mailto:"))
                        .putExtra(Intent.EXTRA_EMAIL, arrayOf(call.argument<String>("to")))
                        .putExtra(Intent.EXTRA_SUBJECT, call.argument<String>("subject"))
                        .putExtra(Intent.EXTRA_TEXT, call.argument<String>("body"))
                    // An invite (lib/screens/new_chat/new_chat.dart), in
                    // the default SMS app only: WhatsApp offers itself for
                    // smsto: too.
                    "sms" -> Intent(Intent.ACTION_SENDTO, Uri.fromParts("smsto", call.argument<String>("phone"), null))
                        .setPackage(Telephony.Sms.getDefaultSmsPackage(this))
                        .putExtra("sms_body", call.argument<String>("body"))
                    // What an invite over WhatsApp can open, for the tester
                    // log: "com.whatsapp 2.26.1".
                    "whatsApps" -> {
                        val send = Intent(Intent.ACTION_VIEW, Uri.parse("whatsapp://send"))
                        @Suppress("DEPRECATION")
                        result.success(packageManager.queryIntentActivities(send, 0)
                            .map { it.activityInfo.packageName }.distinct()
                            .map { "$it ${packageManager.getPackageInfo(it, 0).versionName}" })
                        return@setMethodCallHandler
                    }
                    "share" -> Intent.createChooser(
                        Intent(Intent.ACTION_SEND).setType("text/plain")
                            .putExtra(Intent.EXTRA_EMAIL, listOfNotNull(call.argument<String>("to")).toTypedArray())
                            .putExtra(Intent.EXTRA_SUBJECT, call.argument<String>("subject"))
                            .putExtra(Intent.EXTRA_TEXT, call.argument<String>("body")),
                        null
                    )
                    // Tester mode's log (lib/services/tester_log.dart),
                    // attached: an email app, else the share sheet.
                    "emailFile", "shareFile" -> {
                        val uri = FileProvider.getUriForFile(
                            this, "$packageName.files", File(call.argument<String>("file")!!)
                        )
                        val send = Intent(Intent.ACTION_SEND).setType("text/plain")
                            .putExtra(Intent.EXTRA_EMAIL, arrayOf(call.argument<String>("to")))
                            .putExtra(Intent.EXTRA_SUBJECT, call.argument<String>("subject"))
                            .putExtra(Intent.EXTRA_TEXT, call.argument<String>("body"))
                            .putExtra(Intent.EXTRA_STREAM, uri)
                            .addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
                        // the grant travels with the clip, through a chooser too
                        send.clipData = ClipData.newRawUri("", uri)
                        if (call.method == "emailFile") {
                            toEmailApp(send) ?: run {
                                result.success(false)
                                return@setMethodCallHandler
                            }
                        } else {
                            Intent.createChooser(send, null)
                                .addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
                        }
                    }
                    // Open in Maps: every app that opens a geo: link, picked
                    // each time (a chooser has no "Always"); false when none
                    // does, and the app falls back to a web map.
                    "openMap" -> {
                        val view = Intent(Intent.ACTION_VIEW, Uri.parse(call.argument<String>("uri")))
                        @Suppress("DEPRECATION")
                        if (packageManager.queryIntentActivities(view, 0).isEmpty()) {
                            result.success(false)
                            return@setMethodCallHandler
                        }
                        Intent.createChooser(view, "Open with")
                    }
                    else -> null
                }
                if (intent == null) {
                    result.notImplemented()
                    return@setMethodCallHandler
                }
                // Its own task: if the other app crashes, ours stays up.
                intent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                result.success(try {
                    startActivity(intent); true
                } catch (e: ActivityNotFoundException) {
                    false
                })
            }
    }

    /**
     * [send], an ACTION_SEND with a file, for the phone's email apps only:
     * the only one or the user's default, else a choice between them; null
     * when there is none. Not by a `mailto:` selector: Android holds [send]'s
     * type against it, so no app ever matched.
     */
    private fun toEmailApp(send: Intent): Intent? {
        val mailto = Intent(Intent.ACTION_SENDTO, Uri.parse("mailto:"))
        @Suppress("DEPRECATION")
        val apps = packageManager.queryIntentActivities(mailto, PackageManager.MATCH_DEFAULT_ONLY)
            .map { Intent(send).setPackage(it.activityInfo.packageName) }
            .distinctBy { it.`package` }
            .filter { it.resolveActivity(packageManager) != null }
        val usual = mailto.resolveActivity(packageManager)?.packageName
        apps.singleOrNull { it.`package` == usual }?.let { return it }
        if (apps.size < 2) return apps.firstOrNull()
        // ponytail: a chooser takes two more apps, so three in all
        return Intent.createChooser(apps[0], null)
            .putExtra(Intent.EXTRA_INITIAL_INTENTS, apps.drop(1).toTypedArray())
            .addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
    }

    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        if (!SecureScreen.onActivityResult(requestCode, resultCode) &&
            !ChatBackup.onActivityResult(this, requestCode, resultCode, data)
        ) {
            super.onActivityResult(requestCode, resultCode, data)
        }
    }
}
