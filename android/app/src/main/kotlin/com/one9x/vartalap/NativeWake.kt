package com.one9x.vartalap

import android.content.Context
import android.net.ConnectivityManager
import android.net.NetworkCapabilities
import android.os.Process
import android.os.SystemClock
import android.util.Base64
import android.util.Log
import com.dexterous.flutterlocalnotifications.postNotification
import com.it_nomads.fluttersecurestorage.StoredSecrets
import java.io.File
import java.io.IOException
import java.net.HttpURLConnection
import java.net.URL
import java.time.Instant
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit
import kotlin.math.max
import org.json.JSONArray
import org.json.JSONObject

/**
 * A push that finds the app closed, without starting Flutter: the core in Rust
 * fetches, stores and sends the receipts, this gives it the network, the keys
 * and the notifications. Whatever goes wrong, or is not for it (live location,
 * keys to fetch), the app's own wake does ([PushInbox]).
 */
@Suppress("UNCHECKED_CAST") // the maps are ours, copied from a template
object NativeWake {
    /** Dart's settings, `lib/services/native_wake.dart`. */
    private const val PREFS = "FlutterSharedPreferences"
    private const val SETUP = "flutter.v3.native_wake"
    private const val OFF = "flutter.v3.native_wake.off"
    private const val SHOWN = "flutter.v3.notifications.notified"

    /** [media]: photos and videos that came and may go to the gallery. */
    class Done(val media: JSONArray)

    /** Null: the app has to do it. One at a time; a second finds less to do. */
    @Synchronized
    fun run(context: Context): Done? = try {
        wake(context)
    } catch (e: Throwable) {
        // the class only: a message can hold what was in the database
        Log.w("VartalapPush", "native wake: ${e.javaClass.name}")
        null
    }

    private fun wake(context: Context): Done? {
        val prefs = context.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
        // none: signed out, or the app has not run since it was updated
        val setup = JSONObject(prefs.getString(SETUP, null) ?: return null)
        if (prefs.getBoolean(OFF, false) || !Core.loaded) return null
        val log = TesterFile(context, prefs.getBoolean("flutter.tester_mode", false))
        val began = System.currentTimeMillis()
        val options = setup.getJSONObject("storage")
        val secrets = StoredSecrets(context, options.keys().asSequence().associateWith(options::getString))
        val user = secrets.read("v3.user_id") ?: return null
        val token = secrets.read("v3.accesskey") ?: return null
        val device = secrets.read("v3.deviceId") ?: return null
        val key = secrets.read("v3.e2ee.wrappingKey.$user") ?: return null
        if (user != setup.getString("user")) return null
        log.add("start", "account opened session=${System.currentTimeMillis() - began}")

        val phone = Phone(context, setup, token, secrets.read("v3.attestJwt"), log)
        val account = JSONObject()
            .put("db", setup.getString("db"))
            .put("user", user)
            .put("device", device)
            .put("readReceipts", prefs.getBoolean("flutter.privacy.read_receipts", true))
            .put("shown", prefs.getString(SHOWN, "{}"))
            .put("assets", setup.getString("assets"))
        val end = try {
            JSONObject(Core.wake(account.toString(), Base64.decode(key, Base64.DEFAULT), phone))
        } finally {
            phone.shown()
        }
        if (end.has("app")) {
            log.add("push", "left to the app: ${end.getString("app")}")
            return null
        }
        log.add("push", "done")
        val media = end.getJSONArray("done")
        val everywhere = prefs.getBoolean("flutter.media_visibility", true)
        return Done(JSONArray((0 until media.length()).map(media::getJSONArray).filter {
            prefs.getBoolean("flutter.media_visibility.${it.getString(0)}", everywhere)
        }))
    }

