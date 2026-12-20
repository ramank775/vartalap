package com.one9x.vartalap

import android.app.Activity
import android.content.Context
import android.content.Intent
import android.graphics.BitmapFactory
import android.media.ExifInterface
import android.media.MediaMetadataRetriever
import android.net.Uri
import android.os.Handler
import android.os.Looper
import android.provider.OpenableColumns
import android.view.WindowManager
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.io.IOException
import java.io.InputStream
import java.util.zip.ZipInputStream

/**
 * A chat exported from WhatsApp and shared to us (decision 342): a zip with
 * the chat's text and its photos and files, or those same files one by one,
 * or the text alone. [open] reads only the text; once the user has said
 * where it goes, [unpack] copies the files its messages name. They come
 * straight out of WhatsApp's copy: an export can be gigabytes, and holding
 * it twice could fill the phone.
 */
object WhatsAppExport {
    private val main = Handler(Looper.getMainLooper())

    /** The export being imported: its read grant lasts while the app does. */
    var intent: Intent? = null
        private set
    private var uris: List<Uri> = emptyList()

    /** The text of a 40,000 message chat is about 4 MB. */
    private const val MAX_TEXT = 64L * 1024 * 1024

    /** What an import leaves free on the phone. */
    private const val KEEP_FREE = 300L * 1024 * 1024

    /**
     * What Dart is told of [uris] when they are a chat export, its text
     * copied into [dir]; null when they are not.
     */
    fun open(context: Context, intent: Intent, uris: List<Uri>, dir: File): Map<String, Any?>? {
        // "WhatsApp Chat with Asha.zip": in every language the name says
        // WhatsApp. Dart then reads the text, and has the last word.
        val named = uris.any { uri ->
            val name = name(context, uri)
            (name.endsWith(".zip", true) || name.endsWith(".txt", true)) &&
                (name.contains("whatsapp", true) || uri.authority?.startsWith("com.whatsapp") == true)
        }
        if (!named) return null
        val text = File(dir, "chat.txt")
        var title: String? = null
        try {
            each(context, uris) { name, from, input ->
                if (!name.endsWith(".txt", true)) return@each true
                // In a zip from an iPhone the text is "_chat.txt", so the
                // zip's own name is the one that says whose chat it is.
                title = from
                dir.mkdirs()
                val n = text.outputStream().use { SharedFiles.copyAtMost(input, it, MAX_TEXT) }
                if (n > MAX_TEXT) throw IOException("too long for a chat")
                false
            }
        } catch (e: Exception) { // no grant, not a zip: an ordinary file
            return null
        }
        if (title == null) return null
        this.intent = intent
        this.uris = uris
        return mapOf("dir" to dir.path, "export" to mapOf("name" to title, "text" to text.path))
    }

    /**
     * Copies the files called "names" into "dir" and answers what each is
     * ("name", with "width", "height", "durationMs" and a video's
     * "thumbnail" where it has them). One already there from an import that
     * was cut short is kept; out of space, this one's are deleted. [progress]
     * hears how many are done.
     */
    fun unpack(activity: Activity, call: MethodCall, result: MethodChannel.Result, progress: (Int) -> Unit) {
        val wanted = call.argument<List<String>>("names")!!.toHashSet()
        val dir = File(call.argument<String>("dir")!!)
        val app = activity.applicationContext
        val from = uris
        // It can take minutes, and Android slows an app down behind a dark screen.
        activity.window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
        fun answer(say: () -> Unit) = main.post {
            activity.window.clearFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
            say()
        }
        Thread {
            val added = ArrayList<File>()
            try {
                dir.mkdirs()
                // Photos and videos do not shrink in a zip, so its size is theirs.
                val size = from.sumOf { size(app, it) }
                if (dir.usableSpace - size < KEEP_FREE) throw NoSpace()
                val done = ArrayList<Map<String, Any?>>()
                each(app, from) { name, _, input ->
                    if (wanted.remove(name)) {
                        val file = File(dir, name)
                        if (file.length() == 0L) {
                            val part = File(dir, "$name.part").also { added += it }
                            val room = dir.usableSpace - KEEP_FREE
                            val n = part.outputStream().use { SharedFiles.copyAtMost(input, it, room) }
                            if (n > room) throw NoSpace()
                            if (!part.renameTo(file)) throw IOException("could not keep $name")
                            added += file
                        }
                        done += describe(file)
                        val n = done.size
                        main.post { progress(n) }
                    }
                    wanted.isNotEmpty()
                }
                answer { result.success(done) }
            } catch (e: Throwable) {
                if (e is NoSpace) added.forEach { it.delete() }
                val code = if (e is NoSpace) "no_space" else "unreadable"
                answer { result.error(code, e.toString(), null) }
            }
        }.start()
    }

