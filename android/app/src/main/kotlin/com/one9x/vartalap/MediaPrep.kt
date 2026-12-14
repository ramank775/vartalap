package com.one9x.vartalap

import android.content.Context
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.graphics.Matrix
import android.media.ExifInterface
import android.media.MediaCodec
import android.media.MediaExtractor
import android.media.MediaFormat
import android.media.MediaMetadataRetriever
import android.media.MediaMuxer
import android.media.MediaScannerConnection
import android.os.Handler
import android.os.Looper
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.io.FileOutputStream
import java.nio.ByteBuffer
import kotlin.math.roundToInt

/**
 * The `vartalap/media` channel: a photo made ready to send (cropped and
 * turned as the user edited it), a sent video's thumbnail (SYNC_PROTOCOL
 * §24.4), a video cut to a part that fits the upload limit, and a photo or
 * video saved to the gallery. Framework APIs only, off the main thread;
 * null when it fails (a photo that will not decode is sent as picked, a
 * video without a thumbnail).
 */
object MediaPrep {
    private val main = Handler(Looper.getMainLooper())

    fun handle(context: Context, call: MethodCall, result: MethodChannel.Result) {
        val path = call.argument<String>("path")!!
        val out = call.argument<String>("out").orEmpty()
        val work: () -> Any? = when (call.method) {
            "photo" -> { ->
                photo(
                    path, out, call.argument<Int>("maxSide")!!, call.argument<Int>("quality")!!,
                    call.argument<Int>("turns") ?: 0, call.argument<List<Double>>("crop"),
                )
            }
            "videoThumbnail" -> { -> videoThumbnail(path, out) }
            "trimVideo" -> { ->
                trimVideo(
                    path, out, call.argument<Number>("startMs")!!.toLong(),
                    call.argument<Number>("endMs")!!.toLong(),
                )
            }
            "saveToGallery" -> { ->
                saveToGallery(context.applicationContext, path, call.argument<String>("name")!!)
            }
            else -> {
                result.notImplemented()
                return
            }
        }
        Thread {
            try {
                val answer = work()
                main.post { result.success(answer) }
            } catch (e: Throwable) {
                // OutOfMemoryError too. Dart logs why and goes on as with
                // null (a huge photo goes as picked).
                main.post { result.error("media_failed", e.toString(), null) }
            }
        }.start()
    }

    /**
     * [path], a photo or video, copied into the gallery's Vartalap folder as
     * [name]. WhatsApp's way: the app's own media folder (Android/media),
     * which the media scanner shows in the gallery and which takes no
     * permission on any Android; it goes when the app is uninstalled. A
     * file already there is left as it is.
     */
    private fun saveToGallery(context: Context, path: String, name: String): Boolean {
        require(name.isNotEmpty() && !name.contains('/') && !name.startsWith("."))
        val media = context.externalMediaDirs.firstOrNull() ?: return false
        val dir = File(media, "Vartalap").apply { mkdirs() }
        val to = File(dir, name)
        if (to.exists()) return true
        // Copied under a hidden name and synced to disk, so no gallery
        // shows half a file, even after a power cut.
        val part = File(dir, ".$name.part")
        FileOutputStream(part).use { out ->
            File(path).inputStream().use { it.copyTo(out) }
            out.fd.sync()
        }
        if (!part.renameTo(to)) return false
        MediaScannerConnection.scanFile(context, arrayOf(to.path), null, null)
        return true
    }

    /**
     * [path] as a JPEG at most [maxSide] pixels on its long side, turned
     * upright, then [turns] quarter turns clockwise, then cut to [crop]
     * (left, top, right, bottom as fractions of the turned photo), with no
     * EXIF (so no location) left in it. [width, height].
     */
    private fun photo(
        path: String, out: String, maxSide: Int, quality: Int, turns: Int, crop: List<Double>?,
    ): List<Int>? {
        val bounds = BitmapFactory.Options().apply { inJustDecodeBounds = true }
        BitmapFactory.decodeFile(path, bounds)
        val long = maxOf(bounds.outWidth, bounds.outHeight)
        if (long <= 0) return null
        // Decode at a power-of-two fraction that still covers about the
        // target (the kept part of it, when cropped), so a 50 MP photo
        // never sits whole in memory.
        val kept = crop?.let { maxOf(it[2] - it[0], it[3] - it[1]) } ?: 1.0
        var sample = 1
        while (long * kept / (sample * 2) >= maxSide * 3 / 4) sample *= 2
        val decoded = BitmapFactory.decodeFile(path, BitmapFactory.Options().apply {
            inSampleSize = sample
        }) ?: return null
        val matrix = Matrix()
        when (ExifInterface(path).getAttributeInt(
            ExifInterface.TAG_ORIENTATION, ExifInterface.ORIENTATION_NORMAL
        )) {
            ExifInterface.ORIENTATION_ROTATE_90 -> matrix.postRotate(90f)
            ExifInterface.ORIENTATION_ROTATE_180 -> matrix.postRotate(180f)
            ExifInterface.ORIENTATION_ROTATE_270 -> matrix.postRotate(270f)
        }
        matrix.postRotate(90f * turns)
        var turned = Bitmap.createBitmap(decoded, 0, 0, decoded.width, decoded.height, matrix, true)
        if (crop != null && crop.size == 4) {
            val x = (crop[0] * turned.width).roundToInt().coerceIn(0, turned.width - 1)
            val y = (crop[1] * turned.height).roundToInt().coerceIn(0, turned.height - 1)
            val w = ((crop[2] - crop[0]) * turned.width).roundToInt().coerceIn(1, turned.width - x)
            val h = ((crop[3] - crop[1]) * turned.height).roundToInt().coerceIn(1, turned.height - y)
            turned = Bitmap.createBitmap(turned, x, y, w, h)
        }
        val scale = maxSide.toFloat() / maxOf(turned.width, turned.height)
        val ready = if (scale < 1f) Bitmap.createScaledBitmap(
            turned,
            (turned.width * scale).roundToInt().coerceAtLeast(1),
            (turned.height * scale).roundToInt().coerceAtLeast(1),
            true,
        ) else turned
        FileOutputStream(out).use { ready.compress(Bitmap.CompressFormat.JPEG, quality, it) }
        return listOf(ready.width, ready.height)
    }

