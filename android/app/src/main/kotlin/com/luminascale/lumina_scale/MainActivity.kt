package com.luminascale.lumina_scale

import android.Manifest
import android.annotation.SuppressLint
import android.app.ActivityManager
import android.content.ContentValues
import android.content.Intent
import android.content.IntentFilter
import android.content.pm.PackageManager
import android.media.MediaCodecList
import android.media.MediaScannerConnection
import android.net.Uri
import android.os.BatteryManager
import android.os.Build
import android.os.Environment
import android.os.Handler
import android.os.Looper
import android.os.PowerManager
import android.os.StatFs
import android.provider.MediaStore
import android.provider.Settings
import android.view.WindowManager
import androidx.core.app.ActivityCompat
import androidx.core.content.ContextCompat
import androidx.core.content.FileProvider
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.io.FileInputStream
import java.io.FileOutputStream
import java.util.concurrent.Executors

class MainActivity : FlutterActivity() {

    private val channelName = "com.luminascale/android_media"
    private val ioExecutor = Executors.newFixedThreadPool(2)
    private val mainHandler = Handler(Looper.getMainLooper())
    private var mediaChannel: MethodChannel? = null
    private var pendingStoragePermResult: MethodChannel.Result? = null

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        val channel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, channelName)
        mediaChannel = channel
        channel.setMethodCallHandler { call, result ->
            handleMethodCall(call, result)
        }
    }

    override fun onDestroy() {
        MediaCodecBridge.cancelAllJobs()
        mediaChannel?.setMethodCallHandler(null)
        mediaChannel = null
        ioExecutor.shutdownNow()
        super.onDestroy()
    }

    private fun handleMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "getAppPaths" -> {
                val modelsDir = File(filesDir, "models_cache").apply { mkdirs() }
                val extBase = getExternalFilesDir(Environment.DIRECTORY_MOVIES)?.parentFile ?: filesDir
                val outDir = File(extBase, "LuminaScale_Output").apply { mkdirs() }
                result.success(
                    mapOf(
                        "filesDir" to filesDir.absolutePath,
                        "cacheDir" to cacheDir.absolutePath,
                        "modelsCacheDir" to modelsDir.absolutePath,
                        "defaultOutputDir" to outDir.absolutePath
                    )
                )
            }

            "getDiskFreeBytes" -> {
                val path = call.argument<String>("path") ?: filesDir.absolutePath
                try {
                    var target = File(path)
                    while (!target.exists() && target.parentFile != null) {
                        target = target.parentFile!!
                    }
                    val stat = StatFs(if (target.exists()) target.absolutePath else filesDir.absolutePath)
                    result.success(stat.availableBytes)
                } catch (_: Throwable) {
                    result.success(null)
                }
            }

            "getTelemetry" -> {
                val pm = getSystemService(POWER_SERVICE) as? PowerManager
                val thermal = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q && pm != null) {
                    pm.currentThermalStatus
                } else 0
                val batIntent = registerReceiver(null, IntentFilter(Intent.ACTION_BATTERY_CHANGED))
                val tempTenths = batIntent?.getIntExtra(BatteryManager.EXTRA_TEMPERATURE, -1) ?: -1
                val tempC = if (tempTenths > 0) (tempTenths / 10.0).toInt() else null
                result.success(
                    mapOf(
                        "thermalStatus" to thermal,
                        "batteryTempC" to tempC
                    )
                )
            }

            "queryCodecCapabilities" -> {
                val encoders = mutableListOf<String>()
                var hasHwAvc = false
                var hasHwHevc = false
                var hasHwAv1 = false
                var hasAnyAvc = false
                var hasAnyHevc = false
                runCatching {
                    val list = MediaCodecList(MediaCodecList.REGULAR_CODECS)
                    for (info in list.codecInfos) {
                        if (!info.isEncoder) continue
                        val isHw = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                            info.isHardwareAccelerated
                        } else {
                            !info.name.startsWith("OMX.google.", ignoreCase = true) &&
                                !info.name.startsWith("c2.android.", ignoreCase = true)
                        }
                        for (type in info.supportedTypes) {
                            when {
                                type.equals("video/hevc", ignoreCase = true) -> {
                                    hasAnyHevc = true
                                    if (isHw) hasHwHevc = true
                                }
                                type.equals("video/avc", ignoreCase = true) -> {
                                    hasAnyAvc = true
                                    if (isHw) hasHwAvc = true
                                }
                                type.equals("video/av01", ignoreCase = true) -> {
                                    if (isHw) hasHwAv1 = true
                                }
                            }
                        }
                    }
                }
                if (hasHwHevc) encoders.add("MediaCodec HEVC (HW)")
                if (hasHwAvc) encoders.add("MediaCodec H.264 (HW)")
                if (hasHwAv1) encoders.add("MediaCodec AV1 (HW)")
                result.success(
                    mapOf(
                        "available" to (hasAnyAvc || hasAnyHevc),
                        "hasAvc" to hasAnyAvc,
                        "hasHevc" to hasAnyHevc,
                        "hasAv1" to hasHwAv1,
                        "hardwareEncoders" to encoders,
                        "sdkInt" to Build.VERSION.SDK_INT,
                        "socModel" to (if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) Build.SOC_MODEL else Build.HARDWARE)
                    )
                )
            }

            "probeMedia" -> {
                val path = call.argument<String>("path") ?: ""
                ioExecutor.execute {
                    try {
                        val ext = File(path).extension.lowercase()
                        val isVideo = ext in setOf(
                            "mp4", "mkv", "mov", "avi", "webm", "m4v", "ts", "m2ts",
                            "mts", "flv", "3gp", "3g2", "mpg", "mpeg", "ogv", "wmv", "asf"
                        )
                        val map: Map<String, Any?>? = if (isVideo) {
                            val p = MediaCodecBridge.probeVideo(path)
                            if (p.width > 0 && p.height > 0) {
                                mapOf(
                                    "isVideo" to true,
                                    "width" to p.width,
                                    "height" to p.height,
                                    "durationSecs" to p.durationSecs,
                                    "bitrateBps" to p.bitrateBps,
                                    "fps" to p.fps,
                                    "codec" to p.videoMime,
                                    "hasAudio" to (p.audioMime != null),
                                    "hasAlpha" to false,
                                    "fileSizeBytes" to p.fileSizeBytes,
                                    "rotation" to p.rotation
                                )
                            } else null
                        } else {
                            val p = MediaCodecBridge.probeImage(path)
                            if (p != null) {
                                mapOf(
                                    "isVideo" to false,
                                    "width" to p.width,
                                    "height" to p.height,
                                    "hasAlpha" to p.hasAlpha,
                                    "fileSizeBytes" to p.fileSizeBytes,
                                    "codec" to p.mime
                                )
                            } else null
                        }
                        mainHandler.post { result.success(map) }
                    } catch (_: Throwable) {
                        mainHandler.post { result.success(null) }
                    }
                }
            }

            "extractPreviewFrame" -> {
                val srcPath = call.argument<String>("srcPath") ?: ""
                val outPath = call.argument<String>("outPath") ?: ""
                val isVideo = call.argument<Boolean>("isVideo") ?: false
                val pos = (call.argument<Number>("positionSecs") ?: 0.5).toDouble()
                val maxW = call.argument<Number>("maxWidth")?.toInt()
                val cropX = call.argument<Number>("cropX")?.toInt()
                val cropY = call.argument<Number>("cropY")?.toInt()
                val cropW = call.argument<Number>("cropW")?.toInt()
                val cropH = call.argument<Number>("cropH")?.toInt()
                val targetW = call.argument<Number>("targetWidth")?.toInt()
                val targetH = call.argument<Number>("targetHeight")?.toInt()
                ioExecutor.execute {
                    val ok = runCatching {
                        MediaCodecBridge.extractPreviewFrame(
                            srcPath, outPath, isVideo, pos, maxW, cropX, cropY, cropW, cropH, targetW, targetH
                        )
                    }.getOrDefault(false)
                    mainHandler.post { result.success(ok) }
                }
            }

            "decodeToRgbaFile" -> {
                val srcPath = call.argument<String>("srcPath") ?: ""
                val rawOutPath = call.argument<String>("rawOutPath") ?: ""
                val width = (call.argument<Number>("width") ?: 0).toInt()
                val height = (call.argument<Number>("height") ?: 0).toInt()
                val isVideo = call.argument<Boolean>("isVideoFrame") ?: false
                val pos = (call.argument<Number>("positionSecs") ?: 0.5).toDouble()
                ioExecutor.execute {
                    val ok = runCatching {
                        MediaCodecBridge.decodeToRgbaFile(srcPath, rawOutPath, width, height, isVideo, pos)
                    }.getOrDefault(false)
                    mainHandler.post { result.success(ok) }
                }
            }

            "encodeRgbaFile" -> {
                val rawInPath = call.argument<String>("rawInPath") ?: ""
                val outPath = call.argument<String>("outPath") ?: ""
                val width = (call.argument<Number>("width") ?: 0).toInt()
                val height = (call.argument<Number>("height") ?: 0).toInt()
                val formatExt = call.argument<String>("formatExt") ?: "png"
                val quality = (call.argument<Number>("quality") ?: 95).toInt()
                ioExecutor.execute {
                    val ok = runCatching {
                        MediaCodecBridge.encodeRgbaFile(rawInPath, outPath, width, height, formatExt, quality)
                    }.getOrDefault(false)
                    mainHandler.post { result.success(ok) }
                }
            }

            "sampleSmartPatches" -> {
                val srcPath = call.argument<String>("srcPath") ?: ""
                val isVideo = call.argument<Boolean>("isVideo") ?: false
                val rawTimes = call.argument<List<*>>("times") ?: emptyList<Any>()
                val times = rawTimes.mapNotNull { (it as? Number)?.toDouble() }
                val rawOutPath = call.argument<String>("rawOutPath") ?: ""
                ioExecutor.execute {
                    val ok = runCatching {
                        MediaCodecBridge.sampleSmartPatches(srcPath, isVideo, times, rawOutPath)
                    }.getOrDefault(false)
                    mainHandler.post { result.success(ok) }
                }
            }

            "processImageDirect" -> {
                val jobId = call.argument<String>("jobId") ?: ""
                val cancelToken = MediaCodecBridge.registerJob(jobId)
                val params = MediaCodecBridge.DirectImageParams(
                    jobId = jobId,
                    srcPath = call.argument<String>("srcPath") ?: "",
                    outputPath = call.argument<String>("outputPath") ?: "",
                    targetScale = (call.argument<Number>("targetScale") ?: 2).toInt(),
                    formatExt = call.argument<String>("formatExt") ?: "png",
                    quality = (call.argument<Number>("quality") ?: 95).toInt(),
                    upscaleParamPath = call.argument<String>("upscaleParamPath") ?: "",
                    upscaleBinPath = call.argument<String>("upscaleBinPath") ?: "",
                    upscaleNativeScale = (call.argument<Number>("upscaleNativeScale") ?: 4).toInt(),
                    demoireParamPath = call.argument<String>("demoireParamPath") ?: "",
                    demoireBinPath = call.argument<String>("demoireBinPath") ?: "",
                    gpuIndex = (call.argument<Number>("gpuIndex") ?: 0).toInt(),
                    tileSize = (call.argument<Number>("tileSize") ?: 192).toInt(),
                    denoiseStrength = (call.argument<Number>("denoiseStrength") ?: 0.0).toFloat(),
                    sharpenStrength = (call.argument<Number>("sharpenStrength") ?: 0.0).toFloat(),
                    demoireStrength = (call.argument<Number>("demoireStrength") ?: 0.0).toFloat(),
                    deblockEnabled = call.argument<Boolean>("deblockEnabled") ?: false,
                    antiAliasEnabled = call.argument<Boolean>("antiAliasEnabled") ?: false,
                    vkCacheDir = File(filesDir, "models_cache/.vk_cache").absolutePath
                )
                ioExecutor.execute {
                    try {
                        val res = MediaCodecBridge.processImageDirect(params, cancelToken)
                        mainHandler.post {
                            result.success(
                                mapOf(
                                    "outputPath" to res.outputPath,
                                    "dstWidth" to res.dstWidth,
                                    "dstHeight" to res.dstHeight,
                                    "elapsedMs" to res.elapsedMs
                                )
                            )
                        }
                    } catch (e: InterruptedException) {
                        mainHandler.post { result.error("CANCELLED", "任务已取消", null) }
                    } catch (t: Throwable) {
                        mainHandler.post {
                            result.error("IMAGE_ERROR", t.message ?: t.javaClass.simpleName, null)
                        }
                    } finally {
                        MediaCodecBridge.releaseJobToken(jobId)
                    }
                }
            }

            "processVideoHardware" -> {
                val jobId = call.argument<String>("jobId") ?: ""
                val cancelToken = MediaCodecBridge.registerJob(jobId)
                val params = MediaCodecBridge.HardwareVideoParams(
                    jobId = jobId,
                    srcPath = call.argument<String>("srcPath") ?: "",
                    outputPath = call.argument<String>("outputPath") ?: "",
                    targetScale = (call.argument<Number>("targetScale") ?: 2).toInt(),
                    outWidth = (call.argument<Number>("outWidth") ?: 0).toInt(),
                    outHeight = (call.argument<Number>("outHeight") ?: 0).toInt(),
                    srcFps = (call.argument<Number>("srcFps") ?: 30.0).toDouble(),
                    outFps = (call.argument<Number>("outFps") ?: 30.0).toDouble(),
                    codec = call.argument<String>("codec") ?: "h264",
                    bitrateBps = (call.argument<Number>("bitrateBps") ?: 0).toInt(),
                    keepAudio = call.argument<Boolean>("keepAudio") ?: true,
                    upscaleParamPath = call.argument<String>("upscaleParamPath") ?: "",
                    upscaleBinPath = call.argument<String>("upscaleBinPath") ?: "",
                    upscaleNativeScale = (call.argument<Number>("upscaleNativeScale") ?: 4).toInt(),
                    rifeParamPath = call.argument<String>("rifeParamPath") ?: "",
                    rifeBinPath = call.argument<String>("rifeBinPath") ?: "",
                    demoireParamPath = call.argument<String>("demoireParamPath") ?: "",
                    demoireBinPath = call.argument<String>("demoireBinPath") ?: "",
                    tileSize = (call.argument<Number>("tileSize") ?: 192).toInt(),
                    denoiseStrength = (call.argument<Number>("denoiseStrength") ?: 0.0).toFloat(),
                    sharpenStrength = (call.argument<Number>("sharpenStrength") ?: 0.0).toFloat(),
                    demoireStrength = (call.argument<Number>("demoireStrength") ?: 0.0).toFloat(),
                    deblockEnabled = call.argument<Boolean>("deblockEnabled") ?: false,
                    antiAliasEnabled = call.argument<Boolean>("antiAliasEnabled") ?: false,
                    trimStartSecs = call.argument<Number>("trimStartSecs")?.toDouble(),
                    trimEndSecs = call.argument<Number>("trimEndSecs")?.toDouble(),
                    gpuIndex = (call.argument<Number>("gpuIndex") ?: 0).toInt(),
                    performanceMode = call.argument<String>("performanceMode") ?: "balanced",
                    rifeUhdMode = (call.argument<Number>("rifeUhdMode") ?: -1).toInt(),
                    sceneChangeThreshold = (call.argument<Number>("sceneChangeThreshold") ?: 0.35).toFloat(),
                    vkCacheDir = File(filesDir, "models_cache/.vk_cache").absolutePath
                )
                ioExecutor.execute {
                    try {
                        val res = MediaCodecBridge.processVideoHardware(params, cancelToken) { prog, fps, fIdx, tot, stage ->
                            mainHandler.post {
                                mediaChannel?.invokeMethod(
                                    "onVideoProgress",
                                    mapOf(
                                        "jobId" to jobId,
                                        "progress" to prog,
                                        "fps" to fps,
                                        "frameIndex" to fIdx,
                                        "totalFrames" to tot,
                                        "stage" to stage
                                    )
                                )
                            }
                        }
                        mainHandler.post {
                            result.success(
                                mapOf(
                                    "outputPath" to res.outputPath,
                                    "framesOut" to res.framesOut,
                                    "elapsedMs" to res.elapsedMs,
                                    "usedVulkanAi" to res.usedVulkanAi,
                                    "encoderLabel" to res.encoderLabel
                                )
                            )
                        }
                    } catch (e: InterruptedException) {
                        mainHandler.post { result.error("CANCELLED", "任务已取消", null) }
                    } catch (t: Throwable) {
                        mainHandler.post {
                            result.error("VIDEO_ERROR", t.message ?: t.javaClass.simpleName, null)
                        }
                    } finally {
                        MediaCodecBridge.releaseJobToken(jobId)
                    }
                }
            }

            "cancelVideoHardware" -> {
                val jobId = call.argument<String>("jobId") ?: ""
                if (jobId.isNotEmpty()) MediaCodecBridge.cancelJob(jobId)
                result.success(null)
            }

            "saveToGallery" -> {
                val path = call.argument<String>("path") ?: ""
                val isVideo = call.argument<Boolean>("isVideo") ?: false
                ioExecutor.execute {
                    val uriStr = runCatching { saveFileToMediaStore(path, isVideo) }.getOrNull()
                    mainHandler.post { result.success(uriStr) }
                }
            }

            "shareFile" -> {
                val path = call.argument<String>("path") ?: ""
                val ok = runCatching {
                    val f = File(path)
                    if (!f.exists()) return@runCatching false
                    val uri = FileProvider.getUriForFile(this, "$packageName.fileprovider", f)
                    val ext = f.extension.lowercase()
                    val mime = when (ext) {
                        "mp4", "mkv", "mov", "webm", "3gp", "m4v" -> "video/*"
                        "png" -> "image/png"
                        "jpg", "jpeg" -> "image/jpeg"
                        "webp" -> "image/webp"
                        "bmp" -> "image/bmp"
                        "tif", "tiff" -> "image/tiff"
                        else -> "*/*"
                    }
                    val share = Intent(Intent.ACTION_SEND).apply {
                        type = mime
                        putExtra(Intent.EXTRA_STREAM, uri)
                        addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
                    }
                    startActivity(Intent.createChooser(share, f.name))
                    true
                }.getOrDefault(false)
                result.success(ok)
            }

            "openExternalUrl" -> {
                val url = call.argument<String>("url") ?: ""
                val ok = runCatching {
                    startActivity(Intent(Intent.ACTION_VIEW, Uri.parse(url)))
                    true
                }.getOrDefault(false)
                result.success(ok)
            }

            "startForegroundService" -> {
                val title = call.argument<String>("title") ?: "LuminaScale"
                val detail = call.argument<String>("detail") ?: ""
                val progress = (call.argument<Number>("progress") ?: 0).toInt()
                val ok = runCatching {
                    val intent = Intent(this, UpscaleForegroundService::class.java).apply {
                        putExtra(UpscaleForegroundService.EXTRA_TITLE, title)
                        putExtra(UpscaleForegroundService.EXTRA_DETAIL, detail)
                        putExtra(UpscaleForegroundService.EXTRA_PROGRESS, progress)
                    }
                    ContextCompat.startForegroundService(this, intent)
                    true
                }.getOrDefault(false)
                result.success(ok)
            }

            "updateForegroundService" -> {
                val title = call.argument<String>("title") ?: "LuminaScale"
                val detail = call.argument<String>("detail") ?: ""
                val progress = (call.argument<Number>("progress") ?: 0).toInt()
                UpscaleForegroundService.updateProgressNotification(this, title, detail, progress)
                result.success(null)
            }

            "stopForegroundService" -> {
                runCatching {
                    stopService(Intent(this, UpscaleForegroundService::class.java))
                }
                result.success(null)
            }

            "seedStarterModels" -> {
                ioExecutor.execute {
                    val seeded = runCatching { seedStarterModelsFromAssets() }.getOrDefault(0)
                    mainHandler.post { result.success(seeded) }
                }
            }

            "setKeepScreenOn" -> {
                val enabled = call.argument<Boolean>("enabled") ?: false
                mainHandler.post {
                    runCatching {
                        if (enabled) {
                            window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
                        } else {
                            window.clearFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
                        }
                    }
                    result.success(true)
                }
            }

            "requestBatteryOptimization" -> {
                val ok = runCatching { openBatteryOptimizationSettings() }.getOrDefault(false)
                result.success(ok)
            }

            "requestNotificationPermission" -> {
                val ok = runCatching { requestNotificationPermissionOrOpenSettings() }.getOrDefault(false)
                result.success(ok)
            }

            "requestLegacyStoragePermission" -> {
                requestLegacyWritePermissionAsync(result)
            }

            "getCacheSizeBytes" -> {
                ioExecutor.execute {
                    val bytes = runCatching { computeDirSize(cacheDir) }.getOrDefault(0L)
                    mainHandler.post { result.success(bytes) }
                }
            }

            "clearTempCache" -> {
                ioExecutor.execute {
                    val freed = runCatching { clearDirectoryContents(cacheDir) }.getOrDefault(0L)
                    mainHandler.post { result.success(freed) }
                }
            }

            "getDeviceMemoryInfo" -> {
                val am = getSystemService(ACTIVITY_SERVICE) as? ActivityManager
                val mi = ActivityManager.MemoryInfo()
                am?.getMemoryInfo(mi)
                result.success(
                    mapOf(
                        "totalMemBytes" to mi.totalMem,
                        "availMemBytes" to mi.availMem,
                        "lowMemory" to mi.lowMemory,
                        "sdkInt" to Build.VERSION.SDK_INT
                    )
                )
            }

            "shareText" -> {
                val text = call.argument<String>("text") ?: ""
                val title = call.argument<String>("title") ?: "LuminaScale 日志"
                val ok = runCatching {
                    val intent = Intent(Intent.ACTION_SEND).apply {
                        type = "text/plain"
                        putExtra(Intent.EXTRA_SUBJECT, title)
                        putExtra(Intent.EXTRA_TEXT, text)
                    }
                    startActivity(Intent.createChooser(intent, title))
                    true
                }.getOrDefault(false)
                result.success(ok)
            }

            "exportLogFile" -> {
                val content = call.argument<String>("content") ?: ""
                val fileName = call.argument<String>("fileName") ?: "luminascale_log.txt"
                ioExecutor.execute {
                    val outPath = runCatching {
                        val extBase = getExternalFilesDir(Environment.DIRECTORY_DOCUMENTS) ?: filesDir
                        val dir = File(extBase, "LuminaScale_Logs").apply { mkdirs() }
                        val safeName = fileName.replace(Regex("[^a-zA-Z0-9._-]"), "_")
                        val out = File(dir, safeName)
                        out.writeText(content, Charsets.UTF_8)
                        out.absolutePath
                    }.getOrNull()
                    mainHandler.post { result.success(outPath) }
                }
            }

            else -> result.notImplemented()
        }
    }

    private fun seedStarterModelsFromAssets(): Int {
        val modelsDir = File(filesDir, "models_cache").apply { mkdirs() }
        val marker = File(modelsDir, ".starter_seeded_v1")
        val assetPacks = assets.list("starter_models") ?: return 0
        var copiedCount = 0
        for (packName in assetPacks) {
            if (packName.isBlank()) continue
            val files = assets.list("starter_models/$packName") ?: continue
            if (files.isEmpty()) continue
            val destPackDir = File(modelsDir, packName)
            var allPresent = destPackDir.isDirectory
            if (allPresent) {
                for (fname in files) {
                    val f = File(destPackDir, fname)
                    if (!f.exists() || f.length() <= 0L) {
                        allPresent = false
                        break
                    }
                }
            }
            if (allPresent) continue
            destPackDir.mkdirs()
            for (fname in files) {
                val dest = File(destPackDir, fname)
                if (dest.exists() && dest.length() > 0L) continue
                val tmp = File(destPackDir, "$fname.tmp")
                try {
                    assets.open("starter_models/$packName/$fname").use { input ->
                        FileOutputStream(tmp).use { output ->
                            input.copyTo(output, bufferSize = 64 * 1024)
                        }
                    }
                    if (dest.exists()) dest.delete()
                    if (!tmp.renameTo(dest)) {
                        tmp.copyTo(dest, overwrite = true)
                        tmp.delete()
                    }
                    copiedCount++
                } finally {
                    if (tmp.exists()) tmp.delete()
                }
            }
        }
        if (!marker.exists()) {
            runCatching { marker.writeText("v1", Charsets.UTF_8) }
        }
        return copiedCount
    }

    @SuppressLint("BatteryLife")
    private fun openBatteryOptimizationSettings(): Boolean {
        val pm = getSystemService(POWER_SERVICE) as? PowerManager
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
            if (pm != null && !pm.isIgnoringBatteryOptimizations(packageName)) {
                val direct = Intent(Settings.ACTION_REQUEST_IGNORE_BATTERY_OPTIMIZATIONS).apply {
                    data = Uri.parse("package:$packageName")
                }
                if (runCatching { startActivity(direct); true }.getOrDefault(false)) {
                    return true
                }
            }
            val listIntent = Intent(Settings.ACTION_IGNORE_BATTERY_OPTIMIZATION_SETTINGS)
            if (runCatching { startActivity(listIntent); true }.getOrDefault(false)) {
                return true
            }
        }
        val appDetails = Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS).apply {
            data = Uri.parse("package:$packageName")
        }
        startActivity(appDetails)
        return true
    }

    private fun requestNotificationPermissionOrOpenSettings(): Boolean {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            val granted = ContextCompat.checkSelfPermission(
                this,
                Manifest.permission.POST_NOTIFICATIONS
            ) == PackageManager.PERMISSION_GRANTED
            if (!granted) {
                ActivityCompat.requestPermissions(
                    this,
                    arrayOf(Manifest.permission.POST_NOTIFICATIONS),
                    1001
                )
                return true
            }
        }
        val intent = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            Intent(Settings.ACTION_APP_NOTIFICATION_SETTINGS).apply {
                putExtra(Settings.EXTRA_APP_PACKAGE, packageName)
            }
        } else {
            Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS).apply {
                data = Uri.parse("package:$packageName")
            }
        }
        startActivity(intent)
        return true
    }

    private fun requestLegacyWritePermissionAsync(result: MethodChannel.Result) {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            result.success(true)
            return
        }
        val granted = ContextCompat.checkSelfPermission(
            this,
            Manifest.permission.WRITE_EXTERNAL_STORAGE
        ) == PackageManager.PERMISSION_GRANTED
        if (granted) {
            result.success(true)
            return
        }
        pendingStoragePermResult?.success(false)
        pendingStoragePermResult = result
        ActivityCompat.requestPermissions(
            this,
            arrayOf(Manifest.permission.WRITE_EXTERNAL_STORAGE),
            1002
        )
    }

    override fun onRequestPermissionsResult(
        requestCode: Int,
        permissions: Array<out String>,
        grantResults: IntArray
    ) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
        if (requestCode == 1002) {
            val granted = grantResults.isNotEmpty() &&
                grantResults[0] == PackageManager.PERMISSION_GRANTED
            pendingStoragePermResult?.success(granted)
            pendingStoragePermResult = null
        }
    }

    private fun computeDirSize(dir: File): Long {
        if (!dir.exists()) return 0L
        var total = 0L
        val stack = ArrayDeque<File>()
        stack.add(dir)
        while (stack.isNotEmpty()) {
            val cur = stack.removeLast()
            val children = cur.listFiles() ?: continue
            for (c in children) {
                if (c.isDirectory) stack.add(c) else total += c.length()
            }
        }
        return total
    }

    private fun clearDirectoryContents(dir: File): Long {
        if (!dir.exists()) return 0L
        val before = computeDirSize(dir)
        // Preserve file_picker cache so media files currently queued in UI are never deleted.
        dir.listFiles()?.forEach { child ->
            val name = child.name.lowercase()
            if (name == "file_picker" || name.startsWith(".__tmp_")) return@forEach
            runCatching { child.deleteRecursively() }
        }
        val after = computeDirSize(dir)
        return (before - after).coerceAtLeast(0L)
    }

    @Suppress("DEPRECATION")
    private fun saveFileToMediaStore(path: String, isVideo: Boolean): String? {
        val file = File(path)
        if (!file.exists() || file.length() <= 0L) return null
        val ext = file.extension.lowercase()
        val mime = when {
            isVideo && ext == "webm" -> "video/webm"
            isVideo && ext == "3gp" -> "video/3gpp"
            isVideo && ext == "mkv" -> "video/x-matroska"
            isVideo -> "video/mp4"
            ext == "jpg" || ext == "jpeg" -> "image/jpeg"
            ext == "webp" -> "image/webp"
            ext == "bmp" -> "image/bmp"
            ext == "tif" || ext == "tiff" -> "image/tiff"
            else -> "image/png"
        }
        // Android 7-9 (API 24-28): write directly to public Pictures/Movies folder and trigger MediaScanner
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.Q) {
            val granted = ContextCompat.checkSelfPermission(
                this,
                Manifest.permission.WRITE_EXTERNAL_STORAGE
            ) == PackageManager.PERMISSION_GRANTED
            if (!granted) return null
            val publicRoot = Environment.getExternalStoragePublicDirectory(
                if (isVideo) Environment.DIRECTORY_MOVIES else Environment.DIRECTORY_PICTURES
            )
            val targetDir = File(publicRoot, "LuminaScale").apply { mkdirs() }
            var dest = File(targetDir, file.name)
            if (dest.exists()) {
                val base = file.nameWithoutExtension
                val suffix = if (ext.isNotEmpty()) ".$ext" else ""
                dest = File(targetDir, "${base}_${System.currentTimeMillis()}$suffix")
            }
            FileInputStream(file).use { fis ->
                FileOutputStream(dest).use { fos ->
                    fis.copyTo(fos)
                }
            }
            MediaScannerConnection.scanFile(this, arrayOf(dest.absolutePath), arrayOf(mime), null)
            return Uri.fromFile(dest).toString()
        }
        val values = ContentValues().apply {
            put(MediaStore.MediaColumns.DISPLAY_NAME, file.name)
            put(MediaStore.MediaColumns.MIME_TYPE, mime)
            put(
                MediaStore.MediaColumns.RELATIVE_PATH,
                if (isVideo) "${Environment.DIRECTORY_MOVIES}/LuminaScale"
                else "${Environment.DIRECTORY_PICTURES}/LuminaScale"
            )
            put(MediaStore.MediaColumns.IS_PENDING, 1)
        }
        val collection = if (isVideo) {
            MediaStore.Video.Media.EXTERNAL_CONTENT_URI
        } else {
            MediaStore.Images.Media.EXTERNAL_CONTENT_URI
        }
        val uri = contentResolver.insert(collection, values) ?: return null
        try {
            contentResolver.openOutputStream(uri)?.use { os ->
                FileInputStream(file).use { fis -> fis.copyTo(os) }
            } ?: throw IllegalStateException("Failed to open MediaStore output stream")
            values.clear()
            values.put(MediaStore.MediaColumns.IS_PENDING, 0)
            val updated = contentResolver.update(uri, values, null, null)
            if (updated <= 0) {
                contentResolver.delete(uri, null, null)
                return null
            }
            return uri.toString()
        } catch (t: Throwable) {
            contentResolver.delete(uri, null, null)
            throw t
        }
    }
}
