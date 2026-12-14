package com.one9x.vartalap

import android.content.Context
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.graphics.Matrix
import android.graphics.SurfaceTexture
import android.media.ExifInterface
import android.media.MediaCodec
import android.media.MediaCodecInfo
import android.media.MediaExtractor
import android.media.MediaFormat
import android.media.MediaMetadataRetriever
import android.media.MediaMuxer
import android.media.MediaScannerConnection
import android.opengl.EGL14
import android.opengl.EGLConfig
import android.opengl.EGLExt
import android.opengl.GLES11Ext
import android.opengl.GLES20
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.view.Surface
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.io.FileOutputStream
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.util.concurrent.Semaphore
import java.util.concurrent.TimeUnit
import kotlin.math.roundToInt
import kotlin.math.sqrt

/**
 * The `vartalap/media` channel: a photo made ready to send (cropped and
 * turned as the user edited it), a sent video's thumbnail (SYNC_PROTOCOL
 * §24.4), a video cut to a part that fits the upload limit or compressed,
 * and a photo or video saved to the gallery. Framework APIs only, off the
 * main thread; null when it fails (a photo that will not decode is sent as
 * picked, a video without a thumbnail).
 */
object MediaPrep {
    private val main = Handler(Looper.getMainLooper())
    private const val MAX_FPS = 30