    private class Phone(
        private val context: Context,
        private val setup: JSONObject,
        private val token: String,
        private val attestation: String?,
        private val file: TesterFile
    ) : Core.Host {
        override fun log(line: String) = file.add("print", line)

        override fun get(path: String) = ask(setup.getString("url") + path, null)

        override fun postOps(body: String) = ask(setup.getString("ops"), body.toByteArray())

        /** Once more, on a new connection, if the first breaks at once: Android
         *  cuts a sleeping app's, and the first request after that finds out.
         *  Not after a long silence: the app needs what is left of the time. */
        private fun ask(url: String, body: ByteArray?): ByteArray? {
            val began = SystemClock.elapsedRealtime()
            var again = false
            while (true) {
                val connection = URL(url).openConnection() as HttpURLConnection
                try {
                    return send(connection, body)
                } catch (e: IOException) {
                    file.add("print", "HTTP ${URL(url).path} failed: ${e.javaClass.simpleName}")
                    connection.disconnect()
                    if (again || SystemClock.elapsedRealtime() - began > 1000) return null
                    again = true
                }
            }
        }

        private fun send(connection: HttpURLConnection, body: ByteArray?): ByteArray {
            connection.connectTimeout = 4000
            connection.readTimeout = 5000
            connection.instanceFollowRedirects = false
            connection.setRequestProperty("Authorization", "Bearer $token")
            connection.setRequestProperty("x-app-build", setup.getString("build"))
            attestation?.let { connection.setRequestProperty("X-Attestation", it) }
            if (body != null) {
                connection.doOutput = true
                connection.setRequestProperty("Content-Type", "application/json")
                connection.setFixedLengthStreamingMode(body.size)
                connection.outputStream.use { it.write(body) }
            }
            val status = connection.responseCode
            // read to its end, or the connection is not used again
            val stream = if (status < 400) connection.inputStream else connection.errorStream
            val answer = stream?.use { it.readBytes() } ?: ByteArray(0)
            return byteArrayOf((status shr 8).toByte(), status.toByte()) + answer
        }

        private val poster = Executors.newSingleThreadExecutor()

        /** On a thread of its own: the receipts do not wait for it. */
        override fun show(notifications: String) {
            poster.execute {
                try {
                    post(JSONObject(notifications))
                } catch (e: Exception) {
                    file.add("error", "notifications: ${e.javaClass.name}")
                }
            }
        }

        /** Returns once all are up. */
        fun shown() {
            poster.shutdown()
            poster.awaitTermination(3, TimeUnit.SECONDS)
        }

        /** As the Dart `MessageNotifications` does, in the same words. */
        private fun post(notifications: JSONObject) {
            val template = JSONObject(
                context.resources.openRawResource(R.raw.notifications).use { it.readBytes() }.decodeToString()
            )
            val unread = notifications.getJSONObject("unread")
            val chats = unread.getJSONArray("chats")
            for (i in 0 until chats.length()) {
                val chat = chats.getJSONObject(i)
                try {
                    postNotification(context, chatOf(template, chat, true))
                } catch (e: Exception) {
                    // a photo Android would not take: Android draws the initials
                    postNotification(context, chatOf(template, chat, false))
                }
            }
            unread.optJSONArray("invites")?.let {
                val one = template.copyOf("invites")
                one["title"] = it.getString(0)
                one["body"] = it.getString(1)
                postNotification(context, one)
            }
            if (chats.length() > 0 && unread.getInt("in_chats") > 1) {
                val one = template.copyOf("summary")
                one["body"] = "${unread.getInt("messages")} messages from ${unread.getInt("in_chats")} chats"
                postNotification(context, one)
            }
            if (notifications.getBoolean("unexplained")) {
                postNotification(context, template.copyOf("wake"))
            }
            context.getSharedPreferences(PREFS, Context.MODE_PRIVATE).edit()
                .putString(SHOWN, unread.getString("shown")).apply()
        }

        private fun chatOf(template: JSONObject, chat: JSONObject, photos: Boolean): Map<String, Any?> {
            val one = template.copyOf("chat")
            val android = one["platformSpecifics"] as MutableMap<String, Any?>
            val style = android["styleInformation"] as MutableMap<String, Any?>
            val channel = chat.getString("channel")
            val group = chat.getBoolean("group")
            val lines = chat.getJSONArray("lines")
            one["title"] = chat.getString("title")
            one["body"] = lines.getJSONArray(lines.length() - 1).getString(0)
            one["payload"] = channel
            android["tag"] = channel
            if (!chat.isNull("until")) {
                // decision 222: a timed line takes it along when its time is up
                android["timeoutAfter"] = max(1, chat.getLong("until") - System.currentTimeMillis())
            }
            if (photos && !chat.isNull("photo")) {
                android["largeIcon"] = chat.getString("photo")
                android["largeIconBitmapSource"] = template.getInt("photoSource")
            }
            style["conversationTitle"] = if (group) chat.getString("title") else null
            style["groupConversation"] = group
            val blank = (style["messages"] as List<*>).single() as Map<String, Any?>
            var before: String? = null
            style["messages"] = ArrayList((0 until lines.length()).map(lines::getJSONArray).map { line ->
                val author = line.getString(2)
                val person = HashMap(blank["person"] as Map<String, Any?>)
                person["key"] = author
                person["name"] = line.getString(3)
                // Android takes a run of lines' photo from its first
                if (photos && author != before && !line.isNull(4)) {
                    person["icon"] = line.getString(4)
                    person["iconSource"] = template.getInt("iconSource")
                }
                before = author
                HashMap(blank).apply {
                    put("text", line.getString(0))
                    put("timestamp", line.getLong(1))
                    put("person", person)
                }
            })
            return one
        }

        private fun JSONObject.copyOf(name: String) =
            plain(getJSONObject(name)) as MutableMap<String, Any?>

        /** JSON as Flutter's channel would hand it over: maps and lists. */
        private fun plain(json: Any?): Any? = when (json) {
            JSONObject.NULL -> null
            is JSONObject -> HashMap<String, Any?>().apply {
                json.keys().forEach { put(it, plain(json.get(it))) }
            }
            is JSONArray -> ArrayList((0 until json.length()).map { plain(json.get(it)) })
            else -> json
        }
    }

    /** The tester log (`lib/services/tester_log.dart`), which scripts/tick_times.py
     *  reads: a line for each step, never what is in a message. */
    private class TesterFile(context: Context, private val on: Boolean) {
        private val folder = File(context.filesDir, "tester-logs")

        init {
            if (on) {
                add("push", "wake")
                val boot = System.currentTimeMillis() - SystemClock.elapsedRealtime()
                val process = boot + Process.getStartElapsedRealtime()
                add("push", "wake times: ${PushInbox.arrived()} process=$process network=${network(context)}")
            }
        }

        fun add(tag: String, line: String) {
            if (!on) return
            try {
                folder.mkdirs()
                val file = File(folder, "log-0.txt")
                if (file.length() > 1 shl 20) file.renameTo(File(folder, "log-1.txt"))
                file.appendText("${Instant.now()} [native/$tag] $line\n")
            } catch (ignored: IOException) {
            }
        }

        private fun network(context: Context): String {
            val manager = context.getSystemService(ConnectivityManager::class.java)
            val now = manager.getNetworkCapabilities(manager.activeNetwork) ?: return "none"
            return when {
                now.hasTransport(NetworkCapabilities.TRANSPORT_WIFI) -> "wifi"
                now.hasTransport(NetworkCapabilities.TRANSPORT_CELLULAR) -> "mobile"
                else -> "other"
            }
        }
    }
}