    private class NoSpace : IOException("not enough space")

    /**
     * Every file in [uris], a zip's own files in its place: its bare name,
     * the name of what was shared, its bytes. Until [use] answers false.
     */
    private fun each(context: Context, uris: List<Uri>, use: (String, String, InputStream) -> Boolean) {
        for (uri in uris) {
            val shared = name(context, uri)
            SharedFiles.open(context, uri).use { input ->
                if (!shared.endsWith(".zip", true)) {
                    if (!use(shared, shared, input)) return
                } else {
                    val zip = ZipInputStream(input.buffered(64 * 1024))
                    while (true) {
                        val entry = zip.nextEntry ?: break
                        if (entry.isDirectory) continue
                        if (!use(SharedFiles.safeName(entry.name), shared, zip)) return
                    }
                }
            }
        }
    }

    private fun name(context: Context, uri: Uri): String = SharedFiles.safeName(
        try {
            SharedFiles.displayName(context.contentResolver, uri)
        } catch (e: Exception) {
            null
        } ?: uri.lastPathSegment
    )

    private fun size(context: Context, uri: Uri): Long =
        context.contentResolver.query(uri, arrayOf(OpenableColumns.SIZE), null, null, null)?.use {
            if (it.moveToFirst() && !it.isNull(0)) it.getLong(0) else 0L
        } ?: 0L

    /** What a bubble needs to draw [file] before it opens it. */
    private fun describe(file: File): Map<String, Any?> {
        val about = HashMap<String, Any?>()
        about["name"] = file.name
        about["bytes"] = file.length()
        try {
            when (file.extension.lowercase()) {
                "jpg", "jpeg", "png", "webp", "gif" -> {
                    val o = BitmapFactory.Options().apply { inJustDecodeBounds = true }
                    BitmapFactory.decodeFile(file.path, o)
                    val turn = ExifInterface(file.path)
                        .getAttributeInt(ExifInterface.TAG_ORIENTATION, ExifInterface.ORIENTATION_NORMAL)
                    val sideways = turn == ExifInterface.ORIENTATION_ROTATE_90 ||
                        turn == ExifInterface.ORIENTATION_ROTATE_270
                    about["width"] = if (sideways) o.outHeight else o.outWidth
                    about["height"] = if (sideways) o.outWidth else o.outHeight
                }
                "mp4", "3gp", "mov", "webm" -> {
                    val thumb = File(file.parentFile, "${file.name}.thumb.jpg")
                    try {
                        MediaPrep.videoThumbnail(file.path, thumb.path)?.let(about::putAll)
                        if (thumb.exists()) about["thumbnail"] = thumb.readBytes()
                    } finally {
                        thumb.delete()
                    }
                }
                "opus", "ogg", "m4a", "mp3", "aac" -> {
                    val r = MediaMetadataRetriever()
                    try {
                        r.setDataSource(file.path)
                        about["durationMs"] =
                            r.extractMetadata(MediaMetadataRetriever.METADATA_KEY_DURATION)?.toIntOrNull()
                    } finally {
                        r.release()
                    }
                }
            }
        } catch (e: Exception) {
            // It still opens; the bubble just has less to go on.
        }
        return about
    }
}
