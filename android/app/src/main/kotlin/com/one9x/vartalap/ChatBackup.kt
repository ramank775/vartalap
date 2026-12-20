package com.one9x.vartalap

import android.app.Activity
import android.content.ActivityNotFoundException
import android.content.Context
import android.content.Intent
import android.net.Uri
import android.os.Handler
import android.os.Looper
import android.provider.OpenableColumns
import android.view.WindowManager
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.ByteArrayOutputStream
import java.io.EOFException
import java.io.File
import java.io.FileNotFoundException
import java.io.IOException
import java.io.InputStream
import java.io.OutputStream
import java.io.PushbackInputStream
import java.nio.ByteBuffer
import java.security.GeneralSecurityException
import java.util.zip.Deflater
import java.util.zip.ZipEntry
import java.util.zip.ZipInputStream
import java.util.zip.ZipOutputStream
import javax.crypto.Cipher
import javax.crypto.Mac
import javax.crypto.spec.GCMParameterSpec
import javax.crypto.spec.SecretKeySpec

/**
 * The `vartalap/backup` channel: a chat backup (decision 344) written to and
 * read from a document the user picked in Android's own file screen, which
 * may be on the phone or in Drive or another cloud app. Framework APIs only.
 *
 * The file: a clear header (made and read by lib/services/chat_backup.dart),
 * then a zip cut into pieces of [PIECE] bytes, each AES-256-GCM sealed under
 * the file's own key with its number, and whether it is the last, as the
 * nonce: a piece changed, moved, missing or cut off at the end does not open.
 * In the zip: manifest.json, chats.db, then the photos and files.
 */
object ChatBackup {
    private const val CREATE = 4401
    private const val OPEN = 4402
    private const val PIECE = 64 * 1024
    private const val TAG = 16

    /** What a restore leaves free on the phone. */
    private const val KEEP_FREE = 300L * 1024 * 1024
    private val main = Handler(Looper.getMainLooper())
    private var picking: MethodChannel.Result? = null

    fun handle(activity: Activity, call: MethodCall, result: MethodChannel.Result, progress: (Long) -> Unit) {
        val app = activity.applicationContext
        when (call.method) {
            "create" -> pick(
                activity, CREATE, result,
                Intent(Intent.ACTION_CREATE_DOCUMENT).setType("application/octet-stream")
                    .putExtra(Intent.EXTRA_TITLE, call.arguments as String)
            )
            // any type: a cloud app may have made its own guess
            "open" -> pick(activity, OPEN, result, Intent(Intent.ACTION_OPEN_DOCUMENT).setType("*/*"))
            "about" -> work(activity, result, false) { about(app, Uri.parse(call.arguments as String)) }
            "release" -> {
                try {
                    app.contentResolver.releasePersistableUriPermission(Uri.parse(call.arguments as String), READ_WRITE)
                } catch (e: SecurityException) { // not held any more
                }
                result.success(null)
            }
            "scrypt" -> work(activity, result, false) {
                scrypt(
                    call.argument<ByteArray>("password")!!, call.argument<ByteArray>("salt")!!,
                    call.argument<Int>("n")!!, call.argument<Int>("r")!!, call.argument<Int>("p")!!,
                    call.argument<Int>("length")!!,
                )
            }
            "header" -> work(activity, result, false) {
                input(app, call).use { read(it, call.argument<Int>("length")!!) }
            }
            "manifest" -> work(activity, result, false) {
                entries(app, call) { name, bytes ->
                    if (name != MANIFEST) throw IOException("no manifest")
                    throw Found(bytes.readBytes())
                }
            }
            "write" -> work(activity, result, call.argument<Boolean>("keepScreenOn") == true) {
                write(app, call, progress)
            }
            "read" -> work(activity, result, true) { read(app, call, progress) }
            else -> result.notImplemented()
        }
    }

    // ---- where it is kept ----------------------------------------------

    private const val READ_WRITE =
        Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_GRANT_WRITE_URI_PERMISSION

    private fun pick(activity: Activity, code: Int, result: MethodChannel.Result, intent: Intent) {
        picking?.success(null)
        picking = result
        try {
            @Suppress("DEPRECATION")
            activity.startActivityForResult(intent.addCategory(Intent.CATEGORY_OPENABLE), code)
        } catch (e: ActivityNotFoundException) {
            picking = null
            result.error("no_files_app", null, null)
        }
    }

