package com.opensesame.companion.update

import android.content.Context
import android.content.Intent
import android.net.Uri
import android.provider.Settings
import androidx.core.content.FileProvider
import com.opensesame.companion.BuildConfig
import com.opensesame.companion.core.AppUpdateConstants
import com.opensesame.companion.core.AppUpdateManifest
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import java.io.File
import java.io.FileOutputStream
import java.net.HttpURLConnection
import java.net.URL
import java.security.MessageDigest
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale
import java.util.concurrent.atomic.AtomicBoolean

enum class AndroidUpdatePhase {
    IDLE,
    CHECKING,
    UP_TO_DATE,
    AVAILABLE,
    DOWNLOADING,
    VERIFYING,
    NEEDS_INSTALL_PERMISSION,
    FAILED
}

data class AndroidUpdateState(
    val phase: AndroidUpdatePhase = AndroidUpdatePhase.IDLE,
    val manifest: AppUpdateManifest? = null,
    val progress: Float = 0f,
    val message: String = "通过 GitHub Releases 安全校验 SHA-256 并一键升级",
    val downloadedApkPath: String? = null
)

/**
 * In-app Android APK updater powered by the shared GitHub Releases `update-manifest.json`.
 * Verifies HTTPS GitHub host allowlist + streaming SHA-256 hash before invoking PackageInstaller via FileProvider.
 */
