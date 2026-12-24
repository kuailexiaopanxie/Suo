package com.opensesame.companion.core

import org.json.JSONObject
import java.net.URI

object AppUpdateConstants {
    const val MANIFEST_URL = "https://github.com/kuailexiaopanxie/Suo/releases/latest/download/update-manifest.json"
    const val RELEASES_PAGE_URL = "https://github.com/kuailexiaopanxie/Suo/releases"

    fun isTrustedDownloadUrl(url: String?): Boolean {
        if (url.isNullOrBlank()) return false
        return try {
            val uri = URI(url)
            if (!uri.scheme.equals("https", ignoreCase = true)) return false
            val host = uri.host?.lowercase() ?: return false
            host == "github.com" ||
                host.endsWith(".github.com") ||
                host == "githubusercontent.com" ||
                host.endsWith(".githubusercontent.com")
        } catch (_: Exception) {
            false
        }
    }

    fun isValidSha256Hex(hex: String?): Boolean {
        val trimmed = hex?.trim() ?: return false
        if (trimmed.length != 64) return false
        return trimmed.all { c -> c in '0'..'9' || c in 'a'..'f' || c in 'A'..'F' }
    }
}

data class SemanticVersion(
    val major: Int,
    val minor: Int,
    val patch: Int,
    val prerelease: String? = null
) : Comparable<SemanticVersion> {

    override fun compareTo(other: SemanticVersion): Int {
        if (major != other.major) return major.compareTo(other.major)
        if (minor != other.minor) return minor.compareTo(other.minor)
        if (patch != other.patch) return patch.compareTo(other.patch)
        return when {
            prerelease == null && other.prerelease == null -> 0
            prerelease == null -> 1
            other.prerelease == null -> -1
            else -> prerelease.compareTo(other.prerelease, ignoreCase = true)
        }
    }

    companion object {
        fun parse(raw: String?): SemanticVersion? {
            if (raw.isNullOrBlank()) return null
            var cleaned = raw.trim()
            if (cleaned.startsWith("v", ignoreCase = true)) {
                cleaned = cleaned.substring(1)
            }
            val plusIdx = cleaned.indexOf('+')
            if (plusIdx >= 0) cleaned = cleaned.substring(0, plusIdx)

            var pre: String? = null
            val dashIdx = cleaned.indexOf('-')
            if (dashIdx >= 0) {
                pre = cleaned.substring(dashIdx + 1).ifBlank { null }
                cleaned = cleaned.substring(0, dashIdx)
            }
            val parts = cleaned.split('.')
            if (parts.isEmpty() || parts.size > 3) return null
            val maj = parts[0].toIntOrNull() ?: return null
            val min = if (parts.size >= 2) (parts[1].toIntOrNull() ?: return null) else 0
            val pat = if (parts.size >= 3) (parts[2].toIntOrNull() ?: return null) else 0
            if (maj < 0 || min < 0 || pat < 0) return null
            return SemanticVersion(maj, min, pat, pre)
        }
    }
}

data class UpdateAssetInfo(
    val url: String,
    val sha256: String
) {
    val isTrustedAndValid: Boolean
        get() = AppUpdateConstants.isTrustedDownloadUrl(url) && AppUpdateConstants.isValidSha256Hex(sha256)
}

data class AppUpdateManifest(
    val version: String,
    val tag: String?,
    val publishedAt: String?,
    val notes: String?,
    val releaseUrl: String?,
    val androidApk: UpdateAssetInfo?
) {
    fun isNewerThan(currentVersion: String): Boolean {
        val remote = SemanticVersion.parse(version) ?: return false
        val local = SemanticVersion.parse(currentVersion) ?: return false
        return remote > local
    }

    companion object {
        fun decode(jsonText: String): AppUpdateManifest? {
            return try {
                val obj = JSONObject(jsonText)
                val version = obj.optString("version", "").trim()
                if (version.isEmpty()) return null
                val apkObj = obj.optJSONObject("android_apk")
                val apkAsset = if (apkObj != null) {
                    UpdateAssetInfo(
                        url = apkObj.optString("url", "").trim(),
                        sha256 = apkObj.optString("sha256", "").trim()
                    )
                } else null
                AppUpdateManifest(
                    version = version,
                    tag = obj.optString("tag", "").ifBlank { null },
                    publishedAt = obj.optString("publishedAt", "").ifBlank { null },
                    notes = obj.optString("notes", "").ifBlank { null },
                    releaseUrl = obj.optString("releaseUrl", "").ifBlank { null },
                    androidApk = apkAsset
                )
            } catch (_: Exception) {
                null
            }
        }
    }
}