    /** From MainActivity.onActivityResult; true when it was ours. */
    fun onActivityResult(context: Context, code: Int, resultCode: Int, data: Intent?): Boolean {
        if (code != CREATE && code != OPEN) return false
        val result = picking ?: return true
        picking = null
        val uri = data?.data
        if (resultCode != Activity.RESULT_OK || uri == null) {
            result.success(null)
            return true
        }
        // Kept across restarts, so the next backup can go to the same file.
        val kept = try {
            context.contentResolver.takePersistableUriPermission(uri, READ_WRITE)
            true
        } catch (e: SecurityException) {
            false
        }
        val app = context.applicationContext
        Thread {
            val about = about(app, uri).orEmpty() + mapOf("uri" to uri.toString(), "kept" to kept)
            main.post { result.success(about) }
        }.start()
        return true
    }

    /** A document's name, size and where it is kept; null when it is gone. */
    private fun about(context: Context, uri: Uri): Map<String, Any?>? {
        val columns = arrayOf(OpenableColumns.DISPLAY_NAME, OpenableColumns.SIZE)
        val found = try {
            context.contentResolver.query(uri, columns, null, null, null)?.use {
                if (!it.moveToFirst()) null
                else mapOf("name" to it.getString(0), "bytes" to if (it.isNull(1)) null else it.getLong(1))
            }
        } catch (e: Exception) { // deleted, signed out of the cloud app, no grant
            null
        } ?: return null
        val packages = context.packageManager
        val place = uri.authority?.let { packages.resolveContentProvider(it, 0) }?.loadLabel(packages)
        return found + mapOf("place" to place?.toString(), "onPhone" to onPhone(uri))
    }

    /** In the phone's own storage, so lost with it; not an SD card, nor a cloud app. */
    private fun onPhone(uri: Uri) = when (uri.authority) {
        "com.android.providers.downloads.documents", "com.android.providers.media.documents" -> true
        "com.android.externalstorage.documents" -> uri.lastPathSegment?.startsWith("primary:") == true
        else -> false
    }

    // ---- writing and reading -------------------------------------------

    private const val MANIFEST = "manifest.json"
    private const val CHATS = "chats.db"
    private val media = Regex("media/([A-Za-z0-9_-]{1,128})")
    private val imported = Regex("imported/([A-Za-z0-9-]{1,64})/([^/]{1,255})")

    /**
     * "header", then the zip of "manifest", the database at "chats" and
     * "files" (their name in the zip, their path), sealed with "key". Then
     * all of it is read back: a backup that does not open is found out now,
     * while the phone still has everything. The file's size.
     */
    private fun write(context: Context, call: MethodCall, progress: (Long) -> Unit): Long {
        val uri = uri(call)
        val files = call.argument<Map<String, String>>("files")!!
        val said = Progress(progress)
        // "wt": a shorter backup must not keep the end of a longer one
        val raw = context.contentResolver.openOutputStream(uri, "wt") ?: throw FileNotFoundException()
        var size = 0L
        raw.use { out ->
            val header = call.argument<ByteArray>("header")!!
            out.write(header)
            val sealed = Sealing(out, call.argument<ByteArray>("key")!!)
            val zip = ZipOutputStream(sealed)
            fun put(name: String, level: Int, from: InputStream) {
                zip.setLevel(level)
                zip.putNextEntry(ZipEntry(name))
                from.use { it.copyTo(said.over(zip), PIECE) }
                zip.closeEntry()
            }
            put(MANIFEST, Deflater.BEST_SPEED, call.argument<String>("manifest")!!.byteInputStream())
            put(CHATS, Deflater.BEST_SPEED, File(call.argument<String>("chats")!!).inputStream())
            for ((name, path) in files) {
                // photos and videos do not get smaller
                put(name, Deflater.NO_COMPRESSION, File(path).inputStream())
            }
            zip.finish()
            sealed.finish()
            size = header.size + sealed.written
        }
        var entries = 0
        entries(context, call) { _, bytes ->
            val buffer = ByteArray(PIECE)
            while (bytes.read(buffer) >= 0) Unit
            entries++
        }
        if (entries != files.size + 2) throw IOException("read back $entries of ${files.size + 2}")
        return size
    }