    // Android 12+ raises a VBR bitrate under its minimum quality (AOSP's
    // H.264 floor: 2.25 bits a pixel at 720p), which would overshoot the
    // size planned: a long video gets fewer pixels instead (WhatsApp's way).
    private const val MIN_BITS_PER_PIXEL = 2.25f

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
            "compressVideo" -> { ->
                compressVideo(
                    path, out, call.argument<Number>("startMs")!!.toLong(),
                    call.argument<Number>("endMs")!!.toLong(),
                    call.argument<Int>("maxSide")!!, call.argument<Int>("bitrate")!!,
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
            m.setOrientationHint(rotation(path))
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

    /** How far [path] is turned to stand upright, for the player (degrees). */
    private fun rotation(path: String): Int {
        val retriever = MediaMetadataRetriever()
        try {
            retriever.setDataSource(path)
            return retriever.extractMetadata(MediaMetadataRetriever.METADATA_KEY_VIDEO_ROTATION)
                ?.toIntOrNull() ?: 0
        } finally {
            retriever.release()
        }
    }

    /**
     * [path] from [startMs] to [endMs] made smaller to send (WhatsApp's
     * way) into [out]: H.264, which every phone plays, at [bitrate] bits a
     * second, at most [maxSide] pixels on its long side and 30 frames a
     * second; the sound copied as it is. Each frame is decoded onto a GL
     * texture and drawn, scaled, onto the encoder's input surface (AOSP
     * CTS ExtractDecodeEditEncodeMuxTest), so no pixels pass through here.
     * Kept as stored and turned by the player, like [trimVideo]. The new
     * file's size; throws when the phone cannot (Dart then cuts it as
     * before), sound that will not go along included.
     */
    private fun compressVideo(
        path: String, out: String, startMs: Long, endMs: Long, maxSide: Int, bitrate: Int,
    ): Long {
        val startUs = startMs * 1000
        val endUs = endMs * 1000
        val frames = MediaExtractor()
        val sound = MediaExtractor()
        var decoder: MediaCodec? = null
        var encoder: MediaCodec? = null
        var gl: Gl? = null
        var muxer: MediaMuxer? = null
        var muxing = false
        try {
            fun mime(e: MediaExtractor, i: Int) =
                e.getTrackFormat(i).getString(MediaFormat.KEY_MIME).orEmpty()
            frames.setDataSource(path)
            val videoIn = (0 until frames.trackCount).first { mime(frames, it).startsWith("video/") }
            frames.selectTrack(videoIn)
            val format = frames.getTrackFormat(videoIn)
            sound.setDataSource(path)
            val audioIn = (0 until sound.trackCount).firstOrNull { mime(sound, it).startsWith("audio/") }
            audioIn?.let { sound.selectTrack(it) }

            val w = format.getInteger(MediaFormat.KEY_WIDTH)
            val h = format.getInteger(MediaFormat.KEY_HEIGHT)
            val scale = minOf(
                1f, maxSide.toFloat() / maxOf(w, h), sqrt(bitrate / (MIN_BITS_PER_PIXEL * w * h)),
            )
            val width = (w * scale / 2).roundToInt() * 2
            val height = (h * scale / 2).roundToInt() * 2
            val fps = try {
                format.getInteger(MediaFormat.KEY_FRAME_RATE)
            } catch (_: Exception) {
                try {
                    format.getFloat(MediaFormat.KEY_FRAME_RATE).roundToInt()
                } catch (_: Exception) {
                    0
                }
            }.let { if (it in 1..MAX_FPS) it else MAX_FPS }

            val enc = MediaCodec.createEncoderByType(MediaFormat.MIMETYPE_VIDEO_AVC)
            encoder = enc
            enc.configure(
                MediaFormat.createVideoFormat(MediaFormat.MIMETYPE_VIDEO_AVC, width, height).apply {
                    setInteger(
                        MediaFormat.KEY_COLOR_FORMAT,
                        MediaCodecInfo.CodecCapabilities.COLOR_FormatSurface,
                    )
                    setInteger(MediaFormat.KEY_BIT_RATE, bitrate)
                    setInteger(MediaFormat.KEY_FRAME_RATE, fps)
                    setInteger(MediaFormat.KEY_I_FRAME_INTERVAL, 2)
                },
                null, null, MediaCodec.CONFIGURE_FLAG_ENCODE,
            )
            val g = Gl(enc.createInputSurface(), width, height)
            gl = g
            enc.start()

            // HDR drawn as it is would look washed out: the decoder maps it
            // to SDR (Android 13+), or this phone cannot send it smaller.
            val hdr = format.containsKey(MediaFormat.KEY_COLOR_TRANSFER) &&
                format.getInteger(MediaFormat.KEY_COLOR_TRANSFER).let {
                    it == MediaFormat.COLOR_TRANSFER_ST2084 || it == MediaFormat.COLOR_TRANSFER_HLG
                }
            if (hdr) {
                check(Build.VERSION.SDK_INT >= 33) { "HDR video before Android 13" }
                format.setInteger(
                    MediaFormat.KEY_COLOR_TRANSFER_REQUEST, MediaFormat.COLOR_TRANSFER_SDR_VIDEO,
                )
            }
            // decoded as stored: the player turns it (orientation hint)
            format.setInteger(MediaFormat.KEY_ROTATION, 0)
            val dec = MediaCodec.createDecoderByType(format.getString(MediaFormat.KEY_MIME)!!)
            decoder = dec
            dec.configure(format, g.decoderSurface, null, 0)
            if (hdr) {
                val sdr = dec.inputFormat.let {
                    it.containsKey(MediaFormat.KEY_COLOR_TRANSFER_REQUEST) &&
                        it.getInteger(MediaFormat.KEY_COLOR_TRANSFER_REQUEST) ==
                        MediaFormat.COLOR_TRANSFER_SDR_VIDEO
                }
                check(sdr) { "the decoder cannot map HDR to SDR" }
            }
            dec.start()

            val m = MediaMuxer(out, MediaMuxer.OutputFormat.MUXER_OUTPUT_MPEG_4)
            muxer = m
            m.setOrientationHint(rotation(path))
            var videoOut = -1
            var audioOut = -1
            frames.seekTo(startUs, MediaExtractor.SEEK_TO_PREVIOUS_SYNC)
            sound.seekTo(startUs, MediaExtractor.SEEK_TO_PREVIOUS_SYNC)

            // The sound, as it is, up to [us] (source time): written along
            // with the frames so the file stays interleaved.
            val audioFormat = audioIn?.let { sound.getTrackFormat(it) }
            val audioBuffer = ByteBuffer.allocate(
                audioFormat?.takeIf { it.containsKey(MediaFormat.KEY_MAX_INPUT_SIZE) }
                    ?.getInteger(MediaFormat.KEY_MAX_INPUT_SIZE)?.coerceAtLeast(1 shl 16)
                    ?: (1 shl 18)
            )
            val audioInfo = MediaCodec.BufferInfo()
            var audioDone = audioIn == null
            fun soundUpTo(us: Long) {
                while (!audioDone) {
                    val t = sound.sampleTime
                    if (t < 0 || t > endUs) {
                        audioDone = true
                        return
                    }
                    if (t > us) return
                    val size = sound.readSampleData(audioBuffer, 0)
                    if (size > 0 && t >= startUs) {
                        audioInfo.set(0, size, t - startUs, 0)
                        m.writeSampleData(audioOut, audioBuffer, audioInfo)
                    }
                    sound.advance()
                }
            }

            // At most [MAX_FPS] frames a second: a frame is kept when it
            // reaches the next slot (a quarter slot early is fine, for
            // jitter), so a slower video keeps every frame.
            val slot = 1_000_000L / MAX_FPS
            var kept = 0L
            val info = MediaCodec.BufferInfo()
            var inputDone = false
            var decoded = false
            var encoded = false
            var moved = System.nanoTime()
            while (!encoded) {
                // a codec that stops answering fails it instead of hanging
                check(System.nanoTime() - moved < 10_000_000_000L) { "the codecs stalled" }
                if (!inputDone) {
                    val i = dec.dequeueInputBuffer(10_000)
                    if (i >= 0) {
                        val t = frames.sampleTime
                        if (t < 0 || t > endUs) {
                            dec.queueInputBuffer(i, 0, 0, 0, MediaCodec.BUFFER_FLAG_END_OF_STREAM)
                            inputDone = true
                        } else {
                            val size = frames.readSampleData(dec.getInputBuffer(i)!!, 0)
                            dec.queueInputBuffer(i, 0, size.coerceAtLeast(0), t, 0)
                            frames.advance()
                        }
                    }
                }
                if (!decoded) {
                    val o = dec.dequeueOutputBuffer(info, 10_000)
                    if (o >= 0) {
                        moved = System.nanoTime()
                        val t = info.presentationTimeUs
                        val keep = info.size > 0 && t in startUs..endUs &&
                            t - startUs >= kept * slot - slot / 4
                        dec.releaseOutputBuffer(o, keep)
                        if (keep) {
                            g.draw((t - startUs) * 1000)
                            kept++
                        }
                        if (info.flags and MediaCodec.BUFFER_FLAG_END_OF_STREAM != 0) {
                            check(kept > 0) { "no frames in that part" }
                            enc.signalEndOfInputStream()
                            decoded = true
                        }
                    }
                }
                while (true) {
                    val o = enc.dequeueOutputBuffer(info, if (decoded) 10_000 else 0)
                    if (o == MediaCodec.INFO_TRY_AGAIN_LATER) break
                    if (o == MediaCodec.INFO_OUTPUT_FORMAT_CHANGED) {
                        videoOut = m.addTrack(enc.outputFormat)
                        // throws for sound an MP4 cannot hold: never sent mute
                        if (audioFormat != null) audioOut = m.addTrack(audioFormat)
                        m.start()
                        muxing = true
                    } else if (o >= 0) {
                        moved = System.nanoTime()
                        if (info.flags and MediaCodec.BUFFER_FLAG_CODEC_CONFIG != 0) info.size = 0
                        if (info.size > 0) {
                            check(muxing) { "no format from the encoder" }
                            m.writeSampleData(videoOut, enc.getOutputBuffer(o)!!, info)
                            soundUpTo(info.presentationTimeUs + startUs)
                        }
                        enc.releaseOutputBuffer(o, false)
                        if (info.flags and MediaCodec.BUFFER_FLAG_END_OF_STREAM != 0) {
                            encoded = true
                            break
                        }
                    }
                }
            }
            soundUpTo(endUs)
            m.stop()
            return File(out).length()
        } catch (e: Throwable) {
            File(out).delete()
            throw e
        } finally {
            fun quietly(release: () -> Unit) = try {
                release()
            } catch (_: Exception) {
                // already failed or stopped: nothing more to free
            }
            decoder?.let { quietly(it::stop); quietly(it::release) }
            encoder?.let { quietly(it::stop); quietly(it::release) }
            gl?.let { quietly(it::release) }
            muxer?.let { quietly(it::release) }
            frames.release()
            sound.release()
        }
    }

    /**
     * The GL half of [compressVideo]: an EGL window on the encoder's
     * [input] surface, and a texture the decoder draws into
     * ([decoderSurface]); [draw] puts its latest frame on the encoder,
     * scaled to [width] x [height].
     */
    private class Gl(private val input: Surface, private val width: Int, private val height: Int) {
        private var display = EGL14.EGL_NO_DISPLAY
        private var context = EGL14.EGL_NO_CONTEXT
        private var surface = EGL14.EGL_NO_SURFACE
        private var texture: SurfaceTexture? = null
        var decoderSurface: Surface? = null
            private set
        private var program = 0
        private val ready = Semaphore(0)
        private val matrix = FloatArray(16)

        // x, y, s, t: the whole frame as a strip of two triangles
        private val quad = ByteBuffer.allocateDirect(16 * 4).order(ByteOrder.nativeOrder())
            .asFloatBuffer().put(floatArrayOf(-1f, -1f, 0f, 0f, 1f, -1f, 1f, 0f, -1f, 1f, 0f, 1f, 1f, 1f, 1f, 1f))

        init {
            try {
                display = EGL14.eglGetDisplay(EGL14.EGL_DEFAULT_DISPLAY)
                val version = IntArray(2)
                check(EGL14.eglInitialize(display, version, 0, version, 1)) { "eglInitialize" }
                val configs = arrayOfNulls<EGLConfig>(1)
                val count = IntArray(1)
                EGL14.eglChooseConfig(
                    display,
                    intArrayOf(
                        EGL14.EGL_RED_SIZE, 8, EGL14.EGL_GREEN_SIZE, 8, EGL14.EGL_BLUE_SIZE, 8,
                        EGL14.EGL_RENDERABLE_TYPE, EGL14.EGL_OPENGL_ES2_BIT,
                        EGL_RECORDABLE_ANDROID, 1, EGL14.EGL_NONE,
                    ),
                    0, configs, 0, 1, count, 0,
                )
                check(count[0] > 0) { "no recordable EGL config" }
                context = EGL14.eglCreateContext(
                    display, configs[0], EGL14.EGL_NO_CONTEXT,
                    intArrayOf(EGL14.EGL_CONTEXT_CLIENT_VERSION, 2, EGL14.EGL_NONE), 0,
                )
                check(context != EGL14.EGL_NO_CONTEXT) { "eglCreateContext" }
                surface = EGL14.eglCreateWindowSurface(
                    display, configs[0], input, intArrayOf(EGL14.EGL_NONE), 0,
                )
                check(surface != EGL14.EGL_NO_SURFACE) { "eglCreateWindowSurface" }
                check(EGL14.eglMakeCurrent(display, surface, surface, context)) { "eglMakeCurrent" }

                val ids = IntArray(1)
                GLES20.glGenTextures(1, ids, 0)
                GLES20.glBindTexture(GLES11Ext.GL_TEXTURE_EXTERNAL_OES, ids[0])
                for ((key, value) in listOf(
                    GLES20.GL_TEXTURE_MIN_FILTER to GLES20.GL_LINEAR,
                    GLES20.GL_TEXTURE_MAG_FILTER to GLES20.GL_LINEAR,
                    GLES20.GL_TEXTURE_WRAP_S to GLES20.GL_CLAMP_TO_EDGE,
                    GLES20.GL_TEXTURE_WRAP_T to GLES20.GL_CLAMP_TO_EDGE,
                )) GLES20.glTexParameteri(GLES11Ext.GL_TEXTURE_EXTERNAL_OES, key, value)
                // Frames are announced on the main thread; this one waits.
                texture = SurfaceTexture(ids[0]).apply {
                    setOnFrameAvailableListener({ ready.release() }, main)
                }
                decoderSurface = Surface(texture)

                program = GLES20.glCreateProgram()
                GLES20.glAttachShader(program, shader(GLES20.GL_VERTEX_SHADER, VERTEX))
                GLES20.glAttachShader(program, shader(GLES20.GL_FRAGMENT_SHADER, FRAGMENT))
                GLES20.glLinkProgram(program)
                val linked = IntArray(1)
                GLES20.glGetProgramiv(program, GLES20.GL_LINK_STATUS, linked, 0)
                check(linked[0] != 0) { "link: ${GLES20.glGetProgramInfoLog(program)}" }
            } catch (e: Throwable) {
                release()
                throw e
            }
        }

        private fun shader(type: Int, source: String): Int {
            val s = GLES20.glCreateShader(type)
            GLES20.glShaderSource(s, source)
            GLES20.glCompileShader(s)
            val compiled = IntArray(1)
            GLES20.glGetShaderiv(s, GLES20.GL_COMPILE_STATUS, compiled, 0)
            check(compiled[0] != 0) { "shader: ${GLES20.glGetShaderInfoLog(s)}" }
            return s
        }

        /** The frame the decoder just released, onto the encoder at [ptsNs]. */
        fun draw(ptsNs: Long) {
            check(ready.tryAcquire(5, TimeUnit.SECONDS)) { "no frame from the decoder" }
            val st = texture!!
            st.updateTexImage()
            st.getTransformMatrix(matrix)
            GLES20.glViewport(0, 0, width, height)
            GLES20.glUseProgram(program)
            GLES20.glUniformMatrix4fv(
                GLES20.glGetUniformLocation(program, "uTransform"), 1, false, matrix, 0,
            )
            for ((name, offset) in listOf("aPosition" to 0, "aCoord" to 2)) {
                val at = GLES20.glGetAttribLocation(program, name)
                quad.position(offset)
                GLES20.glVertexAttribPointer(at, 2, GLES20.GL_FLOAT, false, 16, quad)
                GLES20.glEnableVertexAttribArray(at)
            }
            GLES20.glDrawArrays(GLES20.GL_TRIANGLE_STRIP, 0, 4)
            EGLExt.eglPresentationTimeANDROID(display, surface, ptsNs)
            check(EGL14.eglSwapBuffers(display, surface)) { "eglSwapBuffers" }
        }

        fun release() {
            decoderSurface?.release()
            texture?.release()
            if (display != EGL14.EGL_NO_DISPLAY) {
                EGL14.eglMakeCurrent(
                    display, EGL14.EGL_NO_SURFACE, EGL14.EGL_NO_SURFACE, EGL14.EGL_NO_CONTEXT,
                )
                if (surface != EGL14.EGL_NO_SURFACE) EGL14.eglDestroySurface(display, surface)
                if (context != EGL14.EGL_NO_CONTEXT) EGL14.eglDestroyContext(display, context)
                // No eglTerminate: the display is the app's, Flutter's too.
                EGL14.eglReleaseThread()
            }
            input.release()
        }

        private companion object {
            const val EGL_RECORDABLE_ANDROID = 0x3142
            const val VERTEX = """
                uniform mat4 uTransform;
                attribute vec4 aPosition;
                attribute vec4 aCoord;
                varying vec2 vCoord;
                void main() {
                    gl_Position = aPosition;
                    vCoord = (uTransform * aCoord).xy;
                }
            """
            const val FRAGMENT = """
                #extension GL_OES_EGL_image_external : require
                precision mediump float;
                varying vec2 vCoord;
                uniform samplerExternalOES sTexture;
                void main() {
                    gl_FragColor = texture2D(sTexture, vCoord);
                }
            """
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
