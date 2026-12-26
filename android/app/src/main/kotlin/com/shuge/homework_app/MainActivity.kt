package com.shuge.homework_app

import android.app.NotificationChannel
import android.app.NotificationManager
import android.content.ClipboardManager
import android.content.Context
import android.content.Intent
import android.content.pm.PackageInfo
import android.content.pm.PackageManager
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.graphics.Matrix
import android.media.ExifInterface
import android.media.MediaMetadataRetriever
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.provider.Settings
import android.view.View
import android.view.ViewGroup
import android.view.WindowManager
import android.webkit.JsPromptResult
import android.webkit.JsResult
import android.webkit.WebChromeClient
import android.webkit.WebResourceRequest
import android.webkit.WebSettings
import android.webkit.WebView
import android.webkit.WebViewClient
import android.widget.FrameLayout
import androidx.core.content.FileProvider
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import org.json.JSONObject
import org.json.JSONTokener
import java.io.File
import java.io.FileInputStream
import java.io.FileOutputStream
import java.security.MessageDigest
import java.util.UUID
import java.util.concurrent.Executors
import kotlin.math.max

/**
 * 剪贴板桥接。
 *
 * Flutter 自带的 Clipboard 只认纯文本；Android 上「复制多张图片」放进剪贴板的是
 * 若干 content:// URI，Dart 侧完全看不到。这里补两条通道：
 *  - peek   轻量探查（不落盘、不解码），用于「剪贴板里有 N 张图片」提示与去重
 *  - import 真正读取 → 按长边压缩 → 写进缓存目录，返回本地路径
 *
 * 压缩放在原生层做：剪贴板里的原图往往是几 MB 的截图，先压到长边 1600 再交给
 * Flutter 上传，既快又不卡主线程。
 */
class MainActivity : FlutterActivity() {
    private val channelName = "com.shuge.homework_app/clipboard"
    private val wakelockChannelName = "com.shuge.homework_app/wakelock"
    private val updaterChannelName = "com.shuge.homework_app/updater"
    private val mediaChannelName = "com.shuge.homework_app/media"
    private val linkPreviewChannelName = "com.shuge.homework_app/link_preview"
    private val worker = Executors.newSingleThreadExecutor()
    private val mediaExecutor = Executors.newFixedThreadPool(2)
    private val main = Handler(Looper.getMainLooper())
    private val activePreviewWebViews = HashSet<WebView>()