    /**
     * [path] from [startMs] to [endMs] into [out] as an MP4, its samples
     * copied as they are (no re-encode, so quick and no quality lost). It
     * starts at the key frame at or before [startMs], a second or two
     * early at most. The new file's size.
     */
    private fun trimVideo(path: String, out: String, startMs: Long, endMs: Long): Long? {
        val extractor = MediaExtractor()
        var muxer: MediaMuxer? = null
        try {
            extractor.setDataSource(path)
            val m = MediaMuxer(out, MediaMuxer.OutputFormat.MUXER_OUTPUT_MPEG_4)
            muxer = m
            val tracks = HashMap<Int, Int>()
            var bufferSize = 1 shl 20
            for (i in 0 until extractor.trackCount) {
                val format = extractor.getTrackFormat(i)
                val mime = format.getString(MediaFormat.KEY_MIME) ?: continue
                if (!mime.startsWith("video/") && !mime.startsWith("audio/")) continue
                extractor.selectTrack(i)
                tracks[i] = m.addTrack(format)
                if (format.containsKey(MediaFormat.KEY_MAX_INPUT_SIZE)) {
                    bufferSize = maxOf(bufferSize, format.getInteger(MediaFormat.KEY_MAX_INPUT_SIZE))
                }
            }
            if (tracks.isEmpty()) return null
            val retriever = MediaMetadataRetriever()
            try {
                retriever.setDataSource(path)
                m.setOrientationHint(
                    retriever.extractMetadata(MediaMetadataRetriever.METADATA_KEY_VIDEO_ROTATION)
                        ?.toIntOrNull() ?: 0
                )
            } finally {
                retriever.release()
            }
            m.start()
            extractor.seekTo(startMs * 1000, MediaExtractor.SEEK_TO_PREVIOUS_SYNC)
            val buffer = ByteBuffer.allocate(bufferSize)
            val info = MediaCodec.BufferInfo()
            var base = -1L
            while (true) {
                val track = extractor.sampleTrackIndex
                val time = extractor.sampleTime
                if (track < 0 || time > endMs * 1000) break
                if (base < 0) base = time
                info.offset = 0
                info.size = extractor.readSampleData(buffer, 0)
                if (info.size < 0) break
                info.presentationTimeUs = time - base
                info.flags = if (extractor.sampleFlags and MediaExtractor.SAMPLE_FLAG_SYNC != 0) {
                    MediaCodec.BUFFER_FLAG_KEY_FRAME
                } else 0
                if (info.presentationTimeUs >= 0) m.writeSampleData(tracks[track]!!, buffer, info)
                extractor.advance()
            }
            m.stop()
            return File(out).length()
        } finally {
            try {
                muxer?.release()
            } catch (_: Exception) {
                // stop() failed: nothing was written
            }
            extractor.release()
        }
    }

    /**
     * A small JPEG of [path]'s first frame, 320 pixels on its long side,
     * into [out]; the video's upright size and length.
     */
    private fun videoThumbnail(path: String, out: String): Map<String, Int>? {
        val retriever = MediaMetadataRetriever()
        try {
            retriever.setDataSource(path)
            val frame = retriever.getFrameAtTime(0) ?: return null
            val scale = 320f / maxOf(frame.width, frame.height)
            val small = if (scale < 1f) Bitmap.createScaledBitmap(
                frame, (frame.width * scale).toInt(), (frame.height * scale).toInt(), true
            ) else frame
            FileOutputStream(out).use { small.compress(Bitmap.CompressFormat.JPEG, 60, it) }
            fun meta(key: Int) =
                retriever.extractMetadata(key)?.toIntOrNull() ?: 0
            val turned = meta(MediaMetadataRetriever.METADATA_KEY_VIDEO_ROTATION) % 180 != 0
            val w = meta(MediaMetadataRetriever.METADATA_KEY_VIDEO_WIDTH)
            val h = meta(MediaMetadataRetriever.METADATA_KEY_VIDEO_HEIGHT)
            return mapOf(
                "width" to if (turned) h else w,
                "height" to if (turned) w else h,
                "durationMs" to meta(MediaMetadataRetriever.METADATA_KEY_DURATION),
            )
        } finally {
            retriever.release()
        }
    }
}