    /**
     * The backup's database into "chats" and its photos and files into
     * "assets", those already there left alone, an import's into the folder
     * of "user". How many files it brought.
     */
    private fun read(context: Context, call: MethodCall, progress: (Long) -> Unit): Int {
        val assets = File(call.argument<String>("assets")!!)
        val user = call.argument<String>("user")!!
        val said = Progress(progress)
        var brought = 0
        val size = about(context, uri(call))?.get("bytes") as? Long ?: 0L
        if (assets.usableSpace - size < KEEP_FREE) throw NoSpace()
        entries(context, call) { name, bytes ->
            val to = when {
                name == CHATS -> File(call.argument<String>("chats")!!)
                else -> media.matchEntire(name)?.let { File(assets, it.groupValues[1]) }
                    ?: imported.matchEntire(name)?.let { (_, channel, file) ->
                        File(assets, "imported/$user/$channel/${SharedFiles.safeName(file)}")
                    }
            }
            if (to == null || name != CHATS && to.length() > 0) return@entries
            to.parentFile!!.mkdirs()
            val part = File(to.path + ".part")
            try {
                val room = assets.usableSpace - KEEP_FREE
                val n = part.outputStream().use { SharedFiles.copyAtMost(bytes, said.over(it), room) }
                if (n > room) throw NoSpace()
                if (!part.renameTo(to)) throw IOException("could not keep $name")
            } finally {
                part.delete()
            }
            if (name != CHATS) brought++
        }
        return brought
    }

    private operator fun MatchResult.component1() = value
    private operator fun MatchResult.component2() = groupValues[1]
    private operator fun MatchResult.component3() = groupValues[2]

    private fun uri(call: MethodCall) = Uri.parse(call.argument<String>("uri")!!)

    private fun input(context: Context, call: MethodCall): InputStream =
        context.contentResolver.openInputStream(uri(call)) ?: throw FileNotFoundException()

    /** Each file in the backup's zip, opened with "key" past a header of "headerLength". */
    private fun entries(context: Context, call: MethodCall, use: (String, InputStream) -> Unit) {
        input(context, call).use { raw ->
            val header = call.argument<ByteArray>("header")!!
            if (!read(raw, header.size).contentEquals(header)) throw IOException("another file")
            val opened = Opening(raw, call.argument<ByteArray>("key")!!)
            val zip = ZipInputStream(opened)
            while (true) {
                val entry = zip.nextEntry ?: break
                use(entry.name, zip)
            }
            // To the last piece: one cut off in the zip's closing list shows here.
            val rest = ByteArray(PIECE)
            while (opened.read(rest) >= 0) Unit
        }
    }

    private fun read(from: InputStream, length: Int): ByteArray {
        val bytes = ByteArray(length)
        var n = 0
        while (n < length) {
            val got = from.read(bytes, n, length - n)
            if (got < 0) throw EOFException()
            n += got
        }
        return bytes
    }

    /** Bytes done so far, said at most once a megabyte. */
    private class Progress(private val say: (Long) -> Unit) {
        private var done = 0L
        private var said = 0L

        fun over(out: OutputStream) = object : OutputStream() {
            override fun write(b: Int) = write(byteArrayOf(b.toByte()), 0, 1)
            override fun write(b: ByteArray, off: Int, len: Int) {
                out.write(b, off, len)
                done += len
                if (done - said < 1024 * 1024) return
                said = done
                val now = done
                main.post { say(now) }
            }

            override fun close() = out.close()
        }
    }

    private class NoSpace : IOException("not enough space")

    /** [entries] cut short: the one thing looked for. */
    private class Found(val bytes: ByteArray) : RuntimeException()

    private fun work(activity: Activity, result: MethodChannel.Result, screenOn: Boolean, work: () -> Any?) {
        if (screenOn) activity.window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
        fun done(say: () -> Unit) = main.post {
            if (screenOn) activity.window.clearFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
            say()
        }
        Thread {
            try {
                val answer = work()
                done { result.success(if (answer == Unit) null else answer) }
            } catch (e: Found) {
                done { result.success(e.bytes) }
            } catch (e: Throwable) {
                val code = when (e) {
                    is NoSpace -> "no_space"
                    // the file is gone, or the app may not touch it any more
                    is FileNotFoundException, is SecurityException -> "gone"
                    is GeneralSecurityException, is EOFException -> "damaged"
                    else -> if (e.cause is GeneralSecurityException) "damaged" else "failed"
                }
                done { result.error(code, e.toString(), null) }
            }
        }.start()
    }