    private val imgSrcRegex =
        Regex("""<img[^>]+src\s*=\s*["']([^"']+)["']""", RegexOption.IGNORE_CASE)

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        ensureHomeworkNotificationChannel()
    }

    /**
     * 预建 Android 8+ 通知渠道（与服务端 FCM payload 的 channel_id 对齐）：
     *  - `homework_new` ：家长布置新作业 / 定时二次提醒（孩子端接收）
     *  - `homework_done`：孩子标记作业完成（家长端接收）
     *
     * 必须设为 IMPORTANCE_HIGH：否则澎湃/Android 13+ 上收到的通知只会静默折叠进状态栏，
     * 不会弹横幅提醒。渠道创建是幂等的，已存在时由系统保持用户的个性化设置。
     */
    private fun ensureHomeworkNotificationChannel() {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) return
        val nm = getSystemService(Context.NOTIFICATION_SERVICE) as? NotificationManager ?: return
        val newChannel = NotificationChannel(
            "homework_new",
            "新作业通知",
            NotificationManager.IMPORTANCE_HIGH,
        ).apply {
            description = "家长布置新作业或定时提醒时发送通知"
            enableVibration(true)
            setShowBadge(true)
        }
        val doneChannel = NotificationChannel(
            "homework_done",
            "作业完成通知",
            NotificationManager.IMPORTANCE_HIGH,
        ).apply {
            description = "孩子标记作业完成时通知家长"
            enableVibration(true)
            setShowBadge(true)
        }
        nm.createNotificationChannel(newChannel)
        nm.createNotificationChannel(doneChannel)
    }

    override fun onDestroy() {
        window.clearFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
        for (wv in activePreviewWebViews.toList()) {
            disposePreviewWebView(wv)
        }
        worker.shutdown()
        mediaExecutor.shutdown()
        super.onDestroy()
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, channelName)
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "peek" -> result.success(peekClipboard())
                    "import" -> {
                        val uris = call.argument<List<String>>("uris")
                        val maxSide = call.argument<Int>("maxSide") ?: 1600
                        val quality = call.argument<Int>("quality") ?: 85
                        val targets = if (!uris.isNullOrEmpty()) uris else collectImageUris()
                        if (worker.isShutdown) {
                            result.success(emptyList<String>())
                        } else {
                            worker.execute {
                                val saved = try {
                                    importImages(targets, maxSide, quality)
                                } catch (e: Throwable) {
                                    emptyList<String>()
                                }
                                main.post { result.success(saved) }
                            }
                        }
                    }
                    else -> result.notImplemented()
                }
            }

        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, wakelockChannelName)
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "set" -> {
                        val on = call.argument<Boolean>("on") ?: false
                        main.post {
                            if (!isFinishing && !isDestroyed) {
                                if (on) {
                                    window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
                                } else {
                                    window.clearFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
                                }
                            }
                            result.success(null)
                        }
                    }
                    else -> result.notImplemented()
                }
            }

        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, updaterChannelName)
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "canInstallPackages" -> result.success(canInstallPackages())
                    "openInstallSettings" -> result.success(openInstallSettings())
                    "inspectApk" -> {
                        val path = call.argument<String>("path") ?: ""
                        if (path.isEmpty() || worker.isShutdown) {
                            result.success(mapOf("valid" to false, "error" to "文件路径为空"))
                        } else {
                            worker.execute {
                                val info = try {
                                    inspectApk(path)
                                } catch (e: Throwable) {
                                    mapOf(
                                        "valid" to false,
                                        "error" to (e.message ?: "解析安装包失败"),
                                    )
                                }
                                main.post { result.success(info) }
                            }
                        }
                    }
                    "installApk" -> {
                        val path = call.argument<String>("path") ?: ""
                        result.success(installApk(path))
                    }
                    else -> result.notImplemented()
                }
            }

        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, mediaChannelName)
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "extractVideoPreview" -> {
                        val source = call.argument<String>("source") ?: ""
                        val isUrl = call.argument<Boolean>("isUrl") ?: false
                        val outputPath = call.argument<String>("outputPath") ?: ""
                        val maxWidth = (call.argument<Int>("maxWidth") ?: 640).coerceIn(160, 1280)
                        if (source.isEmpty() || mediaExecutor.isShutdown) {
                            result.success(mapOf("duration" to 0, "posterPath" to ""))
                        } else {
                            mediaExecutor.execute {
                                val data = try {
                                    extractVideoPreview(source, isUrl, outputPath, maxWidth)
                                } catch (_: Throwable) {
                                    mapOf("duration" to 0, "posterPath" to "")
                                }
                                main.post { result.success(data) }
                            }
                        }
                    }
                    else -> result.notImplemented()
                }
            }

        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, linkPreviewChannelName)
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "fetchRenderedPreview" -> {
                        val url = (call.argument<String>("url") ?: "").trim()
                        val timeoutMs = (call.argument<Int>("timeoutMs") ?: 5500)
                            .coerceIn(1500, 10000)
                        fetchRenderedPreview(url, timeoutMs, result)
                    }
                    else -> result.notImplemented()
                }
            }
    }

    // ---------------- 探查 ----------------

    private fun peekClipboard(): Map<String, Any> {
        val blank = mapOf(
            "hasImages" to false,
            "imageCount" to 0,
            "fingerprint" to "",
            "hasText" to false,
            "text" to "",
            "uris" to emptyList<String>(),
            "ageMs" to Long.MAX_VALUE,
            "html" to "",
        )
        val cm = getSystemService(Context.CLIPBOARD_SERVICE) as? ClipboardManager ?: return blank
        val clip = cm.primaryClip ?: return blank
        if (clip.itemCount == 0) return blank

        val texts = ArrayList<String>()
        val rawUris = ArrayList<String>()
        val htmlUris = ArrayList<String>()
        val htmls = ArrayList<String>()

        for (i in 0 until clip.itemCount) {
            val item = clip.getItemAt(i) ?: continue
            // 纯文本项：也可能本身就是一段 content:// 地址（某些文件管理器这么复制）
            val t = item.text?.toString()
            if (!t.isNullOrBlank()) {
                if (t.startsWith("content://") || t.startsWith("file://")) {
                    rawUris.add(t.trim())
                } else {
                    texts.add(t)
                }
            }
            item.htmlText?.toString()?.let { html ->
                htmls.add(html)
                for (m in imgSrcRegex.findAll(html)) {
                    htmlUris.add(m.groupValues[1])
                }
            }
            item.uri?.toString()?.let { rawUris.add(it) }
        }

        val imageUris = rawUris.distinct().filter { isImageUri(it) }
        val finalUris = if (imageUris.isNotEmpty()) {
            imageUris
        } else {
            htmlUris.distinct().filter { isImageUri(it) }
        }

        val text = texts.joinToString("\n")
        val ts = try {
            clip.description.timestamp
        } catch (e: Throwable) {
            0L
        }
        val ageMs = if (ts <= 0) Long.MAX_VALUE else (System.currentTimeMillis() - ts).coerceAtLeast(0L)
        val fingerprint = "$ts|${clip.itemCount}|${finalUris.joinToString(",")}|${text.length}|${text.hashCode()}"

        return mapOf(
            "hasImages" to finalUris.isNotEmpty(),
            "imageCount" to finalUris.size,
            "fingerprint" to fingerprint,
            "hasText" to text.isNotBlank(),
            "text" to text,
            "uris" to finalUris,
            "ageMs" to ageMs,
            "html" to htmls.joinToString("\n<!--SPLIT-->\n"),
        )
    }

    private fun collectImageUris(): List<String> {
        val cm = getSystemService(Context.CLIPBOARD_SERVICE) as? ClipboardManager ?: return emptyList()
        val clip = cm.primaryClip ?: return emptyList()
        val raw = ArrayList<String>()
        for (i in 0 until clip.itemCount) {
            val item = clip.getItemAt(i) ?: continue
            item.uri?.toString()?.let { raw.add(it) }
            item.text?.toString()?.takeIf {
                it.startsWith("content://") || it.startsWith("file://")
            }?.let { raw.add(it.trim()) }
            item.htmlText?.toString()?.let { html ->
                imgSrcRegex.findAll(html).forEach { raw.add(it.groupValues[1]) }
            }
        }
        return raw.distinct().filter { isImageUri(it) }
    }

    private fun isImageUri(raw: String): Boolean {
        return try {
            val uri = Uri.parse(raw)
            when (uri.scheme) {
                "content" -> {
                    val type = contentResolver.getType(uri)
                    if (!type.isNullOrEmpty()) {
                        type.startsWith("image/")
                    } else {
                        looksLikeImageFile(uri.path ?: "")
                    }
                }
                "file" -> looksLikeImageFile(uri.path ?: "")
                else -> false
            }
        } catch (e: Throwable) {
            false
        }
    }

    private fun looksLikeImageFile(path: String): Boolean {
        val p = path.lowercase()
        return p.endsWith(".jpg") || p.endsWith(".jpeg") || p.endsWith(".png") ||
            p.endsWith(".webp") || p.endsWith(".heic") || p.endsWith(".bmp")
    }

    // ---------------- 导入 ----------------

    private fun importImages(uris: List<String>, maxSide: Int, quality: Int): List<String> {
        val dir = File(cacheDir, "clip_images")
        if (!dir.exists()) dir.mkdirs()
        cleanOldFiles(dir)
        val out = ArrayList<String>()
        for (raw in uris) {
            val saved = try {
                saveOne(raw, dir, maxSide, quality)
            } catch (e: Throwable) {
                android.util.Log.e("ClipImport", "fail $raw", e)
                null
            }
            if (saved != null) out.add(saved)
        }
        return out
    }

    private fun saveOne(raw: String, dir: File, maxSide: Int, quality: Int): String? {
        val uri = Uri.parse(raw)
        val orientation = readExifOrientation(uri)
        val decoded = decodeSampled(uri, maxSide) ?: return null
        var scaled: Bitmap? = null
        var oriented: Bitmap? = null
        try {
            scaled = if (max(decoded.width, decoded.height) > maxSide) {
                scaleTo(decoded, maxSide)
            } else {
                decoded
            }
            oriented = applyExifOrientation(scaled, orientation)
            val file = File(dir, UUID.randomUUID().toString() + ".jpg")
            FileOutputStream(file).use { fos ->
                oriented.compress(Bitmap.CompressFormat.JPEG, quality, fos)
            }
            if (file.length() > 0L) {
                return file.absolutePath
            }
            file.delete()
            return null
        } finally {
            if (oriented != null && oriented !== scaled && oriented !== decoded) {
                oriented.recycle()
            }
            if (scaled != null && scaled !== decoded) {
                scaled.recycle()
            }
            decoded.recycle()
        }
    }

    private fun readExifOrientation(uri: Uri): Int {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.N) {
            return ExifInterface.ORIENTATION_NORMAL
        }
        return try {
            contentResolver.openInputStream(uri)?.use { stream ->
                ExifInterface(stream).getAttributeInt(
                    ExifInterface.TAG_ORIENTATION,
                    ExifInterface.ORIENTATION_NORMAL,
                )
            } ?: ExifInterface.ORIENTATION_NORMAL
        } catch (_: Throwable) {
            ExifInterface.ORIENTATION_NORMAL
        }
    }

    private fun applyExifOrientation(src: Bitmap, orientation: Int): Bitmap {
        val matrix = Matrix()
        when (orientation) {
            ExifInterface.ORIENTATION_FLIP_HORIZONTAL -> matrix.setScale(-1f, 1f)
            ExifInterface.ORIENTATION_ROTATE_180 -> matrix.setRotate(180f)
            ExifInterface.ORIENTATION_FLIP_VERTICAL -> {
                matrix.setRotate(180f)
                matrix.postScale(-1f, 1f)
            }
            ExifInterface.ORIENTATION_TRANSPOSE -> {
                matrix.setRotate(90f)
                matrix.postScale(-1f, 1f)
            }
            ExifInterface.ORIENTATION_ROTATE_90 -> matrix.setRotate(90f)
            ExifInterface.ORIENTATION_TRANSVERSE -> {
                matrix.setRotate(-90f)
                matrix.postScale(-1f, 1f)
            }
            ExifInterface.ORIENTATION_ROTATE_270 -> matrix.setRotate(270f)
            else -> return src
        }
        return Bitmap.createBitmap(src, 0, 0, src.width, src.height, matrix, true)
    }

    private fun decodeSampled(uri: Uri, maxSide: Int): Bitmap? {
        // 注意：inJustDecodeBounds 时 decodeStream 本来就返回 null，只负责回填宽高。
        // 这里必须分开判断「流打不开」和「解析结果」，否则每张图都会当成失败。
        val bounds = BitmapFactory.Options().apply { inJustDecodeBounds = true }
        val boundStream = contentResolver.openInputStream(uri) ?: return null
        boundStream.use { BitmapFactory.decodeStream(it, null, bounds) }
        if (bounds.outWidth <= 0 || bounds.outHeight <= 0) return null

        var sample = 1
        while (max(bounds.outWidth, bounds.outHeight) / (sample * 2) >= maxSide) {
            sample *= 2
        }
        val opts = BitmapFactory.Options().apply { inSampleSize = sample }
        val pixelStream = contentResolver.openInputStream(uri) ?: return null
        return pixelStream.use { BitmapFactory.decodeStream(it, null, opts) }
    }

    private fun scaleTo(src: Bitmap, maxSide: Int): Bitmap {
        val ratio = maxSide.toFloat() / max(src.width, src.height)
        val w = (src.width * ratio).toInt().coerceAtLeast(1)
        val h = (src.height * ratio).toInt().coerceAtLeast(1)
        return Bitmap.createScaledBitmap(src, w, h, true)
    }

    private fun cleanOldFiles(dir: File) {
        val cutoff = System.currentTimeMillis() - 3L * 24 * 3600 * 1000
        dir.listFiles()?.forEach { f ->
            if (f.isFile && f.lastModified() < cutoff) f.delete()
        }
    }

    // ---------------- 应用内更新安装 ----------------

    private fun canInstallPackages(): Boolean {
        return if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            packageManager.canRequestPackageInstalls()
        } else {
            true
        }
    }

    private fun openInstallSettings(): Boolean {
        return try {
            val intent = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                Intent(
                    Settings.ACTION_MANAGE_UNKNOWN_APP_SOURCES,
                    Uri.parse("package:$packageName"),
                )
            } else {
                Intent(Settings.ACTION_SECURITY_SETTINGS)
            }.apply {
                addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
            }
            startActivity(intent)
            true
        } catch (_: Throwable) {
            try {
                val fallback = Intent(Settings.ACTION_SECURITY_SETTINGS).apply {
                    addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                }
                startActivity(fallback)
                true
            } catch (_: Throwable) {
                false
            }
        }
    }

    /**
     * 安装前在后台线程校验 APK：文件完整性（SHA-256）、包名、versionCode，
     * 并比对下载包与当前已安装版本的签名证书，提前发现「测试版→正式版」签名冲突。
     */
    private fun inspectApk(path: String): Map<String, Any> {
        val file = File(path)
        if (!file.isFile || file.length() <= 0L) {
            return mapOf("valid" to false, "error" to "安装包文件不存在")
        }

        val sha256 = computeFileSha256(file)
        val apkInfo = readArchivePackageInfo(path)
            ?: return mapOf(
                "valid" to false,
                "sha256" to sha256,
                "error" to "安装包已损坏或未下载完整",
            )

        val apkPkg = apkInfo.packageName ?: ""
        val apkVersionCode = versionCodeOf(apkInfo)
        val apkVersionName = apkInfo.versionName ?: ""

        val installedInfo = readInstalledPackageInfo()
        val installedVersionCode = installedInfo?.let { versionCodeOf(it) } ?: 0L
        val installedCerts = installedInfo?.let { extractSignerDigests(it) } ?: emptySet()
        val apkCerts = extractSignerDigests(apkInfo)

        // 仅当两边都成功读出证书且无交集时判定签名冲突，避免旧 ROM 读不出 v2 证书时误报
        val signatureMismatch = installedCerts.isNotEmpty() &&
            apkCerts.isNotEmpty() &&
            installedCerts.intersect(apkCerts).isEmpty()

        return mapOf(
            "valid" to true,
            "sha256" to sha256,
            "packageName" to apkPkg,
            "installedPackageName" to packageName,
            "packageMismatch" to (apkPkg.isNotEmpty() && apkPkg != packageName),
            "versionCode" to apkVersionCode,
            "versionName" to apkVersionName,
            "installedVersionCode" to installedVersionCode,
            "signatureMismatch" to signatureMismatch,
        )
    }

    private fun installApk(path: String): Map<String, Any> {
        val file = File(path)
        if (!file.isFile || file.length() <= 0L) {
            return mapOf("status" to "missing", "message" to "安装包文件不存在")
        }
        if (!canInstallPackages()) {
            return mapOf("status" to "need_permission")
        }
        return try {
            val contentUri = FileProvider.getUriForFile(
                this,
                "$packageName.update_provider",
                file,
            )
            val intent = Intent(Intent.ACTION_VIEW).apply {
                setDataAndType(contentUri, "application/vnd.android.package-archive")
                addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
            }
            startActivity(intent)
            mapOf("status" to "launched")
        } catch (e: Throwable) {
            mapOf(
                "status" to "error",
                "message" to (e.message ?: "无法拉起系统安装器"),
            )
        }
    }

    @Suppress("DEPRECATION")
    private fun readArchivePackageInfo(path: String): PackageInfo? {
        return try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                packageManager.getPackageArchiveInfo(
                    path,
                    PackageManager.PackageInfoFlags.of(
                        PackageManager.GET_SIGNING_CERTIFICATES.toLong(),
                    ),
                )
            } else if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
                packageManager.getPackageArchiveInfo(
                    path,
                    PackageManager.GET_SIGNING_CERTIFICATES,
                )
            } else {
                packageManager.getPackageArchiveInfo(path, PackageManager.GET_SIGNATURES)
            }
        } catch (_: Throwable) {
            null
        }
    }

    @Suppress("DEPRECATION")
    private fun readInstalledPackageInfo(): PackageInfo? {
        return try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                packageManager.getPackageInfo(
                    packageName,
                    PackageManager.PackageInfoFlags.of(
                        PackageManager.GET_SIGNING_CERTIFICATES.toLong(),
                    ),
                )
            } else if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
                packageManager.getPackageInfo(
                    packageName,
                    PackageManager.GET_SIGNING_CERTIFICATES,
                )
            } else {
                packageManager.getPackageInfo(packageName, PackageManager.GET_SIGNATURES)
            }
        } catch (_: Throwable) {
            null
        }
    }

    @Suppress("DEPRECATION")
    private fun versionCodeOf(info: PackageInfo): Long {
        return if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
            info.longVersionCode
        } else {
            info.versionCode.toLong()
        }
    }

    @Suppress("DEPRECATION")
    private fun extractSignerDigests(info: PackageInfo): Set<String> {
        val rawSigners = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
            val s = info.signingInfo ?: return emptySet()
            if (s.hasMultipleSigners()) s.apkContentsSigners else s.signingCertificateHistory
        } else {
            info.signatures
        } ?: return emptySet()

        val out = HashSet<String>(rawSigners.size)
        for (sig in rawSigners) {
            val bytes = sig?.toByteArray() ?: continue
            val digest = MessageDigest.getInstance("SHA-256").digest(bytes)
            out.add(digest.joinToString("") { "%02x".format(it) })
        }
        return out
    }

    private fun computeFileSha256(file: File): String {
        val md = MessageDigest.getInstance("SHA-256")
        val buf = ByteArray(64 * 1024)
        FileInputStream(file).use { fis ->
            while (true) {
                val n = fis.read(buf)
                if (n <= 0) break
                md.update(buf, 0, n)
            }
        }
        return md.digest().joinToString("") { "%02x".format(it) }
    }

    // ---------------- 视频封面与时长提取 ----------------

    /**
     * 使用系统内置 MediaMetadataRetriever 提取视频时长与代表帧（0.5s 处关键帧，避开片头黑屏），
     * 按 [maxWidth] 等比缩放后以 JPEG 原子写入 [outputPath]。本地文件与远端 URL 通用。
     */
    private fun extractVideoPreview(
        source: String,
        isUrl: Boolean,
        outputPath: String,
        maxWidth: Int,
    ): Map<String, Any> {
        val retriever = MediaMetadataRetriever()
        try {
            if (isUrl) {
                retriever.setDataSource(source, HashMap<String, String>())
            } else {
                val file = File(source)
                if (!file.isFile || file.length() <= 0L) {
                    return mapOf("duration" to 0, "posterPath" to "")
                }
                retriever.setDataSource(source)
            }
            val durMs = retriever
                .extractMetadata(MediaMetadataRetriever.METADATA_KEY_DURATION)
                ?.toLongOrNull() ?: 0L
            val durationSec = if (durMs > 0L) ((durMs + 500L) / 1000L).toInt() else 0

            val timeUs = if (durMs >= 1000L) 500_000L else 0L
            var bmp: Bitmap? = null
            try {
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O_MR1) {
                    val origW = retriever
                        .extractMetadata(MediaMetadataRetriever.METADATA_KEY_VIDEO_WIDTH)
                        ?.toIntOrNull() ?: 0
                    val origH = retriever
                        .extractMetadata(MediaMetadataRetriever.METADATA_KEY_VIDEO_HEIGHT)
                        ?.toIntOrNull() ?: 0
                    val rot = retriever
                        .extractMetadata(MediaMetadataRetriever.METADATA_KEY_VIDEO_ROTATION)
                        ?.toIntOrNull() ?: 0
                    val dispW = if (rot == 90 || rot == 270) origH else origW
                    val dispH = if (rot == 90 || rot == 270) origW else origH
                    if (dispW > 0 && dispH > 0) {
                        val targetW = maxWidth.coerceAtMost(dispW).coerceAtLeast(1)
                        val targetH = ((dispH.toLong() * targetW) / dispW)
                            .toInt()
                            .coerceAtLeast(1)
                        bmp = retriever.getScaledFrameAtTime(
                            timeUs,
                            MediaMetadataRetriever.OPTION_CLOSEST_SYNC,
                            targetW,
                            targetH,
                        )
                    }
                }
                if (bmp == null) {
                    bmp = retriever.getFrameAtTime(
                        timeUs,
                        MediaMetadataRetriever.OPTION_CLOSEST_SYNC,
                    )
                }
                if (bmp == null && timeUs > 0L) {
                    bmp = retriever.getFrameAtTime(
                        0L,
                        MediaMetadataRetriever.OPTION_CLOSEST_SYNC,
                    )
                }

                var savedPath = ""
                if (bmp != null && outputPath.isNotEmpty()) {
                    var scaled: Bitmap? = null
                    try {
                        scaled = if (max(bmp.width, bmp.height) > maxWidth) {
                            scaleTo(bmp, maxWidth)
                        } else {
                            bmp
                        }
                        val targetFile = File(outputPath)
                        targetFile.parentFile?.mkdirs()
                        val tmpFile = File("$outputPath.part")
                        FileOutputStream(tmpFile).use { fos ->
                            scaled.compress(Bitmap.CompressFormat.JPEG, 82, fos)
                        }
                        if (tmpFile.length() > 0L) {
                            if (targetFile.exists()) targetFile.delete()
                            if (tmpFile.renameTo(targetFile)) {
                                savedPath = targetFile.absolutePath
                            }
                        } else {
                            tmpFile.delete()
                        }
                    } finally {
                        if (scaled != null && scaled !== bmp) scaled.recycle()
                    }
                }
                return mapOf("duration" to durationSec, "posterPath" to savedPath)
            } finally {
                bmp?.recycle()
            }
        } finally {
            try {
                retriever.release()
            } catch (_: Throwable) {
            }
        }
    }

    // ---------------- SPA 链接渲染预览 ----------------

    /**
     * 使用不可见的离线尺寸 WebView 正常加载前端单页应用（如新东方分级阅读、课程分享页等），
     * 等接口数据渲染到 DOM 后提取标题、副标题与封面图。
     *
     * 防护措施：
     *  - 仅放行 http/https，拦截一切自定义 scheme（readingprotoc://、weixin://、intent://）
     *    及应用商店下载跳转，绝不误唤起第三方 App；
     *  - 屏蔽 JS alert/confirm/prompt，防止脚本弹窗卡死；
     *  - 挂在不可见/不可交互层上获得真实视口尺寸（触发 v-lazy 等懒加载），完成或超时后立即销毁。
     */
    private fun fetchRenderedPreview(
        url: String,
        timeoutMs: Int,
        result: MethodChannel.Result,
    ) {
        val parsed = try {
            Uri.parse(url)
        } catch (_: Throwable) {
            null
        }
        val scheme = (parsed?.scheme ?: "").lowercase()
        if (parsed == null || (scheme != "http" && scheme != "https") || parsed.host.isNullOrEmpty()) {
            result.success(null)
            return
        }

        main.post {
            if (isFinishing || isDestroyed) {
                result.success(null)
                return@post
            }

            val webView = try {
                WebView(this)
            } catch (_: Throwable) {
                result.success(null)
                return@post
            }

            var finished = false
            var bestPayload: Map<String, String>? = null
            val scheduled = ArrayList<Runnable>()

            fun finish(payload: Map<String, String>?) {
                if (finished) return
                finished = true
                for (r in scheduled) main.removeCallbacks(r)
                scheduled.clear()
                disposePreviewWebView(webView)
                result.success(payload)
            }

            val extractScript = """
                (function() {
                  try { window.dispatchEvent(new Event('scroll')); } catch (e) {}
                  function clean(s) { return (s || '').replace(/\s+/g, ' ').trim(); }
                  function meta(keys) {
                    for (var i = 0; i < keys.length; i++) {
                      var el = document.querySelector('meta[property="' + keys[i] + '"], meta[name="' + keys[i] + '"]');
                      if (el && el.content && clean(el.content)) return clean(el.content);
                    }
                    return '';
                  }
                  function absUrl(u) {
                    u = clean(u);
                    if (!u || /^data:/i.test(u) || /^blob:/i.test(u)) return '';
                    if (/^(?:undefined|null)(?:[/?#]|$)/i.test(u)) return '';
                    if (/\/(?:undefined|null)(?:\?|$)/i.test(u)) return '';
                    try {
                      var r = new URL(u, location.href).href;
                      return /^https?:\/\//i.test(r) ? r : '';
                    } catch (e) { return ''; }
                  }

                  var docTitle = clean(document.title);
                  var ogTitle = meta(['og:title', 'twitter:title']);
                  var ogDesc = meta(['og:description', 'twitter:description', 'description']);
                  var ogSite = meta(['og:site_name']);
                  var ogImg = absUrl(meta(['og:image', 'og:image:url', 'og:image:secure_url', 'twitter:image']));

                  var heading = '';
                  var hSelectors = [
                    '[class*="bookTitle" i]',
                    '[class*="book-title" i]',
                    '[class*="courseTitle" i]',
                    '[class*="lessonTitle" i]',
                    '[class*="article-title" i]',
                    '[class*="articleTitle" i]',
                    'article h1',
                    'main h1',
                    'h1',
                    '[class*="title" i]'
                  ];
                  var badTextRe = /^(?:《\s*》|《\s*undefined\s*》|正在加载|加载中|loading\.{0,3}|打开\s*app|下载\s*app|点击右上角)$/i;
                  for (var s = 0; s < hSelectors.length && !heading; s++) {
                    var els = document.querySelectorAll(hSelectors[s]);
                    for (var j = 0; j < els.length; j++) {
                      var el = els[j];
                      if (el.closest && el.closest('[style*="display: none"], [style*="display:none"]')) continue;
                      var t = clean(el.innerText || el.textContent);
                      if (!t || t.length < 2 || t.length > 140) continue;
                      if (badTextRe.test(t)) continue;
                      if (t.replace(/[《》「」【】\[\]()（）\s]/g, '').length < 2) continue;
                      heading = t;
                      break;
                    }
                  }

                  var bodyDesc = '';
                  var dSelectors = [
                    '[class*="bookDesc" i]',
                    '[class*="courseDesc" i]',
                    '[class*="subTitle" i]',
                    '[class*="subtitle" i]',
                    '[class*="summary" i]',
                    '[class*="desc" i]',
                    '[class*="appText" i] p',
                    'article p',
                    'main p'
                  ];
                  for (var ds = 0; ds < dSelectors.length && !bodyDesc; ds++) {
                    var dels = document.querySelectorAll(dSelectors[ds]);
                    for (var dj = 0; dj < dels.length; dj++) {
                      var dt = clean(dels[dj].innerText || dels[dj].textContent);
                      if (!dt || dt.length < 4 || dt.length > 200) continue;
                      if (dt === heading || dt === docTitle || badTextRe.test(dt)) continue;
                      if (/点击右上角|用浏览器打开/.test(dt)) continue;
                      bodyDesc = dt;
                      break;
                    }
                  }

                  var bestImg = ogImg;
                  if (!bestImg) {
                    var badImgRe = /(?:playbtn|downloadbtn|shareplay|applogo|study_icon|jiesuo|sharepic|arrow|qrcode|qr_code|spinner|loading|favicon|avatar|badge|\bbtn\b|button|icon\.|\.svg(?:\?|$))/i;
                    var imgs = document.querySelectorAll('img');
                    var bestScore = -1;
                    for (var k = 0; k < imgs.length; k++) {
                      var im = imgs[k];
                      if (im.closest && im.closest('[style*="display: none"], [style*="display:none"]')) continue;
                      var raw = im.currentSrc || im.getAttribute('src') || im.getAttribute('data-src') || im.getAttribute('data-original') || im.getAttribute('data-lazy-src') || '';
                      var u = absUrl(raw);
                      if (!u) continue;
                      var cls = (im.className && typeof im.className === 'string' ? im.className : '') + ' ' + (im.id || '');
                      if (badImgRe.test(u) || badImgRe.test(cls)) continue;
                      var score = 10;
                      if (/(?:bookimg|cover|poster|thumb|banner|course|lesson|pic)/i.test(cls)) score += 100;
                      var w = im.naturalWidth || im.clientWidth || 0;
                      var h = im.naturalHeight || im.clientHeight || 0;
                      if (w > 0 && h > 0) {
                        if (w < 60 || h < 60) continue;
                        score += Math.min(w, 600) / 10;
                      }
                      if (score > bestScore) {
                        bestScore = score;
                        bestImg = u;
                      }
                    }
                  }

                  var finalTitle = ogTitle || heading || docTitle;
                  var finalSite = ogSite || (heading && docTitle && heading !== docTitle ? docTitle : location.hostname);
                  var finalDesc = ogDesc;
                  if (!finalDesc) {
                    if (docTitle && finalTitle !== docTitle && bodyDesc) {
                      finalDesc = '【' + docTitle + '】' + bodyDesc;
                    } else if (bodyDesc) {
                      finalDesc = bodyDesc;
                    } else if (docTitle && finalTitle !== docTitle) {
                      finalDesc = docTitle;
                    }
                  }

                  var ready = !!(bestImg && (ogTitle || heading));
                  return {
                    title: finalTitle.slice(0, 200),
                    desc: finalDesc.slice(0, 300),
                    site: finalSite.slice(0, 100),
                    image: bestImg.slice(0, 1000),
                    ready: ready
                  };
                })();
            """.trimIndent()

            fun probeDom(isFinal: Boolean) {
                if (finished) return
                try {
                    webView.evaluateJavascript(extractScript) { raw ->
                        if (finished) return@evaluateJavascript
                        val obj = parseEvalJsonObject(raw)
                        if (obj != null) {
                            val title = obj.optString("title", "").trim()
                            val desc = obj.optString("desc", "").trim()
                            val site = obj.optString("site", "").trim()
                            val image = obj.optString("image", "").trim()
                            val ready = obj.optBoolean("ready", false)
                            if (title.isNotEmpty() || desc.isNotEmpty() || image.isNotEmpty()) {
                                val candidate = mapOf(
                                    "title" to title,
                                    "desc" to desc,
                                    "site" to site,
                                    "image" to image,
                                )
                                val prev = bestPayload
                                val prevScore = (if (prev?.get("image").isNullOrEmpty()) 0 else 2) +
                                    (if (prev?.get("desc").isNullOrEmpty()) 0 else 1) +
                                    (if (prev?.get("title").isNullOrEmpty()) 0 else 1)
                                val curScore = (if (image.isEmpty()) 0 else 2) +
                                    (if (desc.isEmpty()) 0 else 1) +
                                    (if (title.isEmpty()) 0 else 1)
                                if (prev == null || curScore >= prevScore) {
                                    bestPayload = candidate
                                }
                            }
                            if (ready) {
                                finish(bestPayload)
                                return@evaluateJavascript
                            }
                        }
                        if (isFinal) finish(bestPayload)
                    }
                } catch (_: Throwable) {
                    if (isFinal) finish(bestPayload)
                }
            }

            fun schedule(delayMs: Long, action: () -> Unit) {
                val r = Runnable { action() }
                scheduled.add(r)
                main.postDelayed(r, delayMs)
            }

            webView.settings.apply {
                @Suppress("SetJavaScriptEnabled")
                javaScriptEnabled = true
                domStorageEnabled = true
                loadsImagesAutomatically = true
                blockNetworkImage = false
                mediaPlaybackRequiresUserGesture = true
                mixedContentMode = WebSettings.MIXED_CONTENT_COMPATIBILITY_MODE
                // 桌面 Chrome UA：避开部分 H5 页检测到 Android/iPad 后自动触发深链或重定向
                userAgentString =
                    "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 " +
                        "(KHTML, like Gecko) Chrome/124.0.0.0 Safari/537.36"
            }
            // 保持 VISIBLE + alpha=0 + 移出视口，确保 Chromium WebView 不进入后台节流，
            // 让 IntersectionObserver / v-lazy 等懒加载图片正常触发，同时完全不可见、不可点击
            webView.visibility = View.VISIBLE
            webView.alpha = 0f
            webView.isFocusable = false
            webView.isFocusableInTouchMode = false
            webView.isClickable = false
            webView.translationX = -10000f
            webView.importantForAccessibility =
                View.IMPORTANT_FOR_ACCESSIBILITY_NO_HIDE_DESCENDANTS

            webView.webChromeClient = object : WebChromeClient() {
                override fun onJsAlert(
                    view: WebView?,
                    url: String?,
                    message: String?,
                    result: JsResult?,
                ): Boolean {
                    result?.cancel()
                    return true
                }

                override fun onJsConfirm(
                    view: WebView?,
                    url: String?,
                    message: String?,
                    result: JsResult?,
                ): Boolean {
                    result?.cancel()
                    return true
                }

                override fun onJsPrompt(
                    view: WebView?,
                    url: String?,
                    message: String?,
                    defaultValue: String?,
                    result: JsPromptResult?,
                ): Boolean {
                    result?.cancel()
                    return true
                }
            }

            webView.webViewClient = object : WebViewClient() {
                override fun shouldOverrideUrlLoading(
                    view: WebView?,
                    request: WebResourceRequest?,
                ): Boolean {
                    val u = request?.url ?: return true
                    val s = (u.scheme ?: "").lowercase()
                    if (s != "http" && s != "https") return true
                    val host = (u.host ?: "").lowercase()
                    val path = (u.path ?: "").lowercase()
                    if (host.contains("appgallery.huawei.com") ||
                        host.contains("apps.apple.com") ||
                        host.contains("itunes.apple.com") ||
                        host.contains("sj.qq.com") ||
                        path.contains("appdownload")
                    ) {
                        return true
                    }
                    return false
                }

                override fun onPageFinished(view: WebView?, finishedUrl: String?) {
                    super.onPageFinished(view, finishedUrl)
                    schedule(350L) { probeDom(false) }
                }
            }

            activePreviewWebViews.add(webView)
            val decor = window?.decorView as? ViewGroup
            if (decor != null) {
                decor.addView(webView, FrameLayout.LayoutParams(390, 844))
            } else {
                webView.measure(
                    View.MeasureSpec.makeMeasureSpec(390, View.MeasureSpec.EXACTLY),
                    View.MeasureSpec.makeMeasureSpec(844, View.MeasureSpec.EXACTLY),
                )
                webView.layout(0, 0, 390, 844)
            }

            // 独立于 onPageFinished 定时轮询：即使第三方统计脚本卡住，也能在业务接口返回后立刻收尾
            for (ms in longArrayOf(900L, 1600L, 2500L, 3600L, 4600L)) {
                if (ms < timeoutMs - 200L) {
                    schedule(ms) { probeDom(false) }
                }
            }
            schedule(timeoutMs.toLong()) { probeDom(true) }

            webView.loadUrl(url)
        }
    }

    private fun disposePreviewWebView(webView: WebView) {
        activePreviewWebViews.remove(webView)
        try {
            (webView.parent as? ViewGroup)?.removeView(webView)
            webView.stopLoading()
            webView.loadUrl("about:blank")
            webView.webViewClient = WebViewClient()
            webView.webChromeClient = null
            webView.destroy()
        } catch (_: Throwable) {
        }
    }

    private fun parseEvalJsonObject(raw: String?): JSONObject? {
        if (raw.isNullOrBlank() || raw == "null") return null
        return try {
            val v = JSONTokener(raw).nextValue()
            when (v) {
                is JSONObject -> v
                is String -> if (v.trim().startsWith("{")) JSONObject(v) else null
                else -> null
            }
        } catch (_: Throwable) {
            null
        }
    }
}