class AndroidAppUpdater(context: Context) {
    private val appContext = context.applicationContext
    private val prefs = appContext.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate)
    private val busy = AtomicBoolean(false)

    val currentVersion: String = BuildConfig.VERSION_NAME

    private val _state = MutableStateFlow(AndroidUpdateState())
    val state: StateFlow<AndroidUpdateState> = _state.asStateFlow()

    fun scheduleStartupCheckIfNeeded() {
        val last = prefs.getLong(KEY_LAST_CHECK_MS, 0L)
        if (last > 0L && System.currentTimeMillis() - last < AUTO_CHECK_INTERVAL_MS) return
        scope.launch {
            delay(10_000L)
            checkForUpdates(userInitiated = false)
        }
    }

    fun checkForUpdates(userInitiated: Boolean) {
        if (!busy.compareAndSet(false, true)) return
        scope.launch {
            try {
                if (userInitiated) {
                    _state.value = AndroidUpdateState(
                        phase = AndroidUpdatePhase.CHECKING,
                        message = "正在检查 GitHub 最新版本..."
                    )
                }

                val manifest = withContext(Dispatchers.IO) { fetchLatestManifest() }
                prefs.edit().putLong(KEY_LAST_CHECK_MS, System.currentTimeMillis()).apply()

                if (manifest != null &&
                    manifest.isNewerThan(currentVersion) &&
                    manifest.androidApk?.isTrustedAndValid == true
                ) {
                    val note = manifest.notes?.trim().orEmpty()
                    val msg = if (note.isNotEmpty()) "发现新版本 v${manifest.version} · $note" else "发现新版本 v${manifest.version}"
                    _state.value = AndroidUpdateState(
                        phase = AndroidUpdatePhase.AVAILABLE,
                        manifest = manifest,
                        message = msg
                    )
                } else if (userInitiated) {
                    val timeStr = SimpleDateFormat("HH:mm", Locale.getDefault()).format(Date())
                    _state.value = AndroidUpdateState(
                        phase = AndroidUpdatePhase.UP_TO_DATE,
                        message = "已是最新版本（$timeStr 已检查）"
                    )
                }
            } catch (e: Exception) {
                if (userInitiated) {
                    _state.value = AndroidUpdateState(
                        phase = AndroidUpdatePhase.FAILED,
                        message = "检查更新失败：${friendlyError(e)}"
                    )
                }
            } finally {
                busy.set(false)
            }
        }
    }

    fun downloadAndInstall(activityContext: Context) {
        val current = _state.value
        val existingApk = current.downloadedApkPath?.let { File(it) }
        if (current.phase == AndroidUpdatePhase.NEEDS_INSTALL_PERMISSION && existingApk != null && existingApk.exists()) {
            launchInstallerOrAskPermission(activityContext, existingApk, current.manifest)
            return
        }

        val manifest = current.manifest
        val asset = manifest?.androidApk
        if (manifest == null || asset == null || !asset.isTrustedAndValid) {
            _state.value = AndroidUpdateState(
                phase = AndroidUpdatePhase.FAILED,
                message = "更新包信息无效或来源不受信任"
            )
            return
        }

        if (!busy.compareAndSet(false, true)) return
        scope.launch {
            try {
                val updatesDir = File(appContext.cacheDir, "updates").apply { mkdirs() }
                val apkFile = File(updatesDir, "OpenSesame-Android.apk")
                if (apkFile.exists()) apkFile.delete()

                _state.value = AndroidUpdateState(
                    phase = AndroidUpdatePhase.DOWNLOADING,
                    manifest = manifest,
                    progress = 0f,
                    message = "正在下载 v${manifest.version}（0%）..."
                )

                val actualSha256 = withContext(Dispatchers.IO) {
                    downloadAndHashApk(asset.url, apkFile) { pct ->
                        _state.value = AndroidUpdateState(
                            phase = AndroidUpdatePhase.DOWNLOADING,
                            manifest = manifest,
                            progress = pct,
                            message = "正在下载 v${manifest.version}（${(pct * 100).toInt()}%）..."
                        )
                    }
                }

                _state.value = AndroidUpdateState(
                    phase = AndroidUpdatePhase.VERIFYING,
                    manifest = manifest,
                    progress = 1f,
                    message = "正在校验 SHA-256..."
                )

                if (!actualSha256.equals(asset.sha256.trim(), ignoreCase = true)) {
                    apkFile.delete()
                    _state.value = AndroidUpdateState(
                        phase = AndroidUpdatePhase.FAILED,
                        manifest = manifest,
                        message = "安装包 SHA-256 校验失败，已拒绝安装"
                    )
                    return@launch
                }

                launchInstallerOrAskPermission(activityContext, apkFile, manifest)
            } catch (e: Exception) {
                _state.value = AndroidUpdateState(
                    phase = AndroidUpdatePhase.FAILED,
                    manifest = manifest,
                    message = "下载更新失败：${friendlyError(e)}"
                )
            } finally {
                busy.set(false)
            }
        }
    }

    fun openReleasesPage(context: Context) {
        val url = _state.value.manifest?.releaseUrl ?: AppUpdateConstants.RELEASES_PAGE_URL
        try {
            val intent = Intent(Intent.ACTION_VIEW, Uri.parse(url)).apply {
                addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
            }
            context.startActivity(intent)
        } catch (_: Exception) {
        }
    }

    private fun launchInstallerOrAskPermission(context: Context, apkFile: File, manifest: AppUpdateManifest?) {
        if (!context.packageManager.canRequestPackageInstalls()) {
            _state.value = AndroidUpdateState(
                phase = AndroidUpdatePhase.NEEDS_INSTALL_PERMISSION,
                manifest = manifest,
                progress = 1f,
                message = "请先在系统设置中允许「芝麻」安装应用，返回后再次点击即可安装",
                downloadedApkPath = apkFile.absolutePath
            )
            try {
                val settingsIntent = Intent(
                    Settings.ACTION_MANAGE_UNKNOWN_APP_SOURCES,
                    Uri.parse("package:${context.packageName}")
                ).apply { addFlags(Intent.FLAG_ACTIVITY_NEW_TASK) }
                context.startActivity(settingsIntent)
            } catch (_: Exception) {
            }
            return
        }

        val apkUri = FileProvider.getUriForFile(
            context,
            "${BuildConfig.APPLICATION_ID}.fileprovider",
            apkFile
        )
        val installIntent = Intent(Intent.ACTION_VIEW).apply {
            setDataAndType(apkUri, "application/vnd.android.package-archive")
            addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
        }
        context.startActivity(installIntent)
        _state.value = AndroidUpdateState(
            phase = AndroidUpdatePhase.AVAILABLE,
            manifest = manifest,
            progress = 1f,
            message = "已拉起系统安装器，请按提示完成升级",
            downloadedApkPath = apkFile.absolutePath
        )
    }

    private fun fetchLatestManifest(): AppUpdateManifest? {
        val conn = openFollowingRedirects(AppUpdateConstants.MANIFEST_URL, connectTimeoutMs = 15_000, readTimeoutMs = 15_000)
        try {
            val code = conn.responseCode
            if (code != HttpURLConnection.HTTP_OK) {
                throw IllegalStateException("HTTP $code")
            }
            val text = conn.inputStream.bufferedReader(Charsets.UTF_8).use { it.readText() }
            return AppUpdateManifest.decode(text)
        } finally {
            conn.disconnect()
        }
    }

    private fun downloadAndHashApk(
        urlString: String,
        target: File,
        onProgress: (Float) -> Unit
    ): String {
        val conn = openFollowingRedirects(urlString, connectTimeoutMs = 20_000, readTimeoutMs = 60_000)
        try {
            val code = conn.responseCode
            if (code != HttpURLConnection.HTTP_OK) {
                throw IllegalStateException("HTTP $code")
            }
            val total = conn.contentLengthLong
            val digest = MessageDigest.getInstance("SHA-256")
            var received = 0L
            var lastReported = -1f
            val buf = ByteArray(65_536)

            conn.inputStream.use { input ->
                FileOutputStream(target).use { output ->
                    while (true) {
                        val n = input.read(buf)
                        if (n <= 0) break
                        output.write(buf, 0, n)
                        digest.update(buf, 0, n)
                        received += n
                        if (total > 0L) {
                            val pct = (received.toFloat() / total.toFloat()).coerceIn(0f, 0.99f)
                            if (pct - lastReported >= 0.03f) {
                                lastReported = pct
                                onProgress(pct)
                            }
                        }
                    }
                }
            }
            onProgress(1f)
            return digest.digest().joinToString("") { "%02x".format(it) }
        } finally {
            conn.disconnect()
        }
    }

    private fun openFollowingRedirects(
        startUrl: String,
        connectTimeoutMs: Int,
        readTimeoutMs: Int
    ): HttpURLConnection {
        var currentUrl = startUrl
        repeat(6) {
            if (!AppUpdateConstants.isTrustedDownloadUrl(currentUrl)) {
                throw SecurityException("不受信任的更新地址")
            }
            val conn = (URL(currentUrl).openConnection() as HttpURLConnection).apply {
                instanceFollowRedirects = false
                connectTimeout = connectTimeoutMs
                readTimeout = readTimeoutMs
                setRequestProperty("User-Agent", "OpenSesame-Android/$currentVersion")
            }
            val code = conn.responseCode
            if (code in 301..308) {
                val loc = conn.getHeaderField("Location")
                conn.disconnect()
                if (loc.isNullOrBlank()) throw IllegalStateException("重定向缺少目标地址")
                currentUrl = URL(URL(currentUrl), loc).toString()
            } else {
                return conn
            }
        }
        throw IllegalStateException("重定向次数过多")
    }

    private fun friendlyError(e: Exception): String = when {
        e is SecurityException -> e.message ?: "来源不受信任"
        e.message?.contains("Unable to resolve host", ignoreCase = true) == true -> "无法连接 GitHub，请检查网络"
        e.message?.contains("timed out", ignoreCase = true) == true -> "连接 GitHub 超时，请稍后重试"
        else -> e.message ?: "网络异常"
    }

    companion object {
        private const val PREFS_NAME = "opensesame_android_updater"
        private const val KEY_LAST_CHECK_MS = "last_auto_check_ms"
        private const val AUTO_CHECK_INTERVAL_MS = 12L * 3600L * 1000L
    }
}