    // ---- the lock ------------------------------------------------------

    private fun cipher(mode: Int, key: ByteArray, number: Int, last: Boolean): Cipher {
        // Never the same twice under one key: the key is the file's own.
        val nonce = ByteBuffer.allocate(12).putInt(7, number).put(11, if (last) 1 else 0).array()
        return Cipher.getInstance("AES/GCM/NoPadding").apply {
            init(mode, SecretKeySpec(key, "AES"), GCMParameterSpec(TAG * 8, nonce))
        }
    }

    private class Sealing(private val out: OutputStream, private val key: ByteArray) : OutputStream() {
        private val piece = ByteArray(PIECE)
        private var n = 0
        private var number = 0
        var written = 0L
            private set

        override fun write(b: Int) = write(byteArrayOf(b.toByte()), 0, 1)

        override fun write(b: ByteArray, off: Int, len: Int) {
            var at = off
            while (at < off + len) {
                if (n == PIECE) seal(last = false)
                val some = minOf(PIECE - n, off + len - at)
                System.arraycopy(b, at, piece, n, some)
                n += some
                at += some
            }
        }

        /** The last piece; the stream below is the caller's to close. */
        fun finish() = seal(last = true)

        private fun seal(last: Boolean) {
            val sealed = cipher(Cipher.ENCRYPT_MODE, key, number, last).doFinal(piece, 0, n)
            number = Math.addExact(number, 1)
            out.write(sealed)
            written += sealed.size
            n = 0
        }
    }

    private class Opening(from: InputStream, private val key: ByteArray) : InputStream() {
        private val from = PushbackInputStream(from.buffered(PIECE))
        private val sealed = ByteArray(PIECE + TAG)
        private var piece = ByteArray(0)
        private var at = 0
        private var number = 0
        private var last = false

        override fun read(): Int {
            val one = ByteArray(1)
            return if (read(one, 0, 1) < 0) -1 else one[0].toInt() and 0xff
        }

        override fun read(b: ByteArray, off: Int, len: Int): Int {
            if (len == 0) return 0
            while (at == piece.size) {
                if (last) return -1
                open()
            }
            val some = minOf(len, piece.size - at)
            System.arraycopy(piece, at, b, off, some)
            at += some
            return some
        }

        private fun open() {
            var n = 0
            while (n < sealed.size) {
                val got = from.read(sealed, n, sealed.size - n)
                if (got < 0) break
                n += got
            }
            val next = from.read()
            if (next >= 0) from.unread(next)
            last = next < 0
            if (n < TAG) throw EOFException()
            try {
                piece = cipher(Cipher.DECRYPT_MODE, key, number++, last).doFinal(sealed, 0, n)
            } catch (e: GeneralSecurityException) {
                // ZipInputStream passes an IOException on as it is
                throw IOException("piece ${number - 1} does not open", e)
            }
            at = 0
        }
    }

    /**
     * scrypt (RFC 7914): a password into a key, made slow and hungry for
     * memory on purpose, so guessing passwords for a stolen backup is too.
     * Android has no public one, and the one we have in Dart takes 12 s on a
     * desktop for what [n], [r] and [p] a backup uses. The RFC's test vectors
     * are in integration_test/backup_test.dart.
     */
    private fun scrypt(password: ByteArray, salt: ByteArray, n: Int, r: Int, p: Int, length: Int): ByteArray {
        // Read from a file's header: one asking for a gigabyte is not ours.
        require(n > 1 && n and (n - 1) == 0 && r in 1..16 && p in 1..16 && 128L * n * r <= 64 * 1024 * 1024)
        val words = 32 * r
        val blocks = pbkdf2(password, salt, p * words * 4)
        val ints = ByteBuffer.wrap(blocks).order(java.nio.ByteOrder.LITTLE_ENDIAN).asIntBuffer()
        val v = IntArray(words * n)
        val x = IntArray(words)
        val y = IntArray(words)
        for (block in 0 until p) {
            ints.position(block * words)
            ints.get(x)
            for (i in 0 until n) {
                System.arraycopy(x, 0, v, i * words, words)
                mix(x, y, r)
            }
            for (i in 0 until n) {
                val j = (x[words - 16] and (n - 1)) * words
                for (k in 0 until words) x[k] = x[k] xor v[j + k]
                mix(x, y, r)
            }
            ints.position(block * words)
            ints.put(x)
        }
        return pbkdf2(password, blocks, length)
    }

