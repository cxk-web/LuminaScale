package com.luminascale.lumina_scale

import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.ImageDecoder
import android.graphics.ImageFormat
import android.graphics.Matrix
import android.graphics.Paint
import android.graphics.Rect
import android.media.ExifInterface
import android.media.MediaCodec
import android.media.MediaCodecInfo
import android.media.MediaExtractor
import android.media.MediaFormat
import android.media.MediaMetadataRetriever
import android.media.MediaMuxer
import android.os.Build
import android.os.PowerManager
import android.os.Process
import java.io.File
import java.io.FileInputStream
import java.io.FileOutputStream
import java.nio.ByteBuffer
import java.util.concurrent.ArrayBlockingQueue
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicInteger
import java.util.concurrent.atomic.AtomicLong
import java.util.concurrent.atomic.AtomicReference
import kotlin.math.abs
import kotlin.math.max
import kotlin.math.min
import kotlin.math.roundToInt
import kotlin.math.roundToLong

/**
 * Zero-FFmpeg Android Hardware Media Pipeline Bridge.
 * Uses Android built-in BitmapFactory / ImageDecoder / MediaMetadataRetriever /
 * MediaExtractor + MediaCodec + MediaMuxer + JNI liblumina_ncnn.so (Vulkan) to
 * save 30+ MB APK size and keep power/thermals low via hardware codecs.
 */
object MediaCodecBridge {

    private const val MAX_MOBILE_RGBA_BYTES = 256L * 1024L * 1024L
    private const val MAX_MOBILE_VIDEO_RGB_BYTES = 128L * 1024L * 1024L

    @Volatile
    private var nativeLoaded: Boolean = false

    private fun ensureNativeLoaded(): Boolean {
        if (nativeLoaded) return true
        return synchronized(this) {
            if (!nativeLoaded) {
                try {
                    System.loadLibrary("lumina_ncnn")
                    nativeLoaded = true
                } catch (_: Throwable) {
                    nativeLoaded = false
                }
            }
            nativeLoaded
        }
    }

    @JvmStatic external fun nativeSetVkCacheDir(cacheDir: String): Int
    @JvmStatic external fun nativeCreateEngine(gpuIndex: Int, tileSize: Int, useFp16: Int): Long
    @JvmStatic external fun nativeDestroyEngine(enginePtr: Long)
    @JvmStatic external fun nativeLoadUpscaler(enginePtr: Long, paramPath: String, binPath: String, nativeScale: Int): Int
    @JvmStatic external fun nativeLoadDemoire(enginePtr: Long, paramPath: String, binPath: String): Int
    @JvmStatic external fun nativeLoadRife(enginePtr: Long, paramPath: String, binPath: String, uhdMode: Int): Int
    @JvmStatic external fun nativeUpscaleRgb(
        enginePtr: Long,
        srcRgbBuf: ByteBuffer,
        srcW: Int,
        srcH: Int,
        targetScale: Int,
        dstRgbBuf: ByteBuffer,
        dstW: Int,
        dstH: Int,
        denoise: Float,
        sharpen: Float,
        demoire: Float,
        deblock: Int,
        antiAlias: Int
    ): Int
    @JvmStatic external fun nativeUpscaleRgba(
        enginePtr: Long,
        srcRgbaBuf: ByteBuffer,
        srcW: Int,
        srcH: Int,
        targetScale: Int,
        dstRgbaBuf: ByteBuffer,
        dstW: Int,
        dstH: Int,
        denoise: Float,
        sharpen: Float,
        demoire: Float,
        deblock: Int,
        antiAlias: Int
    ): Int
    @JvmStatic external fun nativeInterpolateRgb(
        enginePtr: Long,
        f0Buf: ByteBuffer,
        f1Buf: ByteBuffer,
        width: Int,
        height: Int,
        timestep: Float,
        dstBuf: ByteBuffer
    ): Int
    @JvmStatic external fun nativeYuv420ToRgb(
        yBuf: ByteBuffer,
        uBuf: ByteBuffer,
        vBuf: ByteBuffer,
        yRowStride: Int,
        yPixelStride: Int,
        uRowStride: Int,
        uPixelStride: Int,
        vRowStride: Int,
        vPixelStride: Int,
        cropLeft: Int,
        cropTop: Int,
        width: Int,
        height: Int,
        rotationDeg: Int,
        isBt601: Int,
        isFullRange: Int,
        outRgbBuf: ByteBuffer
    ): Int
    @JvmStatic external fun nativeRgbToYuv420(
        srcRgbBuf: ByteBuffer,
        width: Int,
        height: Int,
        yBuf: ByteBuffer,
        uBuf: ByteBuffer,
        vBuf: ByteBuffer,
        yRowStride: Int,
        yPixelStride: Int,
        uRowStride: Int,
        uPixelStride: Int,
        vRowStride: Int,
        vPixelStride: Int
    ): Int

    private val jobCancelTokens = ConcurrentHashMap<String, AtomicBoolean>()

    /** Pre-registers a job cancellation token before executor dispatch (prevents cancel races). */
    fun registerJob(jobId: String): AtomicBoolean =
        jobCancelTokens.computeIfAbsent(jobId) { AtomicBoolean(false) }

    fun cancelJob(jobId: String) {
        jobCancelTokens[jobId]?.set(true)
    }

    fun cancelAllJobs() {
        for (flag in jobCancelTokens.values) {
            flag.set(true)
        }
    }

    fun releaseJobToken(jobId: String) {
        jobCancelTokens.remove(jobId)
    }

    data class AndroidVideoProbe(
        val width: Int,
        val height: Int,
        val durationSecs: Double,
        val bitrateBps: Long,
        val fps: Double,
        val videoMime: String,
        val audioMime: String?,
        val fileSizeBytes: Long,
        val rotation: Int = 0
    )

    data class AndroidImageProbe(
        val width: Int,
        val height: Int,
        val hasAlpha: Boolean,
        val fileSizeBytes: Long,
        val mime: String
    )

