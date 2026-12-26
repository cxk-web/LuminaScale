package com.luminascale.lumina_scale

import android.media.MediaCodec
import android.media.MediaCodecInfo
import android.media.MediaExtractor
import android.media.MediaFormat
import android.media.MediaMuxer
import java.io.File

/**
 * Zero-FFmpeg Android Hardware Media Pipeline Bridge.
 * Uses Android built-in MediaExtractor + MediaCodec + MediaMuxer to save 30+ MB APK size
 * and keep power/thermals low via hardware H.264/HEVC/AV1 codecs.
 */
object MediaCodecBridge {

    data class AndroidVideoProbe(
        val width: Int,
        val height: Int,
        val durationSecs: Double,
        val bitrateBps: Long,
        val fps: Double,
        val videoMime: String,
        val audioMime: String?,
        val fileSizeBytes: Long
    )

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

        try {
            extractor.setDataSource(path)
            for (i in 0 until extractor.trackCount) {
                val fmt = extractor.getTrackFormat(i)
                val mime = fmt.getString(MediaFormat.KEY_MIME) ?: continue
                if (mime.startsWith("video/")) {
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
                        fps = fmt.getInteger(MediaFormat.KEY_FRAME_RATE).toDouble()
                    }
                } else if (mime.startsWith("audio/")) {
                    audioMime = mime
                }
            }
        } finally {
            extractor.release()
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
            fps = fps,
            videoMime = videoMime,
            audioMime = audioMime,
            fileSizeBytes = file.length()
        )
    }

    /**
     * Creates a configured hardware encoder format (H.264 / HEVC / AV1).
     */
    fun createEncoderFormat(
        mime: String,
        width: Int,
        height: Int,
        fps: Int,
        bitrateBps: Int
    ): MediaFormat {
        return MediaFormat.createVideoFormat(mime, width, height).apply {
            setInteger(
                MediaFormat.KEY_COLOR_FORMAT,
                MediaCodecInfo.CodecCapabilities.COLOR_FormatYUV420Flexible
            )
            setInteger(MediaFormat.KEY_BIT_RATE, bitrateBps)
            setInteger(MediaFormat.KEY_FRAME_RATE, fps)
            setInteger(MediaFormat.KEY_I_FRAME_INTERVAL, 2)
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
        val buffer = java.nio.ByteBuffer.allocate(2 * 1024 * 1024)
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
}