    /** scryptBlockMix: [x] in place, [y] to work in. */
    private fun mix(x: IntArray, y: IntArray, r: Int) {
        val t = IntArray(16)
        System.arraycopy(x, (2 * r - 1) * 16, t, 0, 16)
        for (i in 0 until 2 * r) {
            for (k in 0 until 16) t[k] = t[k] xor x[i * 16 + k]
            salsa8(t)
            // even ones to the front, odd ones behind them
            System.arraycopy(t, 0, y, (i / 2 + (i and 1) * r) * 16, 16)
        }
        System.arraycopy(y, 0, x, 0, x.size)
    }

    private fun salsa8(b: IntArray) {
        var x0 = b[0]; var x1 = b[1]; var x2 = b[2]; var x3 = b[3]
        var x4 = b[4]; var x5 = b[5]; var x6 = b[6]; var x7 = b[7]
        var x8 = b[8]; var x9 = b[9]; var x10 = b[10]; var x11 = b[11]
        var x12 = b[12]; var x13 = b[13]; var x14 = b[14]; var x15 = b[15]
        repeat(4) {
            x4 = x4 xor (x0 + x12).rotateLeft(7); x8 = x8 xor (x4 + x0).rotateLeft(9)
            x12 = x12 xor (x8 + x4).rotateLeft(13); x0 = x0 xor (x12 + x8).rotateLeft(18)
            x9 = x9 xor (x5 + x1).rotateLeft(7); x13 = x13 xor (x9 + x5).rotateLeft(9)
            x1 = x1 xor (x13 + x9).rotateLeft(13); x5 = x5 xor (x1 + x13).rotateLeft(18)
            x14 = x14 xor (x10 + x6).rotateLeft(7); x2 = x2 xor (x14 + x10).rotateLeft(9)
            x6 = x6 xor (x2 + x14).rotateLeft(13); x10 = x10 xor (x6 + x2).rotateLeft(18)
            x3 = x3 xor (x15 + x11).rotateLeft(7); x7 = x7 xor (x3 + x15).rotateLeft(9)
            x11 = x11 xor (x7 + x3).rotateLeft(13); x15 = x15 xor (x11 + x7).rotateLeft(18)
            x1 = x1 xor (x0 + x3).rotateLeft(7); x2 = x2 xor (x1 + x0).rotateLeft(9)
            x3 = x3 xor (x2 + x1).rotateLeft(13); x0 = x0 xor (x3 + x2).rotateLeft(18)
            x6 = x6 xor (x5 + x4).rotateLeft(7); x7 = x7 xor (x6 + x5).rotateLeft(9)
            x4 = x4 xor (x7 + x6).rotateLeft(13); x5 = x5 xor (x4 + x7).rotateLeft(18)
            x11 = x11 xor (x10 + x9).rotateLeft(7); x8 = x8 xor (x11 + x10).rotateLeft(9)
            x9 = x9 xor (x8 + x11).rotateLeft(13); x10 = x10 xor (x9 + x8).rotateLeft(18)
            x12 = x12 xor (x15 + x14).rotateLeft(7); x13 = x13 xor (x12 + x15).rotateLeft(9)
            x14 = x14 xor (x13 + x12).rotateLeft(13); x15 = x15 xor (x14 + x13).rotateLeft(18)
        }
        b[0] += x0; b[1] += x1; b[2] += x2; b[3] += x3; b[4] += x4; b[5] += x5; b[6] += x6; b[7] += x7
        b[8] += x8; b[9] += x9; b[10] += x10; b[11] += x11; b[12] += x12; b[13] += x13; b[14] += x14; b[15] += x15
    }

    /** PBKDF2-HMAC-SHA256 of one round, all scrypt uses. */
    private fun pbkdf2(password: ByteArray, salt: ByteArray, length: Int): ByteArray {
        val mac = Mac.getInstance("HmacSHA256").apply { init(SecretKeySpec(password, "HmacSHA256")) }
        val out = ByteArrayOutputStream()
        var i = 1
        while (out.size() < length) {
            mac.update(salt)
            out.write(mac.doFinal(ByteBuffer.allocate(4).putInt(i++).array()))
        }
        return out.toByteArray().copyOf(length)
    }
}