    fun probeImage(path: String): AndroidImageProbe? {
        val file = File(path)
        if (!file.exists() || file.length() <= 0L) return null
        val opts = BitmapFactory.Options().apply { inJustDecodeBounds = true }
        BitmapFactory.decodeFile(path, opts)
        var w = opts.outWidth
        var h = opts.outHeight
        if (w <= 0 || h <= 0) {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
                val bmp = runCatching { decodeBitmapOriented(path) }.getOrNull() ?: return null
                val alpha = bmp.hasAlpha()
                w = bmp.width
                h = bmp.height
                bmp.recycle()
                return AndroidImageProbe(w, h, alpha, file.length(), opts.outMimeType ?: "image/*")
            }
            return null
        }
        val orientation = runCatching {
            ExifInterface(path).getAttributeInt(
                ExifInterface.TAG_ORIENTATION,
                ExifInterface.ORIENTATION_NORMAL
            )
        }.getOrDefault(ExifInterface.ORIENTATION_NORMAL)
        if (orientation == ExifInterface.ORIENTATION_ROTATE_90 ||
            orientation == ExifInterface.ORIENTATION_ROTATE_270 ||
            orientation == ExifInterface.ORIENTATION_TRANSPOSE ||
            orientation == ExifInterface.ORIENTATION_TRANSVERSE
        ) {
            val tmp = w
            w = h
            h = tmp
        }
        val mime = opts.outMimeType ?: "image/png"
        val hasAlpha = mime.contains("png", ignoreCase = true) ||
            mime.contains("webp", ignoreCase = true) ||
            mime.contains("gif", ignoreCase = true)
        return AndroidImageProbe(w, h, hasAlpha, file.length(), mime)
    }

    fun probeVideo(path: String): AndroidVideoProbe {
        val file = File(path)
        val extractor = MediaExtractor()
        var width = 0
        var height = 0
        var durationUs = 0L
        var bitrate = 0L
        var fps = 30.0
        var videoMime = "video/avc"
        var audioMime: String? = null
        var rotation = 0

        try {
            extractor.setDataSource(path)
            for (i in 0 until extractor.trackCount) {
                val fmt = extractor.getTrackFormat(i)
                val mime = fmt.getString(MediaFormat.KEY_MIME) ?: continue
                if (mime.startsWith("video/") && width == 0) {
                    videoMime = mime
                    width = fmt.getInteger(MediaFormat.KEY_WIDTH)
                    height = fmt.getInteger(MediaFormat.KEY_HEIGHT)
                    if (fmt.containsKey(MediaFormat.KEY_DURATION)) {
                        durationUs = fmt.getLong(MediaFormat.KEY_DURATION)
                    }
                    if (fmt.containsKey(MediaFormat.KEY_BIT_RATE)) {
                        bitrate = fmt.getInteger(MediaFormat.KEY_BIT_RATE).toLong()
                    }
                    if (fmt.containsKey(MediaFormat.KEY_FRAME_RATE)) {
                        fps = runCatching { fmt.getInteger(MediaFormat.KEY_FRAME_RATE).toDouble() }
                            .getOrElse {
                                runCatching { fmt.getFloat(MediaFormat.KEY_FRAME_RATE).toDouble() }
                                    .getOrDefault(30.0)
                            }
                    }
                    if (fmt.containsKey(MediaFormat.KEY_ROTATION)) {
                        rotation = fmt.getInteger(MediaFormat.KEY_ROTATION)
                    }
                } else if (mime.startsWith("audio/") && audioMime == null) {
                    audioMime = mime
                }
            }
        } finally {
            extractor.release()
        }

        if (rotation == 0 || durationUs <= 0L) {
            val mmr = MediaMetadataRetriever()
            try {
                mmr.setDataSource(path)
                if (rotation == 0) {
                    val rotStr = mmr.extractMetadata(MediaMetadataRetriever.METADATA_KEY_VIDEO_ROTATION)
                    rotation = rotStr?.toIntOrNull() ?: 0
                }
                if (durationUs <= 0L) {
                    val durMs = mmr.extractMetadata(MediaMetadataRetriever.METADATA_KEY_DURATION)?.toLongOrNull() ?: 0L
                    durationUs = durMs * 1000L
                }
            } catch (_: Throwable) {
            } finally {
                runCatching { mmr.release() }
            }
        }

        val normRot = ((rotation % 360) + 360) % 360
        if (normRot == 90 || normRot == 270) {
            val tmp = width
            width = height
            height = tmp
        }

        val durationSecs = durationUs / 1_000_000.0
        if (bitrate <= 0L && durationSecs > 0.1) {
            bitrate = ((file.length() * 8.0) / durationSecs).toLong()
        }

        return AndroidVideoProbe(
            width = width,
            height = height,
            durationSecs = durationSecs,
            bitrateBps = bitrate,
            fps = if (fps > 0.5 && fps <= 240.0) fps else 30.0,
            videoMime = videoMime,
            audioMime = audioMime,
            fileSizeBytes = file.length(),
            rotation = normRot
        )
    }

    fun decodeBitmapOriented(path: String): Bitmap {
        val file = File(path)
        if (!file.exists()) throw IllegalArgumentException("File not found: $path")
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
            val source = ImageDecoder.createSource(file)
            return ImageDecoder.decodeBitmap(source) { decoder, _, _ ->
                decoder.allocator = ImageDecoder.ALLOCATOR_SOFTWARE
                decoder.isMutableRequired = false
            }.let { bmp ->
                if (bmp.config == Bitmap.Config.ARGB_8888) bmp
                else bmp.copy(Bitmap.Config.ARGB_8888, false).also { bmp.recycle() }
            }
        }
        val opts = BitmapFactory.Options().apply {
            inPreferredConfig = Bitmap.Config.ARGB_8888
        }
        val raw = BitmapFactory.decodeFile(path, opts)
            ?: throw IllegalStateException("BitmapFactory failed to decode: $path")
        val orientation = runCatching {
            ExifInterface(path).getAttributeInt(
                ExifInterface.TAG_ORIENTATION,
                ExifInterface.ORIENTATION_NORMAL
            )
        }.getOrDefault(ExifInterface.ORIENTATION_NORMAL)
        val matrix = Matrix()
        when (orientation) {
            ExifInterface.ORIENTATION_ROTATE_90 -> matrix.postRotate(90f)
            ExifInterface.ORIENTATION_ROTATE_180 -> matrix.postRotate(180f)
            ExifInterface.ORIENTATION_ROTATE_270 -> matrix.postRotate(270f)
            ExifInterface.ORIENTATION_FLIP_HORIZONTAL -> matrix.postScale(-1f, 1f)
            ExifInterface.ORIENTATION_FLIP_VERTICAL -> matrix.postScale(1f, -1f)
            ExifInterface.ORIENTATION_TRANSPOSE -> {
                matrix.postRotate(90f)
                matrix.postScale(-1f, 1f)
            }
            ExifInterface.ORIENTATION_TRANSVERSE -> {
                matrix.postRotate(270f)
                matrix.postScale(-1f, 1f)
            }
            else -> return if (raw.config == Bitmap.Config.ARGB_8888) raw
            else raw.copy(Bitmap.Config.ARGB_8888, false).also { raw.recycle() }
        }
        val rotated = Bitmap.createBitmap(raw, 0, 0, raw.width, raw.height, matrix, true)
        if (rotated !== raw) raw.recycle()
        return if (rotated.config == Bitmap.Config.ARGB_8888) rotated
        else rotated.copy(Bitmap.Config.ARGB_8888, false).also { rotated.recycle() }
    }

    private fun extractVideoFrameBitmap(path: String, positionSecs: Double): Bitmap {
        val mmr = MediaMetadataRetriever()
        try {
            mmr.setDataSource(path)
            val timeUs = (max(0.0, positionSecs) * 1_000_000.0).toLong()
            val frame = mmr.getFrameAtTime(timeUs, MediaMetadataRetriever.OPTION_CLOSEST_SYNC)
                ?: mmr.getFrameAtTime(0L, MediaMetadataRetriever.OPTION_CLOSEST_SYNC)
                ?: throw IllegalStateException("MediaMetadataRetriever returned null for $path")
            return if (frame.config == Bitmap.Config.ARGB_8888) frame
            else frame.copy(Bitmap.Config.ARGB_8888, false).also { frame.recycle() }
        } finally {
            runCatching { mmr.release() }
        }
    }

    fun extractPreviewFrame(
        srcPath: String,
        outPath: String,
        isVideo: Boolean,
        positionSecs: Double,
        maxWidth: Int?,
        cropX: Int?,
        cropY: Int?,
        cropW: Int?,
        cropH: Int?,
        targetWidth: Int?,
        targetHeight: Int?
    ): Boolean {
        var bmp = if (isVideo) {
            extractVideoFrameBitmap(srcPath, positionSecs)
        } else {
            decodeBitmapOriented(srcPath)
        }
        try {
            if (cropX != null && cropY != null && cropW != null && cropH != null &&
                cropW > 0 && cropH > 0
            ) {
                val sx = cropX.coerceIn(0, max(0, bmp.width - 1))
                val sy = cropY.coerceIn(0, max(0, bmp.height - 1))
                val sw = cropW.coerceIn(1, bmp.width - sx)
                val sh = cropH.coerceIn(1, bmp.height - sy)
                val cropped = Bitmap.createBitmap(bmp, sx, sy, sw, sh)
                if (cropped !== bmp) {
                    bmp.recycle()
                    bmp = cropped
                }
            }
            if (targetWidth != null && targetHeight != null &&
                targetWidth > 0 && targetHeight > 0 &&
                (bmp.width != targetWidth || bmp.height != targetHeight)
            ) {
                val scaled = Bitmap.createScaledBitmap(bmp, targetWidth, targetHeight, true)
                if (scaled !== bmp) {
                    bmp.recycle()
                    bmp = scaled
                }
            } else if (maxWidth != null && maxWidth > 0 && max(bmp.width, bmp.height) > maxWidth) {
                val ratio = maxWidth.toDouble() / max(bmp.width, bmp.height).toDouble()
                val nw = max(2, ((bmp.width * ratio).roundToInt() / 2) * 2)
                val nh = max(2, ((bmp.height * ratio).roundToInt() / 2) * 2)
                val scaled = Bitmap.createScaledBitmap(bmp, nw, nh, true)
                if (scaled !== bmp) {
                    bmp.recycle()
                    bmp = scaled
                }
            }
            val outFile = File(outPath)
            outFile.parentFile?.mkdirs()
            val fmt = if (outPath.endsWith(".png", ignoreCase = true)) {
                Bitmap.CompressFormat.PNG
            } else {
                Bitmap.CompressFormat.JPEG
            }
            FileOutputStream(outFile).use { fos ->
                if (!bmp.compress(fmt, 92, fos)) return false
            }
            return outFile.exists() && outFile.length() > 0L
        } finally {
            bmp.recycle()
        }
    }

    fun decodeToRgbaFile(
        srcPath: String,
        rawOutPath: String,
        width: Int,
        height: Int,
        isVideoFrame: Boolean,
        positionSecs: Double
    ): Boolean {
        if (width <= 0 || height <= 0 || width > 16384 || height > 16384) return false
        val expectedBytes = width.toLong() * height.toLong() * 4L
        if (expectedBytes <= 0L || expectedBytes > MAX_MOBILE_RGBA_BYTES || expectedBytes > Int.MAX_VALUE) {
            return false
        }
        var bmp = if (isVideoFrame) {
            extractVideoFrameBitmap(srcPath, positionSecs)
        } else {
            decodeBitmapOriented(srcPath)
        }
        try {
            if (bmp.width != width || bmp.height != height) {
                val scaled = Bitmap.createScaledBitmap(bmp, width, height, true)
                if (scaled !== bmp) {
                    bmp.recycle()
                    bmp = scaled
                }
            }
            val buf = ByteBuffer.allocate(expectedBytes.toInt())
            bmp.copyPixelsToBuffer(buf)
            val outFile = File(rawOutPath)
            outFile.parentFile?.mkdirs()
            FileOutputStream(outFile).use { fos ->
                fos.write(buf.array())
            }
            return outFile.length() == expectedBytes
        } finally {
            bmp.recycle()
        }
    }

    fun encodeRgbaFile(
        rawInPath: String,
        outPath: String,
        width: Int,
        height: Int,
        formatExt: String,
        quality: Int
    ): Boolean {
        if (width <= 0 || height <= 0 || width > 32768 || height > 32768) return false
        val expectedBytes = width.toLong() * height.toLong() * 4L
        if (expectedBytes <= 0L || expectedBytes > MAX_MOBILE_RGBA_BYTES || expectedBytes > Int.MAX_VALUE) {
            return false
        }
        val inFile = File(rawInPath)
        if (!inFile.exists() || inFile.length() != expectedBytes) return false
        val bytes = ByteArray(expectedBytes.toInt())
        FileInputStream(inFile).use { fis ->
            var off = 0
            while (off < bytes.size) {
                val read = fis.read(bytes, off, bytes.size - off)
                if (read < 0) break
                off += read
            }
            if (off != bytes.size) return false
        }
        val bmp = Bitmap.createBitmap(width, height, Bitmap.Config.ARGB_8888)
        try {
            bmp.copyPixelsFromBuffer(ByteBuffer.wrap(bytes))
            val outFile = File(outPath)
            outFile.parentFile?.mkdirs()
            val ext = formatExt.lowercase()
            if (ext == "bmp") {
                return writeRgbaAsBmp24(bytes, width, height, outFile)
            }
            if (ext == "tif" || ext == "tiff") {
                return writeRgbaAsTiffRgb(bytes, width, height, outFile)
            }
            val fmt = when (ext) {
                "jpg", "jpeg" -> Bitmap.CompressFormat.JPEG
                "webp" -> if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                    if (quality >= 100) Bitmap.CompressFormat.WEBP_LOSSLESS
                    else Bitmap.CompressFormat.WEBP_LOSSY
                } else {
                    @Suppress("DEPRECATION")
                    Bitmap.CompressFormat.WEBP
                }
                else -> Bitmap.CompressFormat.PNG
            }
            FileOutputStream(outFile).use { fos ->
                if (!bmp.compress(fmt, quality.coerceIn(10, 100), fos)) return false
            }
            return outFile.exists() && outFile.length() > 0L
        } finally {
            bmp.recycle()
        }
    }

    /** Zero-dependency fast lossless 24-bit BGR BMP encoder directly from a ByteBuffer (zero full-frame copy). */
    private fun writeRgbaBufferAsBmp24(rgba: ByteBuffer, width: Int, height: Int, outFile: File): Boolean {
        val rowBytes = width * 3
        val pad = (4 - (rowBytes and 3)) and 3
        val stride = rowBytes + pad
        val pixelBytes = stride.toLong() * height.toLong()
        val fileSize = 54L + pixelBytes
        if (fileSize > Int.MAX_VALUE) return false
        val header = ByteBuffer.allocate(54).order(java.nio.ByteOrder.LITTLE_ENDIAN)
        header.put('B'.code.toByte()).put('M'.code.toByte())
        header.putInt(fileSize.toInt())
        header.putInt(0)
        header.putInt(54)
        header.putInt(40)
        header.putInt(width)
        header.putInt(height)
        header.putShort(1)
        header.putShort(24)
        header.putInt(0)
        header.putInt(pixelBytes.toInt())
        header.putInt(2835)
        header.putInt(2835)
        header.putInt(0)
        header.putInt(0)
        val rowSrc = ByteArray(width * 4)
        val rowBuf = ByteArray(stride)
        val dup = rgba.duplicate()
        FileOutputStream(outFile).use { fos ->
            fos.write(header.array())
            for (y in height - 1 downTo 0) {
                dup.position(y * width * 4)
                dup.get(rowSrc)
                var srcIdx = 0
                var dstIdx = 0
                for (x in 0 until width) {
                    rowBuf[dstIdx++] = rowSrc[srcIdx + 2] // B
                    rowBuf[dstIdx++] = rowSrc[srcIdx + 1] // G
                    rowBuf[dstIdx++] = rowSrc[srcIdx]     // R
                    srcIdx += 4
                }
                for (p in 0 until pad) rowBuf[dstIdx++] = 0
                fos.write(rowBuf)
            }
        }
        return outFile.exists() && outFile.length() == fileSize
    }

    /** Zero-dependency fast lossless Baseline RGB TIFF encoder directly from a ByteBuffer. */
    private fun writeRgbaBufferAsTiffRgb(rgba: ByteBuffer, width: Int, height: Int, outFile: File): Boolean {
        val pixelBytes = width.toLong() * height.toLong() * 3L
        val ifdEntries = 10
        val ifdOffset = 8
        val bpsOffset = ifdOffset + 2 + ifdEntries * 12 + 4
        val dataOffset = bpsOffset + 6
        if (dataOffset.toLong() + pixelBytes > Int.MAX_VALUE) return false

        val hdr = ByteBuffer.allocate(dataOffset).order(java.nio.ByteOrder.LITTLE_ENDIAN)
        hdr.put('I'.code.toByte()).put('I'.code.toByte())
        hdr.putShort(42)
        hdr.putInt(ifdOffset)
        hdr.putShort(ifdEntries.toShort())

        fun entry(tag: Int, type: Int, count: Int, value: Int) {
            hdr.putShort(tag.toShort())
            hdr.putShort(type.toShort())
            hdr.putInt(count)
            hdr.putInt(value)
        }
        entry(256, 4, 1, width)
        entry(257, 4, 1, height)
        entry(258, 3, 3, bpsOffset)
        entry(259, 3, 1, 1)
        entry(262, 3, 1, 2)
        entry(273, 4, 1, dataOffset)
        entry(277, 3, 1, 3)
        entry(278, 4, 1, height)
        entry(279, 4, 1, pixelBytes.toInt())
        entry(284, 3, 1, 1)
        hdr.putInt(0)
        hdr.putShort(8).putShort(8).putShort(8)

        val rowSrc = ByteArray(width * 4)
        val rowRgb = ByteArray(width * 3)
        val dup = rgba.duplicate()
        FileOutputStream(outFile).use { fos ->
            fos.write(hdr.array())
            for (y in 0 until height) {
                dup.position(y * width * 4)
                dup.get(rowSrc)
                var srcIdx = 0
                var dstIdx = 0
                for (x in 0 until width) {
                    rowRgb[dstIdx++] = rowSrc[srcIdx]
                    rowRgb[dstIdx++] = rowSrc[srcIdx + 1]
                    rowRgb[dstIdx++] = rowSrc[srcIdx + 2]
                    srcIdx += 4
                }
                fos.write(rowRgb)
            }
        }
        return outFile.exists() && outFile.length() == dataOffset.toLong() + pixelBytes
    }

    data class DirectImageParams(
        val jobId: String,
        val srcPath: String,
        val outputPath: String,
        val targetScale: Int,
        val formatExt: String,
        val quality: Int,
        val upscaleParamPath: String,
        val upscaleBinPath: String,
        val upscaleNativeScale: Int,
        val demoireParamPath: String,
        val demoireBinPath: String,
        val gpuIndex: Int,
        val tileSize: Int,
        val denoiseStrength: Float,
        val sharpenStrength: Float,
        val demoireStrength: Float,
        val deblockEnabled: Boolean,
        val antiAliasEnabled: Boolean,
        val vkCacheDir: String
    )

    data class DirectImageResult(
        val outputPath: String,
        val dstWidth: Int,
        val dstHeight: Int,
        val elapsedMs: Long
    )

    private fun unpremultiplyRgbaInPlace(buf: ByteBuffer, width: Int, height: Int) {
        val rowBytes = width * 4
        val row = ByteArray(rowBytes)
        buf.rewind()
        for (y in 0 until height) {
            val pos = y * rowBytes
            buf.position(pos)
            buf.get(row)
            var changed = false
            var i = 0
            while (i < rowBytes) {
                val a = row[i + 3].toInt() and 0xFF
                if (a in 1..254) {
                    val r = row[i].toInt() and 0xFF
                    val g = row[i + 1].toInt() and 0xFF
                    val b = row[i + 2].toInt() and 0xFF
                    row[i] = min(255, (r * 255 + (a ushr 1)) / a).toByte()
                    row[i + 1] = min(255, (g * 255 + (a ushr 1)) / a).toByte()
                    row[i + 2] = min(255, (b * 255 + (a ushr 1)) / a).toByte()
                    changed = true
                }
                i += 4
            }
            if (changed) {
                buf.position(pos)
                buf.put(row)
            }
        }
        buf.rewind()
    }

    private fun premultiplyRgbaInPlace(buf: ByteBuffer, width: Int, height: Int) {
        val rowBytes = width * 4
        val row = ByteArray(rowBytes)
        buf.rewind()
        for (y in 0 until height) {
            val pos = y * rowBytes
            buf.position(pos)
            buf.get(row)
            var changed = false
            var i = 0
            while (i < rowBytes) {
                val a = row[i + 3].toInt() and 0xFF
                if (a < 255) {
                    val r = row[i].toInt() and 0xFF
                    val g = row[i + 1].toInt() and 0xFF
                    val b = row[i + 2].toInt() and 0xFF
                    row[i] = ((r * a + 127) / 255).toByte()
                    row[i + 1] = ((g * a + 127) / 255).toByte()
                    row[i + 2] = ((b * a + 127) / 255).toByte()
                    changed = true
                }
                i += 4
            }
            if (changed) {
                buf.position(pos)
                buf.put(row)
            }
        }
        buf.rewind()
    }

    private fun flattenStraightRgbaOverWhiteInPlace(buf: ByteBuffer, width: Int, height: Int) {
        val rowBytes = width * 4
        val row = ByteArray(rowBytes)
        buf.rewind()
        for (y in 0 until height) {
            val pos = y * rowBytes
            buf.position(pos)
            buf.get(row)
            var changed = false
            var i = 0
            while (i < rowBytes) {
                val a = row[i + 3].toInt() and 0xFF
                if (a < 255) {
                    val invA = 255 - a
                    val r = row[i].toInt() and 0xFF
                    val g = row[i + 1].toInt() and 0xFF
                    val b = row[i + 2].toInt() and 0xFF
                    row[i] = ((r * a + 255 * invA + 127) / 255).toByte()
                    row[i + 1] = ((g * a + 255 * invA + 127) / 255).toByte()
                    row[i + 2] = ((b * a + 255 * invA + 127) / 255).toByte()
                    row[i + 3] = 0xFF.toByte()
                    changed = true
                }
                i += 4
            }
            if (changed) {
                buf.position(pos)
                buf.put(row)
            }
        }
        buf.rewind()
    }

    /**
     * Zero-temp-file JNI direct image upscaling pipeline:
     * Bitmap -> Direct ByteBuffer (RGBA) -> Vulkan ncnn (per-tile Lanczos3 downscale)
     * -> Direct ByteBuffer -> PNG/JPG/WebP/BMP/TIFF.
     * Eliminates 2x disk RGBA temp files and Dart Uint8List full-frame copies (~2x faster, ~50% lower RAM).
     */
    fun processImageDirect(
        params: DirectImageParams,
        cancelToken: AtomicBoolean
    ): DirectImageResult {
        if (cancelToken.get()) throw InterruptedException("CANCELLED")
        if (!ensureNativeLoaded()) {
            throw IllegalStateException("无法加载原生 AI 推理引擎 liblumina_ncnn.so")
        }
        val startNs = System.nanoTime()
        val scale = params.targetScale.coerceIn(1, 4)
        val hasPost = params.denoiseStrength > 0.001f ||
            params.sharpenStrength > 0.001f ||
            params.demoireStrength > 0.001f ||
            params.deblockEnabled ||
            params.antiAliasEnabled
        val is64Bit = Process.is64Bit()
        val peakLimit = if (is64Bit) 620L * 1024L * 1024L else 240L * 1024L * 1024L

        fun validateBudget(w: Int, h: Int) {
            val dw = w.toLong() * scale.toLong()
            val dh = h.toLong() * scale.toLong()
            val sb = w.toLong() * h.toLong() * 4L
            val db = dw * dh * 4L
            if (w <= 0 || h <= 0 || dw > 32768L || dh > 32768L ||
                sb <= 0L || db <= 0L || db > MAX_MOBILE_RGBA_BYTES ||
                sb > Int.MAX_VALUE || db > Int.MAX_VALUE
            ) {
                throw IllegalArgumentException(
                    "目标输出 (${dw}x${dh}) 超过移动端 256 MiB 安全内存上限，请降低倍率"
                )
            }
            val nativeInRgb = w.toLong() * h.toLong() * 3L
            val nativeOutRgb = dw * dh * 3L
            val postStage = if (hasPost) db else 0L
            val estPeak = sb + db + nativeInRgb + nativeOutRgb + postStage
            if (estPeak > peakLimit) {
                throw IllegalArgumentException(
                    "预计峰值内存 (${estPeak / (1024 * 1024)} MB) 超出设备安全预算 (${peakLimit / (1024 * 1024)} MB)，请降低倍率"
                )
            }
        }

        // Pre-check image dimensions BEFORE decoding full Bitmap into RAM
        probeImage(params.srcPath)?.let { pre ->
            validateBudget(pre.width, pre.height)
        }

        val decodedBmp = decodeBitmapOriented(params.srcPath)
        val srcBmp = if (decodedBmp.config == Bitmap.Config.ARGB_8888 &&
            decodedBmp.rowBytes == decodedBmp.width * 4
        ) {
            decodedBmp
        } else {
            val copy = decodedBmp.copy(Bitmap.Config.ARGB_8888, false)
            decodedBmp.recycle()
            copy ?: throw IllegalStateException("无法转换图片为紧密排列 ARGB_8888 格式")
        }
        val srcW = srcBmp.width
        val srcH = srcBmp.height
        val srcHasAlpha = srcBmp.hasAlpha()
        val dstW = srcW * scale
        val dstH = srcH * scale
        val srcBytes = srcW.toLong() * srcH.toLong() * 4L
        val dstBytes = dstW.toLong() * dstH.toLong() * 4L
        try {
            validateBudget(srcW, srcH)
            if (srcBmp.rowBytes != srcW * 4) {
                throw IllegalStateException("图片行步长异常 (${srcBmp.rowBytes} != ${srcW * 4})")
            }
        } catch (t: Throwable) {
            srcBmp.recycle()
            throw t
        }

        val srcBuf = ByteBuffer.allocateDirect(srcBytes.toInt())
        try {
            srcBmp.copyPixelsToBuffer(srcBuf)
            srcBuf.rewind()
        } finally {
            srcBmp.recycle()
        }
        if (srcHasAlpha) {
            unpremultiplyRgbaInPlace(srcBuf, srcW, srcH)
        }
        if (cancelToken.get()) throw InterruptedException("CANCELLED")

        val dstBuf = ByteBuffer.allocateDirect(dstBytes.toInt())
        var enginePtr = 0L
        try {
            if (params.vkCacheDir.isNotEmpty()) {
                runCatching {
                    File(params.vkCacheDir).mkdirs()
                    nativeSetVkCacheDir(params.vkCacheDir)
                }
            }
            val tile = params.tileSize.coerceIn(64, 256)
            val useFp16 = if (params.gpuIndex < 0) 0 else 1
            enginePtr = nativeCreateEngine(params.gpuIndex, tile, useFp16)
            if (enginePtr == 0L) throw IllegalStateException("初始化 AI 推理引擎失败")

            if (scale > 1 && params.upscaleParamPath.isNotEmpty() && params.upscaleBinPath.isNotEmpty()) {
                val rc = nativeLoadUpscaler(
                    enginePtr,
                    params.upscaleParamPath,
                    params.upscaleBinPath,
                    params.upscaleNativeScale
                )
                if (rc != 0) throw IllegalStateException("加载超分模型失败 ($rc)")
            }
            if (params.demoireParamPath.isNotEmpty() && params.demoireBinPath.isNotEmpty()) {
                val rc = nativeLoadDemoire(enginePtr, params.demoireParamPath, params.demoireBinPath)
                if (rc != 0) throw IllegalStateException("加载去摩尔纹模型失败 ($rc)")
            }
            if (cancelToken.get()) throw InterruptedException("CANCELLED")

            val rc = nativeUpscaleRgba(
                enginePtr,
                srcBuf,
                srcW,
                srcH,
                scale,
                dstBuf,
                dstW,
                dstH,
                params.denoiseStrength,
                params.sharpenStrength,
                params.demoireStrength,
                if (params.deblockEnabled) 1 else 0,
                if (params.antiAliasEnabled) 1 else 0
            )
            if (rc != 0) throw IllegalStateException("原生 AI 超分失败 ($rc)")
        } finally {
            if (enginePtr != 0L) nativeDestroyEngine(enginePtr)
        }
        if (cancelToken.get()) throw InterruptedException("CANCELLED")

        val requestedOut = File(params.outputPath)
        requestedOut.parentFile?.mkdirs()
        val tmpOut = File(requestedOut.parentFile, ".__tmp_${System.nanoTime()}_${requestedOut.name}")
        try {
            dstBuf.rewind()
            val ext = params.formatExt.lowercase()
            val isOpaqueFormat = ext == "jpg" || ext == "jpeg" || ext == "bmp" || ext == "tif" || ext == "tiff"
            if (srcHasAlpha) {
                if (isOpaqueFormat) {
                    flattenStraightRgbaOverWhiteInPlace(dstBuf, dstW, dstH)
                } else {
                    premultiplyRgbaInPlace(dstBuf, dstW, dstH)
                }
            }
            val encodedOk = when (ext) {
                "bmp" -> writeRgbaBufferAsBmp24(dstBuf, dstW, dstH, tmpOut)
                "tif", "tiff" -> writeRgbaBufferAsTiffRgb(dstBuf, dstW, dstH, tmpOut)
                else -> {
                    val outBmp = Bitmap.createBitmap(dstW, dstH, Bitmap.Config.ARGB_8888)
                    val compressOk = try {
                        outBmp.copyPixelsFromBuffer(dstBuf)
                        val fmt = when (ext) {
                            "jpg", "jpeg" -> Bitmap.CompressFormat.JPEG
                            "webp" -> if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                                if (params.quality >= 100) Bitmap.CompressFormat.WEBP_LOSSLESS
                                else Bitmap.CompressFormat.WEBP_LOSSY
                            } else {
                                @Suppress("DEPRECATION")
                                Bitmap.CompressFormat.WEBP
                            }
                            else -> Bitmap.CompressFormat.PNG
                        }
                        FileOutputStream(tmpOut).use { fos ->
                            outBmp.compress(fmt, params.quality.coerceIn(10, 100), fos)
                        }
                    } finally {
                        outBmp.recycle()
                    }
                    compressOk && tmpOut.exists() && tmpOut.length() > 0L
                }
            }
            if (!encodedOk) throw IllegalStateException("输出图片编码失败 ($ext)")
            if (cancelToken.get()) throw InterruptedException("CANCELLED")

            var finalOut = requestedOut
            if (finalOut.exists()) {
                val base = finalOut.nameWithoutExtension
                val extName = finalOut.extension
                var suffix = 1
                while (finalOut.exists()) {
                    finalOut = File(finalOut.parentFile, "${base}_${suffix++}.$extName")
                }
            }
            if (!tmpOut.renameTo(finalOut)) {
                tmpOut.copyTo(finalOut, overwrite = false)
                tmpOut.delete()
            }
            val elapsedMs = ((System.nanoTime() - startNs) / 1_000_000L).coerceAtLeast(1L)
            return DirectImageResult(
                outputPath = finalOut.absolutePath,
                dstWidth = dstW,
                dstHeight = dstH,
                elapsedMs = elapsedMs
            )
        } catch (t: Throwable) {
            tmpOut.delete()
            throw t
        }
    }

    /** Zero-dependency fast lossless 24-bit BGR BMP encoder for Android API 24-37. */
    private fun writeRgbaAsBmp24(rgba: ByteArray, width: Int, height: Int, outFile: File): Boolean =
        writeRgbaBufferAsBmp24(ByteBuffer.wrap(rgba), width, height, outFile)

    /** Zero-dependency fast lossless Baseline RGB TIFF encoder for Android API 24-37. */
    private fun writeRgbaAsTiffRgb(rgba: ByteArray, width: Int, height: Int, outFile: File): Boolean =
        writeRgbaBufferAsTiffRgb(ByteBuffer.wrap(rgba), width, height, outFile)

    /**
     * Generates [256x256 view, 256x256 center-crop] RGB24 patches for SmartRecommender
     * & MobileCLIP2 without FFmpeg.
     */
    fun sampleSmartPatches(
        srcPath: String,
        isVideo: Boolean,
        times: List<Double>,
        rawOutPath: String
    ): Boolean {
        if (times.isEmpty()) return false
        val outFile = File(rawOutPath)
        outFile.parentFile?.mkdirs()
        val patchBytes = ByteArray(256 * 256 * 3)
        val rgbaPixels = IntArray(256 * 256)
        val paint = Paint(Paint.FILTER_BITMAP_FLAG)

        fun writeBitmapRgb24(bmp: Bitmap, fos: FileOutputStream) {
            bmp.getPixels(rgbaPixels, 0, 256, 0, 0, 256, 256)
            var j = 0
            for (i in 0 until 256 * 256) {
                val px = rgbaPixels[i]
                patchBytes[j++] = ((px ushr 16) and 0xFF).toByte()
                patchBytes[j++] = ((px ushr 8) and 0xFF).toByte()
                patchBytes[j++] = (px and 0xFF).toByte()
            }
            fos.write(patchBytes)
        }

        var singleImage: Bitmap? = null
        val mmr = if (isVideo) MediaMetadataRetriever() else null
        try {
            if (isVideo) {
                mmr!!.setDataSource(srcPath)
            } else {
                singleImage = decodeBitmapOriented(srcPath)
            }
            FileOutputStream(outFile).use { fos ->
                for (t in times) {
                    val frame: Bitmap = if (isVideo) {
                        val us = (max(0.0, t) * 1_000_000.0).toLong()
                        val raw = mmr!!.getFrameAtTime(us, MediaMetadataRetriever.OPTION_CLOSEST_SYNC)
                            ?: mmr.getFrameAtTime(0L, MediaMetadataRetriever.OPTION_CLOSEST_SYNC)
                            ?: return false
                        if (raw.config == Bitmap.Config.ARGB_8888) raw
                        else raw.copy(Bitmap.Config.ARGB_8888, false).also { raw.recycle() }
                    } else {
                        singleImage!!
                    }
                    try {
                        val view = Bitmap.createScaledBitmap(frame, 256, 256, true)
                        try {
                            writeBitmapRgb24(view, fos)
                        } finally {
                            if (view !== frame) view.recycle()
                        }

                        val patch = Bitmap.createBitmap(256, 256, Bitmap.Config.ARGB_8888)
                        try {
                            val canvas = Canvas(patch)
                            canvas.drawColor(Color.BLACK)
                            val cw = min(frame.width, 256)
                            val ch = min(frame.height, 256)
                            val sx = (frame.width - cw) / 2
                            val sy = (frame.height - ch) / 2
                            val dx = (256 - cw) / 2
                            val dy = (256 - ch) / 2
                            canvas.drawBitmap(
                                frame,
                                Rect(sx, sy, sx + cw, sy + ch),
                                Rect(dx, dy, dx + cw, dy + ch),
                                paint
                            )
                            writeBitmapRgb24(patch, fos)
                        } finally {
                            patch.recycle()
                        }
                    } finally {
                        if (isVideo) frame.recycle()
                    }
                }
            }
            return outFile.length() == (times.size.toLong() * 2L * 256L * 256L * 3L)
        } finally {
            singleImage?.recycle()
            runCatching { mmr?.release() }
        }
    }

    /**
     * Creates a configured hardware encoder format (H.264 / HEVC / AV1 / VP9).
     * Enables high-speed operating rate + VBR to unlock offline transcode throughput.
     */
    fun createEncoderFormat(
        mime: String,
        width: Int,
        height: Int,
        fps: Int,
        bitrateBps: Int,
        enableFastOperatingRate: Boolean = true
    ): MediaFormat {
        return MediaFormat.createVideoFormat(mime, width, height).apply {
            setInteger(
                MediaFormat.KEY_COLOR_FORMAT,
                MediaCodecInfo.CodecCapabilities.COLOR_FormatYUV420Flexible
            )
            setInteger(MediaFormat.KEY_BIT_RATE, bitrateBps)
            setInteger(MediaFormat.KEY_FRAME_RATE, fps)
            setInteger(MediaFormat.KEY_I_FRAME_INTERVAL, 2)
            setInteger(MediaFormat.KEY_COLOR_STANDARD, MediaFormat.COLOR_STANDARD_BT709)
            setInteger(MediaFormat.KEY_COLOR_TRANSFER, MediaFormat.COLOR_TRANSFER_SDR_VIDEO)
            setInteger(MediaFormat.KEY_COLOR_RANGE, MediaFormat.COLOR_RANGE_LIMITED)
            if (enableFastOperatingRate) {
                setInteger(MediaFormat.KEY_PRIORITY, 0)
                setInteger(MediaFormat.KEY_OPERATING_RATE, max(120, fps * 4).coerceAtMost(480))
                setInteger(
                    MediaFormat.KEY_BITRATE_MODE,
                    MediaCodecInfo.EncoderCapabilities.BITRATE_MODE_VBR
                )
            }
        }
    }

    data class HardwareVideoParams(
        val jobId: String,
        val srcPath: String,
        val outputPath: String,
        val targetScale: Int,
        val outWidth: Int,
        val outHeight: Int,
        val srcFps: Double,
        val outFps: Double,
        val codec: String,
        val bitrateBps: Int,
        val keepAudio: Boolean,
        val upscaleParamPath: String,
        val upscaleBinPath: String,
        val upscaleNativeScale: Int,
        val rifeParamPath: String,
        val rifeBinPath: String,
        val demoireParamPath: String,
        val demoireBinPath: String,
        val tileSize: Int,
        val denoiseStrength: Float,
        val sharpenStrength: Float,
        val demoireStrength: Float,
        val deblockEnabled: Boolean,
        val antiAliasEnabled: Boolean,
        val trimStartSecs: Double?,
        val trimEndSecs: Double?,
        val gpuIndex: Int = 0,
        val performanceMode: String = "balanced",
        val rifeUhdMode: Int = -1,
        val sceneChangeThreshold: Float = 0.35f,
        val vkCacheDir: String = ""
    )

    data class HardwareVideoResult(
        val outputPath: String,
        val framesOut: Int,
        val elapsedMs: Long,
        val usedVulkanAi: Boolean,
        val encoderLabel: String
    )

    private fun allocateDirectChecked(width: Int, height: Int, limitBytes: Long): ByteBuffer {
        val bytes = width.toLong() * height.toLong() * 3L
        if (bytes <= 0L || bytes > limitBytes || bytes > Int.MAX_VALUE) {
            throw IllegalStateException("视频帧缓冲 (${bytes / (1024 * 1024)} MiB) 超过移动端安全上限")
        }
        return ByteBuffer.allocateDirect(bytes.toInt())
    }

    private fun createAndStartEncoder(
        mime: String,
        outW: Int,
        outH: Int,
        fps: Int,
        bitrate: Int
    ): MediaCodec {
        val codec = MediaCodec.createEncoderByType(mime)
        try {
            val fmt = createEncoderFormat(mime, outW, outH, fps, bitrate, enableFastOperatingRate = true)
            codec.configure(fmt, null, null, MediaCodec.CONFIGURE_FLAG_ENCODE)
            codec.start()
            return codec
        } catch (_: Throwable) {
            runCatching { codec.reset() }
            try {
                val safeFmt = createEncoderFormat(mime, outW, outH, fps, bitrate, enableFastOperatingRate = false)
                codec.configure(safeFmt, null, null, MediaCodec.CONFIGURE_FLAG_ENCODE)
                codec.start()
                return codec
            } catch (t2: Throwable) {
                runCatching { codec.release() }
                throw t2
            }
        }
    }

    /**
     * Full zero-FFmpeg Android hardware video pipeline:
     * MediaExtractor -> MediaCodec HW Decoder -> JNI YUV420->RGB24 (color/rotation-aware)
     * -> liblumina_ncnn.so Vulkan SR + Demoire + PTS-scheduled RIFE Optical Flow + Postprocess
     * -> JNI RGB24->YUV420 -> MediaCodec HW Encoder -> MediaMuxer (optional lossless audio copy).
     */
    fun processVideoHardware(
        params: HardwareVideoParams,
        cancelToken: AtomicBoolean,
        onProgress: (progress: Double, fps: Double, frameIndex: Int, totalFrames: Int, stage: String) -> Unit
    ): HardwareVideoResult {
        if (cancelToken.get()) throw InterruptedException("CANCELLED")
        if (!ensureNativeLoaded()) {
            throw IllegalStateException("无法加载原生 AI 推理引擎 liblumina_ncnn.so")
        }
        val startNs = System.nanoTime()

        val probe = probeVideo(params.srcPath)
        if (probe.width <= 0 || probe.height <= 0) {
            throw IllegalStateException("无法解析源视频分辨率: ${params.srcPath}")
        }
        if (cancelToken.get()) throw InterruptedException("CANCELLED")

        val trimStartUs = ((params.trimStartSecs ?: 0.0).coerceAtLeast(0.0) * 1_000_000.0).toLong()
        val trimEndUs = if (params.trimEndSecs != null && params.trimEndSecs > 0.0) {
            (params.trimEndSecs * 1_000_000.0).toLong()
        } else {
            Long.MAX_VALUE
        }
        val effDurSecs = run {
            val endS = if (trimEndUs < Long.MAX_VALUE) trimEndUs / 1_000_000.0 else probe.durationSecs
            (endS - trimStartUs / 1_000_000.0).coerceAtLeast(0.1)
        }
        val srcFps = if (params.srcFps > 0.5) params.srcFps else probe.fps
        val outFps = if (params.outFps > 0.5) params.outFps else srcFps
        val estSrcFrames = max(1, (effDurSecs * srcFps).roundToInt())
        val estOutFrames = max(1, (effDurSecs * outFps).roundToInt())

        val outW = (params.outWidth / 2) * 2
        val outH = (params.outHeight / 2) * 2
        if (outW <= 0 || outH <= 0) {
            throw IllegalStateException("无效的输出视频尺寸: ${params.outWidth}x${params.outHeight}")
        }

        val rawRequestedOut = File(params.outputPath)
        val requestedOut = if (rawRequestedOut.extension.equals("3gp", ignoreCase = true) &&
            Build.VERSION.SDK_INT < Build.VERSION_CODES.O
        ) {
            File(rawRequestedOut.parentFile, "${rawRequestedOut.nameWithoutExtension}.mp4")
        } else {
            rawRequestedOut
        }
        requestedOut.parentFile?.mkdirs()
        val tmpOut = File(requestedOut.parentFile, ".__tmp_${System.nanoTime()}_${requestedOut.name}")

        var enginePtr = 0L
        var extractor: MediaExtractor? = null
        var decoder: MediaCodec? = null
        var encoder: MediaCodec? = null
        var muxer: MediaMuxer? = null
        var muxerStarted = false
        var audioTrackOut = -1
        var videoTrackOut = -1
        var audioTrackIn = -1
        var encoderLabel = "Android MediaCodec"

        try {
            if (params.vkCacheDir.isNotEmpty()) {
                runCatching {
                    File(params.vkCacheDir).mkdirs()
                    nativeSetVkCacheDir(params.vkCacheDir)
                }
            }
            val tile = when (params.performanceMode) {
                "conservative" -> params.tileSize.coerceIn(64, 128)
                "full" -> params.tileSize.coerceIn(128, 256)
                else -> params.tileSize.coerceIn(64, 256)
            }
            val useFp16 = if (params.gpuIndex < 0) 0 else 1
            enginePtr = nativeCreateEngine(params.gpuIndex, tile, useFp16)
            if (enginePtr == 0L) {
                throw IllegalStateException("初始化 AI 推理引擎失败")
            }

            var hasUpscaler = false
            if (params.targetScale > 1 &&
                params.upscaleParamPath.isNotEmpty() &&
                params.upscaleBinPath.isNotEmpty()
            ) {
                val rc = nativeLoadUpscaler(
                    enginePtr,
                    params.upscaleParamPath,
                    params.upscaleBinPath,
                    params.upscaleNativeScale
                )
                if (rc != 0) throw IllegalStateException("加载超分模型失败 ($rc)")
                hasUpscaler = true
            }
            if (params.demoireParamPath.isNotEmpty() && params.demoireBinPath.isNotEmpty()) {
                val rc = nativeLoadDemoire(enginePtr, params.demoireParamPath, params.demoireBinPath)
                if (rc != 0) throw IllegalStateException("加载去摩尔纹模型失败 ($rc)")
            }
            var hasRife = false
            val wantRife = outFps > srcFps * 1.005 &&
                params.rifeParamPath.isNotEmpty() &&
                params.rifeBinPath.isNotEmpty()
            if (wantRife) {
                val uhd = when {
                    params.rifeUhdMode == 0 -> 0
                    params.rifeUhdMode == 1 -> 1
                    else -> if (max(outW, outH) >= 1280) 1 else 0
                }
                val rc = nativeLoadRife(enginePtr, params.rifeParamPath, params.rifeBinPath, uhd)
                if (rc != 0) throw IllegalStateException("加载 RIFE 插帧模型失败 ($rc)")
                hasRife = true
            }

            val ext = MediaExtractor()
            extractor = ext
            ext.setDataSource(params.srcPath)
            var videoTrackIn = -1
            var inVideoFmt: MediaFormat? = null
            var inAudioFmt: MediaFormat? = null
            for (i in 0 until ext.trackCount) {
                val fmt = ext.getTrackFormat(i)
                val mime = fmt.getString(MediaFormat.KEY_MIME) ?: continue
                if (mime.startsWith("video/") && videoTrackIn == -1) {
                    videoTrackIn = i
                    inVideoFmt = fmt
                } else if (mime.startsWith("audio/") && audioTrackIn == -1 && params.keepAudio) {
                    audioTrackIn = i
                    inAudioFmt = fmt
                }
            }
            if (videoTrackIn == -1 || inVideoFmt == null) {
                throw IllegalStateException("源文件中未找到视频轨")
            }

            ext.selectTrack(videoTrackIn)
            if (trimStartUs > 0L) {
                ext.seekTo(trimStartUs, MediaExtractor.SEEK_TO_PREVIOUS_SYNC)
            }

            val inMime = inVideoFmt.getString(MediaFormat.KEY_MIME)!!
            inVideoFmt.setInteger(
                MediaFormat.KEY_COLOR_FORMAT,
                MediaCodecInfo.CodecCapabilities.COLOR_FormatYUV420Flexible
            )
            var isBt601 = if (inVideoFmt.containsKey(MediaFormat.KEY_COLOR_STANDARD)) {
                val cs = inVideoFmt.getInteger(MediaFormat.KEY_COLOR_STANDARD)
                cs == MediaFormat.COLOR_STANDARD_BT601_PAL || cs == MediaFormat.COLOR_STANDARD_BT601_NTSC
            } else {
                max(probe.width, probe.height) < 1280
            }
            var isFullRange = if (inVideoFmt.containsKey(MediaFormat.KEY_COLOR_RANGE)) {
                inVideoFmt.getInteger(MediaFormat.KEY_COLOR_RANGE) == MediaFormat.COLOR_RANGE_FULL
            } else false

            val dec = MediaCodec.createDecoderByType(inMime)
            decoder = dec
            try {
                inVideoFmt.setInteger(MediaFormat.KEY_PRIORITY, 0)
                inVideoFmt.setInteger(MediaFormat.KEY_OPERATING_RATE, Short.MAX_VALUE.toInt())
                dec.configure(inVideoFmt, null, null, 0)
            } catch (_: Throwable) {
                runCatching { dec.reset() }
                inVideoFmt.setInteger(MediaFormat.KEY_OPERATING_RATE, 60)
                dec.configure(inVideoFmt, null, null, 0)
            }
            dec.start()

            val outExtLower = requestedOut.extension.lowercase()
            val isWebm = outExtLower == "webm"
            val is3gp = outExtLower == "3gp" && Build.VERSION.SDK_INT >= Build.VERSION_CODES.O
            if (isWebm && params.keepAudio && inAudioFmt != null) {
                val audioMime = inAudioFmt.getString(MediaFormat.KEY_MIME) ?: "unknown"
                if (audioMime != "audio/vorbis" && audioMime != "audio/opus") {
                    throw IllegalArgumentException(
                        "WebM 封装仅支持 Opus/Vorbis 音轨（源视频音轨为 $audioMime），请改选 MP4 封装或关闭「保留原音频」"
                    )
                }
            }
            val preferredMime = when {
                isWebm -> "video/x-vnd.on2.vp9"
                params.codec.equals("av1", ignoreCase = true) ->
                    if (Build.VERSION.SDK_INT >= 34) "video/av01" else "video/hevc"
                params.codec.equals("h265", ignoreCase = true) ||
                    params.codec.equals("hevc", ignoreCase = true) -> "video/hevc"
                else -> "video/avc"
            }
            val bitrate = if (params.bitrateBps > 100_000) params.bitrateBps
            else max(4_000_000, ((outW.toLong() * outH.toLong() * outFps * 0.14).toLong()).coerceAtMost(80_000_000L).toInt())
            val encFps = outFps.roundToInt().coerceIn(1, 240)

            val candidateMimes = when {
                isWebm -> listOf("video/x-vnd.on2.vp9", "video/x-vnd.on2.vp8")
                preferredMime == "video/av01" -> listOf("video/av01", "video/hevc", "video/avc")
                preferredMime == "video/hevc" -> listOf("video/hevc", "video/avc")
                else -> listOf("video/avc")
            }
            var encInstance: MediaCodec? = null
            var chosenMime = candidateMimes.last()
            var lastEncErr: Throwable? = null
            for (cand in candidateMimes) {
                try {
                    encInstance = createAndStartEncoder(cand, outW, outH, encFps, bitrate)
                    chosenMime = cand
                    break
                } catch (t: Throwable) {
                    lastEncErr = t
                }
            }
            val enc = encInstance ?: throw (lastEncErr ?: IllegalStateException("无可用视频编码器"))
            encoder = enc
            encoderLabel = when (chosenMime) {
                "video/av01" -> "MediaCodec AV1"
                "video/hevc" -> "MediaCodec HEVC"
                "video/x-vnd.on2.vp9" -> "MediaCodec VP9"
                "video/x-vnd.on2.vp8" -> "MediaCodec VP8"
                else -> "MediaCodec H.264"
            }

            val muxFormat = when {
                isWebm -> MediaMuxer.OutputFormat.MUXER_OUTPUT_WEBM
                is3gp && Build.VERSION.SDK_INT >= Build.VERSION_CODES.O ->
                    MediaMuxer.OutputFormat.MUXER_OUTPUT_3GPP
                else -> MediaMuxer.OutputFormat.MUXER_OUTPUT_MPEG_4
            }
            val activeMuxer = MediaMuxer(tmpOut.absolutePath, muxFormat)
            muxer = activeMuxer

            class DecodedSlot(
                var buf: ByteBuffer,
                var width: Int,
                var height: Int,
                var relPtsUs: Long = 0L,
                val isEos: Boolean = false
            )
            class EncodeSlot(
                val buf: ByteBuffer,
                var ptsUs: Long = 0L,
                val isEos: Boolean = false
            )

            val srcRgbBytes = probe.width.toLong() * probe.height.toLong() * 3L
            val outRgbBytes = outW.toLong() * outH.toLong() * 3L
            val gpuSlotCount = if (hasRife) 3L else 2L
            val videoDirectLimit = if (Process.is64Bit()) 320L * 1024L * 1024L else 140L * 1024L * 1024L
            val poolSlots = if (2L * srcRgbBytes + (2L + gpuSlotCount) * outRgbBytes <= videoDirectLimit) {
                2
            } else if (1L * srcRgbBytes + (1L + gpuSlotCount) * outRgbBytes <= videoDirectLimit) {
                1
            } else {
                val needMb = (srcRgbBytes + (1L + gpuSlotCount) * outRgbBytes) / (1024L * 1024L)
                throw IllegalArgumentException(
                    "视频流水线帧缓冲需求 (${needMb} MB) 超出设备安全预算 (${videoDirectLimit / (1024L * 1024L)} MB)，请降低输出分辨率或关闭联动补帧"
                )
            }

            val emptySentinelBuf = ByteBuffer.allocateDirect(0)
            val decodeFreePool = ArrayBlockingQueue<DecodedSlot>(poolSlots)
            val decodeReadyQueue = ArrayBlockingQueue<DecodedSlot>(poolSlots + 1)
            val encodeFreePool = ArrayBlockingQueue<EncodeSlot>(poolSlots)
            val encodeReadyQueue = ArrayBlockingQueue<EncodeSlot>(poolSlots + 1)

            repeat(poolSlots) {
                decodeFreePool.put(
                    DecodedSlot(
                        allocateDirectChecked(probe.width, probe.height, MAX_MOBILE_VIDEO_RGB_BYTES),
                        probe.width,
                        probe.height
                    )
                )
                encodeFreePool.put(
                    EncodeSlot(allocateDirectChecked(outW, outH, MAX_MOBILE_VIDEO_RGB_BYTES))
                )
            }

            var prevHrBuf = allocateDirectChecked(outW, outH, MAX_MOBILE_VIDEO_RGB_BYTES)
            var currHrBuf = allocateDirectChecked(outW, outH, MAX_MOBILE_VIDEO_RGB_BYTES)
            val interpBuf = if (hasRife) allocateDirectChecked(outW, outH, MAX_MOBILE_VIDEO_RGB_BYTES) else null

            val pipelineError = AtomicReference<Throwable?>(null)
            val stopSignal = AtomicBoolean(false)
            val basePtsUsAtom = AtomicLong(-1L)
            val framesEncodedAtom = AtomicInteger(0)
            val encodeEosCompleted = AtomicBoolean(false)

            fun shouldAbort(): Boolean =
                cancelToken.get() || stopSignal.get() || pipelineError.get() != null

            fun <T> pollWithAbort(q: ArrayBlockingQueue<T>): T? {
                while (!shouldAbort()) {
                    val v = q.poll(20, TimeUnit.MILLISECONDS)
                    if (v != null) return v
                }
                return null
            }

            fun <T> offerWithAbort(q: ArrayBlockingQueue<T>, item: T): Boolean {
                while (!shouldAbort()) {
                    if (q.offer(item, 20, TimeUnit.MILLISECONDS)) return true
                }
                return false
            }

            val downsamplingFps = !hasRife && outFps < srcFps * 0.995
            val frameStepUs = 1_000_000.0 / outFps
            val halfStepUs = (frameStepUs * 0.5).roundToLong()

            val backendPrefix = if (params.gpuIndex < 0) "CPU" else "Vulkan"
            val stageLabel = when {
                hasUpscaler && hasRife -> "$backendPrefix 超分 + RIFE 并行管线 ($encoderLabel)"
                hasUpscaler -> "$backendPrefix 视频超分并行管线 ($encoderLabel)"
                hasRife -> "$backendPrefix RIFE 光流并行管线 ($encoderLabel)"
                else -> "硬件视频并行增强 ($encoderLabel)"
            }
            onProgress(0.02, 0.0, 0, estOutFrames, stageLabel)

            // Allow +2s compressed packet overshoot past trimEndUs for B-frame reordering;
            // decoded frames are trimmed accurately by presentationTimeUs.
            val compressedStopUs = if (trimEndUs < Long.MAX_VALUE - 2_000_000L) {
                trimEndUs + 2_000_000L
            } else Long.MAX_VALUE

            // Stage A Thread: Hardware MediaCodec Decode + OpenMP YUV420 -> RGB24
            val decodeThread = Thread({
                try {
                    val decInfo = MediaCodec.BufferInfo()
                    var inputEos = false
                    var decodeDone = false
                    var lastDecodeProgressNs = System.nanoTime()
                    while (!decodeDone && !shouldAbort()) {
                        if (!inputEos) {
                            val inIdx = dec.dequeueInputBuffer(2_000)
                            if (inIdx >= 0) {
                                lastDecodeProgressNs = System.nanoTime()
                                val inBuf = dec.getInputBuffer(inIdx)!!
                                val sampleSize = ext.readSampleData(inBuf, 0)
                                val sampleTime = ext.sampleTime
                                if (sampleSize < 0 || sampleTime > compressedStopUs) {
                                    dec.queueInputBuffer(inIdx, 0, 0, 0, MediaCodec.BUFFER_FLAG_END_OF_STREAM)
                                    inputEos = true
                                } else {
                                    val rawFlags = ext.sampleFlags
                                    if ((rawFlags and MediaExtractor.SAMPLE_FLAG_ENCRYPTED) != 0) {
                                        throw IllegalStateException("不支持受 DRM 加密保护的视频文件")
                                    }
                                    var codecFlags = 0
                                    if ((rawFlags and MediaExtractor.SAMPLE_FLAG_SYNC) != 0) {
                                        codecFlags = codecFlags or MediaCodec.BUFFER_FLAG_KEY_FRAME
                                    }
                                    dec.queueInputBuffer(inIdx, 0, sampleSize, sampleTime, codecFlags)
                                    ext.advance()
                                }
                            }
                        }

                        val outIdx = dec.dequeueOutputBuffer(decInfo, 4_000)
                        if (outIdx == MediaCodec.INFO_OUTPUT_FORMAT_CHANGED) {
                            lastDecodeProgressNs = System.nanoTime()
                            val fmt = dec.outputFormat
                            if (fmt.containsKey(MediaFormat.KEY_COLOR_STANDARD)) {
                                val cs = fmt.getInteger(MediaFormat.KEY_COLOR_STANDARD)
                                isBt601 = (cs == MediaFormat.COLOR_STANDARD_BT601_PAL ||
                                    cs == MediaFormat.COLOR_STANDARD_BT601_NTSC)
                            }
                            if (fmt.containsKey(MediaFormat.KEY_COLOR_RANGE)) {
                                isFullRange = fmt.getInteger(MediaFormat.KEY_COLOR_RANGE) == MediaFormat.COLOR_RANGE_FULL
                            }
                        } else if (outIdx == MediaCodec.INFO_TRY_AGAIN_LATER) {
                            if (System.nanoTime() - lastDecodeProgressNs > 15_000_000_000L) {
                                throw IllegalStateException("硬件解码器响应超时（15 秒无新帧输出）")
                            }
                        } else if (outIdx >= 0) {
                            lastDecodeProgressNs = System.nanoTime()
                            val isEos = (decInfo.flags and MediaCodec.BUFFER_FLAG_END_OF_STREAM) != 0
                            val ptsUs = decInfo.presentationTimeUs
                            val inTrimRange = ptsUs >= trimStartUs && ptsUs < trimEndUs
                            var readySlot: DecodedSlot? = null
                            try {
                                if (decInfo.size > 0 && inTrimRange && !shouldAbort()) {
                                    basePtsUsAtom.compareAndSet(-1L, ptsUs)
                                    val relPtsUs = (ptsUs - basePtsUsAtom.get()).coerceAtLeast(0L)
                                    val slot = pollWithAbort(decodeFreePool)
                                    lastDecodeProgressNs = System.nanoTime()
                                    if (slot != null) {
                                        var pushed = false
                                        try {
                                            val img = dec.getOutputImage(outIdx)
                                                ?: throw IllegalStateException("硬件解码器未返回有效 YUV 图像帧")
                                            try {
                                                if (img.format != ImageFormat.YUV_420_888) {
                                                    throw IllegalStateException("不支持的解码器像素格式: ${img.format}")
                                                }
                                                val crop = img.cropRect
                                                val rotW = if (probe.rotation == 90 || probe.rotation == 270) crop.height() else crop.width()
                                                val rotH = if (probe.rotation == 90 || probe.rotation == 270) crop.width() else crop.height()
                                                if (rotW <= 0 || rotH <= 0) {
                                                    throw IllegalStateException("无效的解码裁剪尺寸: ${crop.width()}x${crop.height()}")
                                                }
                                                if (rotW != slot.width || rotH != slot.height) {
                                                    slot.buf = allocateDirectChecked(rotW, rotH, MAX_MOBILE_VIDEO_RGB_BYTES)
                                                    slot.width = rotW
                                                    slot.height = rotH
                                                }
                                                val planes = img.planes
                                                val yuvRc = nativeYuv420ToRgb(
                                                    planes[0].buffer.slice(),
                                                    planes[1].buffer.slice(),
                                                    planes[2].buffer.slice(),
                                                    planes[0].rowStride,
                                                    planes[0].pixelStride,
                                                    planes[1].rowStride,
                                                    planes[1].pixelStride,
                                                    planes[2].rowStride,
                                                    planes[2].pixelStride,
                                                    crop.left,
                                                    crop.top,
                                                    crop.width(),
                                                    crop.height(),
                                                    probe.rotation,
                                                    if (isBt601) 1 else 0,
                                                    if (isFullRange) 1 else 0,
                                                    slot.buf
                                                )
                                                if (yuvRc != 0) throw IllegalStateException("YUV420->RGB 解码失败 ($yuvRc)")
                                                slot.relPtsUs = relPtsUs
                                                readySlot = slot
                                                pushed = true
                                            } finally {
                                                img.close()
                                            }
                                        } finally {
                                            if (!pushed) decodeFreePool.offer(slot)
                                        }
                                    }
                                }
                            } finally {
                                dec.releaseOutputBuffer(outIdx, false)
                            }
                            if (readySlot != null) {
                                if (!offerWithAbort(decodeReadyQueue, readySlot)) {
                                    decodeFreePool.offer(readySlot)
                                }
                                lastDecodeProgressNs = System.nanoTime()
                            }
                            if (isEos || ptsUs >= trimEndUs) decodeDone = true
                        }
                    }
                } catch (t: Throwable) {
                    pipelineError.compareAndSet(null, t)
                    stopSignal.set(true)
                } finally {
                    offerWithAbort(decodeReadyQueue, DecodedSlot(emptySentinelBuf, 0, 0, 0L, isEos = true))
                }
            }, "Lumina-Decode")

            // Stage C Thread: OpenMP RGB24 -> YUV420 + Hardware MediaCodec Encode + MediaMuxer
            val encodeThread = Thread({
                val encInfo = MediaCodec.BufferInfo()
                var lastEmittedPtsUs = -1L

                fun drainEncoder(endOfStream: Boolean) {
                    var eosQueued = !endOfStream
                    var eosReceived = false
                    var noProgressSinceNs = System.nanoTime()

                    while (true) {
                        if (shouldAbort()) throw InterruptedException("CANCELLED")
                        if (!eosQueued) {
                            val inIdx = enc.dequeueInputBuffer(2_000)
                            if (inIdx >= 0) {
                                enc.queueInputBuffer(inIdx, 0, 0, 0, MediaCodec.BUFFER_FLAG_END_OF_STREAM)
                                eosQueued = true
                                noProgressSinceNs = System.nanoTime()
                            }
                        }
                        val outIdx = enc.dequeueOutputBuffer(encInfo, if (endOfStream) 2_000 else 0)
                        when {
                            outIdx == MediaCodec.INFO_TRY_AGAIN_LATER -> {
                                if (!endOfStream || eosReceived) break
                                if (System.nanoTime() - noProgressSinceNs > 15_000_000_000L) {
                                    throw IllegalStateException("硬件编码器 EOS 收尾超时")
                                }
                            }
                            outIdx == MediaCodec.INFO_OUTPUT_FORMAT_CHANGED -> {
                                noProgressSinceNs = System.nanoTime()
                                if (!muxerStarted) {
                                    videoTrackOut = activeMuxer.addTrack(enc.outputFormat)
                                    if (params.keepAudio && inAudioFmt != null) {
                                        audioTrackOut = activeMuxer.addTrack(inAudioFmt)
                                    }
                                    activeMuxer.start()
                                    muxerStarted = true
                                }
                            }
                            outIdx >= 0 -> {
                                noProgressSinceNs = System.nanoTime()
                                val outBuf = enc.getOutputBuffer(outIdx)
                                if (outBuf != null && encInfo.size > 0 &&
                                    (encInfo.flags and MediaCodec.BUFFER_FLAG_CODEC_CONFIG) == 0 &&
                                    muxerStarted
                                ) {
                                    outBuf.position(encInfo.offset)
                                    outBuf.limit(encInfo.offset + encInfo.size)
                                    activeMuxer.writeSampleData(videoTrackOut, outBuf, encInfo)
                                }
                                val eos = (encInfo.flags and MediaCodec.BUFFER_FLAG_END_OF_STREAM) != 0
                                enc.releaseOutputBuffer(outIdx, false)
                                if (eos) {
                                    eosReceived = true
                                    if (endOfStream) encodeEosCompleted.set(true)
                                    break
                                }
                            }
                        }
                    }
                }

                try {
                    while (!shouldAbort()) {
                        val slot = pollWithAbort(encodeReadyQueue) ?: break
                        if (slot.isEos) {
                            if (framesEncodedAtom.get() > 0) {
                                drainEncoder(true)
                            }
                            break
                        }
                        try {
                            val safePtsUs = if (lastEmittedPtsUs >= 0L && slot.ptsUs <= lastEmittedPtsUs) {
                                lastEmittedPtsUs + 1L
                            } else {
                                slot.ptsUs.coerceAtLeast(0L)
                            }
                            val waitStartNs = System.nanoTime()
                            while (true) {
                                if (shouldAbort()) throw InterruptedException("CANCELLED")
                                val inIdx = enc.dequeueInputBuffer(4_000)
                                if (inIdx >= 0) {
                                    val img = enc.getInputImage(inIdx)
                                        ?: throw IllegalStateException("硬件编码器不支持 YUV420Flexible InputImage")
                                    try {
                                        val planes = img.planes
                                        val rc = nativeRgbToYuv420(
                                            slot.buf,
                                            outW,
                                            outH,
                                            planes[0].buffer.slice(),
                                            planes[1].buffer.slice(),
                                            planes[2].buffer.slice(),
                                            planes[0].rowStride,
                                            planes[0].pixelStride,
                                            planes[1].rowStride,
                                            planes[1].pixelStride,
                                            planes[2].rowStride,
                                            planes[2].pixelStride
                                        )
                                        if (rc != 0) throw IllegalStateException("RGB->YUV420 转换失败 ($rc)")
                                    } finally {
                                        img.close()
                                    }
                                    val cap = enc.getInputBuffer(inIdx)?.capacity() ?: (outW * outH * 3 / 2)
                                    enc.queueInputBuffer(inIdx, 0, cap, safePtsUs, 0)
                                    lastEmittedPtsUs = safePtsUs
                                    framesEncodedAtom.incrementAndGet()
                                    drainEncoder(false)
                                    break
                                }
                                drainEncoder(false)
                                if (System.nanoTime() - waitStartNs > 15_000_000_000L) {
                                    throw IllegalStateException("硬件编码器输入队列超时")
                                }
                            }
                        } finally {
                            encodeFreePool.offer(slot)
                        }
                    }
                } catch (t: Throwable) {
                    pipelineError.compareAndSet(null, t)
                    stopSignal.set(true)
                }
            }, "Lumina-Encode")

            var framesScheduled = 0
            var srcFramesSeen = 0
            var hasPrevHr = false
            var prevRelPtsUs = -1L
            var lastProgressMs = 0L

            fun enqueueEncodeFrame(srcRgb: ByteBuffer, ptsUs: Long) {
                val slot = pollWithAbort(encodeFreePool)
                    ?: throw (pipelineError.get() ?: InterruptedException("CANCELLED"))
                srcRgb.rewind()
                slot.buf.clear()
                slot.buf.put(srcRgb)
                srcRgb.rewind()
                slot.buf.rewind()
                slot.ptsUs = ptsUs
                if (!offerWithAbort(encodeReadyQueue, slot)) {
                    encodeFreePool.offer(slot)
                    throw (pipelineError.get() ?: InterruptedException("CANCELLED"))
                }
                framesScheduled++
            }

            var decodeStarted = false
            var encodeStarted = false
            var threadsCleanlyStopped = true

            // Stage B (Current Worker Thread): Vulkan GPU AI Super-Resolution + RIFE Optical Flow
            try {
                decodeThread.start()
                decodeStarted = true
                encodeThread.start()
                encodeStarted = true

                val hasPost = params.denoiseStrength > 0.001f ||
                    params.sharpenStrength > 0.001f ||
                    params.demoireStrength > 0.001f ||
                    params.deblockEnabled ||
                    params.antiAliasEnabled

                while (!shouldAbort()) {
                    val decSlot = pollWithAbort(decodeReadyQueue) ?: break
                    if (decSlot.isEos) break
                    val frameRelPtsUs = decSlot.relPtsUs
                    val curSrcW = decSlot.width
                    val curSrcH = decSlot.height

                    val nextGridPtsUs = (framesScheduled.toDouble() * frameStepUs).roundToLong()
                    val skipForDownsample = downsamplingFps &&
                        framesScheduled > 0 &&
                        frameRelPtsUs < (nextGridPtsUs - halfStepUs)

                    if (skipForDownsample) {
                        decodeFreePool.offer(decSlot)
                        continue
                    }

                    try {
                        if (!hasUpscaler && !hasPost && curSrcW == outW && curSrcH == outH) {
                            decSlot.buf.rewind()
                            currHrBuf.clear()
                            currHrBuf.put(decSlot.buf)
                            decSlot.buf.rewind()
                            currHrBuf.rewind()
                        } else {
                            val upRc = nativeUpscaleRgb(
                                enginePtr,
                                decSlot.buf,
                                curSrcW,
                                curSrcH,
                                params.targetScale,
                                currHrBuf,
                                outW,
                                outH,
                                params.denoiseStrength,
                                params.sharpenStrength,
                                params.demoireStrength,
                                if (params.deblockEnabled) 1 else 0,
                                if (params.antiAliasEnabled) 1 else 0
                            )
                            if (upRc != 0) throw IllegalStateException("AI 超分推理失败 ($upRc)")
                        }
                    } finally {
                        // Return decode buffer immediately so Stage A overlaps next-frame decode with RIFE!
                        decodeFreePool.offer(decSlot)
                    }

                    srcFramesSeen++
                    val curBaseUs = basePtsUsAtom.get()
                    val trimSpanUs = if (trimEndUs < Long.MAX_VALUE && curBaseUs >= 0L) {
                        (trimEndUs - curBaseUs).coerceAtLeast(0L)
                    } else Long.MAX_VALUE

                    if (hasRife && interpBuf != null) {
                        if (!hasPrevHr) {
                            if (trimSpanUs == Long.MAX_VALUE || 0L < trimSpanUs) {
                                enqueueEncodeFrame(currHrBuf, 0L)
                            }
                        } else {
                            val spanUs = (frameRelPtsUs - prevRelPtsUs).coerceAtLeast(1L)
                            val isSceneCut = params.sceneChangeThreshold > 0.01f &&
                                estimateFrameDiffRatio(prevHrBuf, currHrBuf, outW, outH) > params.sceneChangeThreshold
                            while (true) {
                                val targetPtsUs = (framesScheduled.toDouble() * frameStepUs).roundToLong()
                                if (targetPtsUs >= frameRelPtsUs - 500L) break
                                if (trimSpanUs < Long.MAX_VALUE && targetPtsUs >= trimSpanUs) break
                                val t = ((targetPtsUs - prevRelPtsUs).toDouble() / spanUs.toDouble())
                                    .toFloat()
                                    .coerceIn(0.01f, 0.99f)
                                if (isSceneCut) {
                                    enqueueEncodeFrame(if (t < 0.5f) prevHrBuf else currHrBuf, targetPtsUs)
                                } else {
                                    val rRc = nativeInterpolateRgb(
                                        enginePtr,
                                        prevHrBuf,
                                        currHrBuf,
                                        outW,
                                        outH,
                                        t,
                                        interpBuf
                                    )
                                    if (rRc != 0) throw IllegalStateException("RIFE 光流插帧失败 ($rRc)")
                                    enqueueEncodeFrame(interpBuf, targetPtsUs)
                                }
                            }
                            val currGridPtsUs = (framesScheduled.toDouble() * frameStepUs).roundToLong()
                            if (currGridPtsUs <= frameRelPtsUs + 500L &&
                                (trimSpanUs == Long.MAX_VALUE || currGridPtsUs < trimSpanUs)
                            ) {
                                enqueueEncodeFrame(currHrBuf, currGridPtsUs)
                            }
                        }
                    } else if (downsamplingFps) {
                        val gridPtsUs = (framesScheduled.toDouble() * frameStepUs).roundToLong()
                        if (trimSpanUs == Long.MAX_VALUE || gridPtsUs < trimSpanUs) {
                            enqueueEncodeFrame(currHrBuf, gridPtsUs)
                        }
                    } else {
                        enqueueEncodeFrame(currHrBuf, frameRelPtsUs)
                    }

                    val tmpSwap = prevHrBuf
                    prevHrBuf = currHrBuf
                    currHrBuf = tmpSwap
                    prevRelPtsUs = frameRelPtsUs
                    hasPrevHr = true

                    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q &&
                        params.performanceMode != "full"
                    ) {
                        val thermal = UpscaleForegroundService.currentThermalLevel
                        when {
                            thermal >= PowerManager.THERMAL_STATUS_SEVERE -> Thread.sleep(240)
                            params.performanceMode == "conservative" &&
                                thermal >= PowerManager.THERMAL_STATUS_LIGHT -> Thread.sleep(110)
                            thermal >= PowerManager.THERMAL_STATUS_MODERATE -> Thread.sleep(70)
                        }
                    }

                    val nowMs = System.currentTimeMillis()
                    if (nowMs - lastProgressMs >= 200L) {
                        lastProgressMs = nowMs
                        val elapsedSec = max(0.05, (System.nanoTime() - startNs) / 1e9)
                        val doneOut = max(framesEncodedAtom.get(), framesScheduled)
                        val curFps = doneOut / elapsedSec
                        val prog = (srcFramesSeen.toDouble() / estSrcFrames.toDouble()).coerceIn(0.02, 0.96)
                        onProgress(prog, curFps, doneOut, estOutFrames, stageLabel)
                    }
                }

                // Emit final tail frame strictly within half-open [0, trimSpanUs)
                if (!shouldAbort() && hasRife && hasPrevHr && prevRelPtsUs >= 0L) {
                    val srcIntervalUs = (1_000_000.0 / srcFps).roundToLong()
                    val baseUs = basePtsUsAtom.get()
                    val trimSpanUs = if (trimEndUs < Long.MAX_VALUE && baseUs >= 0L) {
                        (trimEndUs - baseUs).coerceAtLeast(0L)
                    } else Long.MAX_VALUE
                    val rawLimitUs = prevRelPtsUs + srcIntervalUs - halfStepUs
                    val endGridLimitUs = if (trimSpanUs < Long.MAX_VALUE) {
                        min(rawLimitUs, trimSpanUs - halfStepUs)
                    } else rawLimitUs
                    while (!shouldAbort()) {
                        val tailPtsUs = (framesScheduled.toDouble() * frameStepUs).roundToLong()
                        if (tailPtsUs >= endGridLimitUs) break
                        if (trimSpanUs < Long.MAX_VALUE && tailPtsUs >= trimSpanUs) break
                        enqueueEncodeFrame(prevHrBuf, tailPtsUs)
                    }
                }

                if (!shouldAbort()) {
                    offerWithAbort(encodeReadyQueue, EncodeSlot(emptySentinelBuf, 0L, isEos = true))
                }
            } catch (t: Throwable) {
                pipelineError.compareAndSet(null, t)
                stopSignal.set(true)
            } finally {
                if (cancelToken.get() || pipelineError.get() != null) {
                    stopSignal.set(true)
                }
                if (decodeStarted) {
                    runCatching { decodeThread.join(15_000) }
                    if (decodeThread.isAlive) {
                        stopSignal.set(true)
                        decodeThread.interrupt()
                        runCatching { decodeThread.join(2_000) }
                    }
                    if (decodeThread.isAlive) {
                        threadsCleanlyStopped = false
                        pipelineError.compareAndSet(null, IllegalStateException("视频解码线程退出超时"))
                        // Do not release decoder/extractor while decodeThread still touches them
                        decoder = null
                        extractor = null
                    }
                }
                if (encodeStarted) {
                    runCatching { encodeThread.join(15_000) }
                    if (encodeThread.isAlive) {
                        stopSignal.set(true)
                        encodeThread.interrupt()
                        runCatching { encodeThread.join(2_000) }
                    }
                    if (encodeThread.isAlive) {
                        threadsCleanlyStopped = false
                        pipelineError.compareAndSet(null, IllegalStateException("视频编码线程退出超时"))
                        // Do not release encoder/muxer while encodeThread still touches them
                        encoder = null
                        muxer = null
                        muxerStarted = false
                    }
                }
            }

            if (!threadsCleanlyStopped) {
                throw (pipelineError.get() ?: IllegalStateException("视频并行管线未安全退出"))
            }
            if (cancelToken.get()) throw InterruptedException("CANCELLED")
            pipelineError.get()?.let { throw it }

            val framesEncoded = framesEncodedAtom.get()
            if (framesEncoded == 0) {
                throw IllegalStateException("未解码出任何有效视频帧")
            }
            if (!encodeEosCompleted.get() || !muxerStarted) {
                throw IllegalStateException("硬件编码器未完成 EOS 输出封口")
            }

            // Lossless audio track remux sharing exact basePtsUs time origin (safe: decode/encode threads joined)
            val basePtsUs = basePtsUsAtom.get()
            if (params.keepAudio && audioTrackIn != -1 && audioTrackOut != -1 && muxerStarted) {
                ext.unselectTrack(videoTrackIn)
                ext.selectTrack(audioTrackIn)
                val audioOriginUs = if (basePtsUs >= 0L) basePtsUs else trimStartUs
                if (audioOriginUs > 0L) {
                    ext.seekTo(audioOriginUs, MediaExtractor.SEEK_TO_CLOSEST_SYNC)
                }
                val audioBuf = ByteBuffer.allocate(512 * 1024)
                val audioInfo = MediaCodec.BufferInfo()
                var lastAudioPtsUs = -1L
                while (true) {
                    if (cancelToken.get()) throw InterruptedException("CANCELLED")
                    val sz = ext.readSampleData(audioBuf, 0)
                    if (sz < 0) break
                    val samplePts = ext.sampleTime
                    if (samplePts >= trimEndUs) break
                    if (samplePts >= audioOriginUs) {
                        var relAudioPts = samplePts - audioOriginUs
                        if (lastAudioPtsUs >= 0L && relAudioPts <= lastAudioPtsUs) {
                            relAudioPts = lastAudioPtsUs + 1L
                        }
                        val rawFlags = ext.sampleFlags
                        var muxFlags = 0
                        if ((rawFlags and MediaExtractor.SAMPLE_FLAG_SYNC) != 0) {
                            muxFlags = muxFlags or MediaCodec.BUFFER_FLAG_KEY_FRAME
                        }
                        audioInfo.set(0, sz, relAudioPts, muxFlags)
                        activeMuxer.writeSampleData(audioTrackOut, audioBuf, audioInfo)
                        lastAudioPtsUs = relAudioPts
                    }
                    ext.advance()
                }
            }

            try {
                if (muxerStarted) {
                    activeMuxer.stop()
                    muxerStarted = false
                }
            } finally {
                activeMuxer.release()
                muxer = null
            }

            if (cancelToken.get()) throw InterruptedException("CANCELLED")
            if (!tmpOut.exists() || tmpOut.length() == 0L) {
                throw IllegalStateException("编码产物为空")
            }
            // Non-destructive collision-safe publication (never delete unexpected existing files)
            var finalOut = requestedOut
            if (finalOut.exists()) {
                val base = finalOut.nameWithoutExtension
                val extName = finalOut.extension
                var suffix = 2
                while (finalOut.exists()) {
                    finalOut = File(finalOut.parentFile, "${base}_${suffix++}.$extName")
                }
            }
            if (!tmpOut.renameTo(finalOut)) {
                tmpOut.copyTo(finalOut, overwrite = false)
                tmpOut.delete()
            }

            val elapsedMs = ((System.nanoTime() - startNs) / 1_000_000L).coerceAtLeast(1L)
            onProgress(1.0, framesEncoded / (elapsedMs / 1000.0), framesEncoded, framesEncoded, "完成")
            return HardwareVideoResult(
                outputPath = finalOut.absolutePath,
                framesOut = framesEncoded,
                elapsedMs = elapsedMs,
                usedVulkanAi = params.gpuIndex >= 0 && (hasUpscaler || hasRife),
                encoderLabel = encoderLabel
            )
        } catch (t: Throwable) {
            tmpOut.delete()
            throw t
        } finally {
            runCatching { decoder?.stop() }
            runCatching { decoder?.release() }
            runCatching { encoder?.stop() }
            runCatching { encoder?.release() }
            runCatching { extractor?.release() }
            if (muxer != null) {
                runCatching { if (muxerStarted) muxer.stop() }
                runCatching { muxer.release() }
            }
            if (enginePtr != 0L) {
                nativeDestroyEngine(enginePtr)
            }
        }
    }

    /**
     * Lossless remux concat of 30s encoded chunks into final MP4 container without re-encoding.
     */
    fun losslessConcatMp4Chunks(chunkPaths: List<String>, outputPath: String) {
        val muxer = MediaMuxer(outputPath, MediaMuxer.OutputFormat.MUXER_OUTPUT_MPEG_4)
        var videoTrackOut = -1
        var audioTrackOut = -1
        var timeOffsetUs = 0L
        val buffer = ByteBuffer.allocate(2 * 1024 * 1024)
        val info = MediaCodec.BufferInfo()
        var muxerStarted = false

        try {
            for (chunkPath in chunkPaths) {
                val extractor = MediaExtractor()
                var videoTrackIn = -1
                var audioTrackIn = -1
                var chunkMaxPtsUs = 0L
                var prevPtsUs = -1L
                var lastDeltaUs = 33_333L

                try {
                    extractor.setDataSource(chunkPath)
                    for (i in 0 until extractor.trackCount) {
                        val fmt = extractor.getTrackFormat(i)
                        val mime = fmt.getString(MediaFormat.KEY_MIME) ?: continue
                        if (mime.startsWith("video/") && videoTrackIn == -1) {
                            videoTrackIn = i
                            if (!muxerStarted) videoTrackOut = muxer.addTrack(fmt)
                        } else if (mime.startsWith("audio/") && audioTrackIn == -1) {
                            audioTrackIn = i
                            if (!muxerStarted) audioTrackOut = muxer.addTrack(fmt)
                        }
                    }
                    if (!muxerStarted) {
                        muxer.start()
                        muxerStarted = true
                    }

                    if (videoTrackIn != -1) {
                        extractor.selectTrack(videoTrackIn)
                        while (true) {
                            val sampleSize = extractor.readSampleData(buffer, 0)
                            if (sampleSize < 0) break
                            val pts = extractor.sampleTime
                            if (prevPtsUs >= 0L && pts > prevPtsUs) {
                                lastDeltaUs = pts - prevPtsUs
                            }
                            prevPtsUs = pts
                            if (pts > chunkMaxPtsUs) chunkMaxPtsUs = pts
                            info.set(0, sampleSize, pts + timeOffsetUs, extractor.sampleFlags)
                            muxer.writeSampleData(videoTrackOut, buffer, info)
                            extractor.advance()
                        }
                        extractor.unselectTrack(videoTrackIn)
                    }

                    if (audioTrackIn != -1 && audioTrackOut != -1) {
                        extractor.selectTrack(audioTrackIn)
                        while (true) {
                            val sampleSize = extractor.readSampleData(buffer, 0)
                            if (sampleSize < 0) break
                            info.set(0, sampleSize, extractor.sampleTime + timeOffsetUs, extractor.sampleFlags)
                            muxer.writeSampleData(audioTrackOut, buffer, info)
                            extractor.advance()
                        }
                    }
                } finally {
                    extractor.release()
                }
                timeOffsetUs += chunkMaxPtsUs + lastDeltaUs.coerceIn(1_000L, 100_000L)
            }
        } finally {
            try {
                if (muxerStarted) muxer.stop()
            } finally {
                muxer.release()
            }
        }
    }

    /**
     * Ultra-fast 2D stratified 64x64 grid RGB mean absolute difference [0.0..1.0]
     * with row-staggered offsets to avoid fixed column blind spots across resolutions.
     */
    private fun estimateFrameDiffRatio(
        a: ByteBuffer,
        b: ByteBuffer,
        width: Int,
        height: Int
    ): Float {
        val totalBytes = width.toLong() * height.toLong() * 3L
        if (totalBytes <= 0L || a.capacity() < totalBytes || b.capacity() < totalBytes) return 0f
        val cols = min(64, width)
        val rows = min(64, height)
        if (cols <= 0 || rows <= 0) return 0f
        val stepX = width.toDouble() / cols.toDouble()
        val stepY = height.toDouble() / rows.toDouble()
        var sum = 0L
        var samples = 0L
        for (ry in 0 until rows) {
            val y = ((ry + 0.5) * stepY).toInt().coerceIn(0, height - 1)
            val rowOff = y * width
            val stagger = if ((ry and 1) == 1) 0.75 else 0.25
            for (rx in 0 until cols) {
                val x = ((rx + stagger) * stepX).toInt().coerceIn(0, width - 1)
                val idx = (rowOff + x) * 3
                val dr = abs((a.get(idx).toInt() and 0xFF) - (b.get(idx).toInt() and 0xFF))
                val dg = abs((a.get(idx + 1).toInt() and 0xFF) - (b.get(idx + 1).toInt() and 0xFF))
                val db = abs((a.get(idx + 2).toInt() and 0xFF) - (b.get(idx + 2).toInt() and 0xFF))
                sum += (dr + dg + db).toLong()
                samples += 3L
            }
        }
        if (samples == 0L) return 0f
        return (sum.toDouble() / (samples.toDouble() * 255.0)).toFloat()
    }
}
