package com.opensesame.companion

import com.google.zxing.BarcodeFormat
import com.google.zxing.EncodeHintType
import com.google.zxing.qrcode.QRCodeWriter
import com.opensesame.companion.core.AppUpdateConstants
import com.opensesame.companion.core.AppUpdateManifest
import com.opensesame.companion.core.ChallengeFlags
import com.opensesame.companion.core.ChallengePacket
import com.opensesame.companion.core.QrLumaDecoder
import com.opensesame.companion.core.QrPairingPayload
import com.opensesame.companion.core.ResponseFlags
import com.opensesame.companion.core.SemanticVersion
import com.opensesame.companion.core.StatusPayload
import com.opensesame.companion.core.SuoCryptoAuth
import com.opensesame.companion.core.SuoGattConstants
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.util.Base64

class SuoProtocolTest {
    @Test
    fun qrPayload_decodesAndValidatesExpiry() {
        val secret = SuoCryptoAuth.randomBytes(32)
        val b64 = Base64.getEncoder().encodeToString(secret)
        val json = """
            {
              "v": 1,
              "macId": "MAC-TEST-001",
              "macName": "MacBook Pro",
              "serviceUUID": "${SuoGattConstants.SERVICE_UUID_STRING}",
              "secretBase64": "$b64",
              "expiresAt": 1750000180.0
            }
        """.trimIndent()

        val payload = QrPairingPayload.decode(json)
        assertNotNull(payload)
        assertEquals("MAC-TEST-001", payload!!.macId)
        assertEquals("MacBook Pro", payload.macName)
        assertArrayEquals(secret, payload.secretBytes())
        assertFalse(payload.isExpired(1750000100.0))
        assertTrue(payload.isExpired(1750000200.0))
    }

    @Test
    fun challengeAndSignedResponse_roundTripAndAntiReplay() {
        val secret = SuoCryptoAuth.randomBytes(32)
        val wrongSecret = SuoCryptoAuth.randomBytes(32)
        val macId = "WIN-LAPTOP-42"
        val challenge = ChallengePacket(
            version = SuoGattConstants.PROTOCOL_VERSION,
            flags = ChallengeFlags.SCREEN_LOCKED or ChallengeFlags.HIGH_FREQUENCY_MODE,
            sequence = 42L,
            nonce = SuoCryptoAuth.randomBytes(16)
        )

        val encoded = challenge.encode()
        assertEquals(22, encoded.size)
        val decoded = ChallengePacket.decode(encoded)
        assertEquals(challenge, decoded)
        assertTrue(decoded!!.isScreenLocked)

        val signed = SuoCryptoAuth.signResponse(
            challenge = challenge,
            rssi = -56,
            flags = ResponseFlags.HEARTBEAT or ResponseFlags.BIOMETRIC_UNLOCK_APPROVED,
            phoneName = "小螃蟹的安卓手机超级长名字测试截断边界安全",
            macId = macId,
            secret = secret
        )

        val verified = SuoCryptoAuth.verifyResponse(signed, listOf(challenge), macId, secret)
        assertNotNull(verified)
        assertEquals(-56, verified!!.rssi)
        assertEquals(42L, verified.sequence)
        assertTrue((verified.flags and ResponseFlags.BIOMETRIC_UNLOCK_APPROVED) != 0)
        assertTrue(verified.phoneName.toByteArray(Charsets.UTF_8).size <= 32)
        assertTrue(verified.phoneName.startsWith("小螃蟹"))

        // Tamper RSSI -> must fail
        val tampered = signed.copyOf()
        tampered[2] = (-30).toByte()
        assertNull(SuoCryptoAuth.verifyResponse(tampered, listOf(challenge), macId, secret))

        // Wrong secret -> must fail
        assertNull(SuoCryptoAuth.verifyResponse(signed, listOf(challenge), macId, wrongSecret))

        // Replayed / expired challenge -> must fail
        val nextChallenge = challenge.copy(sequence = 43L)
        assertNull(SuoCryptoAuth.verifyResponse(signed, listOf(nextChallenge), macId, secret))
    }

    @Test
    fun updateManifest_parsesAndroidApkAndValidatesTrust() {
        assertTrue(SemanticVersion.parse("v1.0.3")!! > SemanticVersion.parse("1.0.2")!!)
        assertTrue(SemanticVersion.parse("1.1.0")!! > SemanticVersion.parse("1.1.0-beta.1")!!)

        val json = """
            {
              "version": "1.0.3",
              "tag": "v1.0.3",
              "notes": "新增 Android 伴侣端",
              "releaseUrl": "https://github.com/kuailexiaopanxie/Suo/releases/tag/v1.0.3",
              "android_apk": {
                "url": "https://github.com/kuailexiaopanxie/Suo/releases/download/v1.0.3/OpenSesame-Android.apk",
                "sha256": "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
              }
            }
        """.trimIndent()
        val manifest = AppUpdateManifest.decode(json)
        assertNotNull(manifest)
        assertTrue(manifest!!.isNewerThan("1.0.2"))
        assertFalse(manifest.isNewerThan("1.0.3"))
        assertTrue(manifest.androidApk!!.isTrustedAndValid)
        assertFalse(AppUpdateConstants.isTrustedDownloadUrl("http://github.com/a.apk"))
        assertFalse(AppUpdateConstants.isTrustedDownloadUrl("https://evil.example/a.apk"))
    }

    @Test
    fun qrLumaDecoder_decodesDensePairingQrWithXiaomiPaddedRowStride() {
        val secret = SuoCryptoAuth.randomBytes(32)
        val b64 = Base64.getEncoder().encodeToString(secret)
        val json = """{"expiresAt":1850000180.0,"macId":"E109B229-8354-4804-AE74-A936145DEB6D","macName":"小螃蟹的 MacBook Pro","secretBase64":"$b64","serviceUUID":"${SuoGattConstants.SERVICE_UUID_STRING}","v":1}"""

        val frameW = 640
        val frameH = 480
        val rowStride = 768 // Simulates Xiaomi/Qualcomm 128-byte aligned Y-plane padding!
        val qrSize = 320
        val matrix = QRCodeWriter().encode(
            json,
            BarcodeFormat.QR_CODE,
            qrSize,
            qrSize,
            mapOf(EncodeHintType.CHARACTER_SET to "UTF-8")
        )

        // Last row omits trailing stride padding (real Android Camera2 buffer size behavior)
        val rawY = ByteArray(rowStride * (frameH - 1) + frameW) { 0xE8.toByte() }
        // Fill stride padding columns with non-white garbage so unstripped decoding would fail
        for (row in 0 until frameH - 1) {
            for (col in frameW until rowStride) {
                rawY[row * rowStride + col] = ((row * 31 + col) and 0xFF).toByte()
            }
        }
        val offsetX = (frameW - qrSize) / 2
        val offsetY = (frameH - qrSize) / 2
        for (y in 0 until qrSize) {
            for (x in 0 until qrSize) {
                if (matrix.get(x, y)) {
                    rawY[(offsetY + y) * rowStride + (offsetX + x)] = 0x10.toByte()
                }
            }
        }

        val tight = QrLumaDecoder.extractTightLuma(rawY, frameW, frameH, rowStride, pixelStride = 1)
        assertEquals(frameW * frameH, tight.size)

        val decodedText = QrLumaDecoder.decodeQrFromTightLuma(tight, frameW, frameH)
        assertNotNull(decodedText)
        val parsed = QrPairingPayload.decode(decodedText!!)
        assertNotNull(parsed)
        assertEquals("E109B229-8354-4804-AE74-A936145DEB6D", parsed!!.macId)
        assertEquals("小螃蟹的 MacBook Pro", parsed.macName)
        assertArrayEquals(secret, parsed.secretBytes())
    }

    @Test
    fun statusPayload_encodesComputerIdAndSupportsLegacyOneByte() {
        val full = StatusPayload.encode(isScreenLocked = true, macId = "MAC-UUID-4455")
        val decodedFull = StatusPayload.decode(full)
        assertNotNull(decodedFull)
        assertTrue(decodedFull!!.isScreenLocked)
        assertEquals("MAC-UUID-4455", decodedFull.remoteMacId)

        val legacy = StatusPayload.decode(byteArrayOf(0x00))
        assertNotNull(legacy)
        assertFalse(legacy!!.isScreenLocked)
        assertNull(legacy.remoteMacId)
    }

    @Test
    fun rssiBurstAggregator_rejectsMultipathNullsAndFreakOutliers() {
        assertEquals(-46, SuoCryptoAuth.aggregateRssiBurst(listOf(-64, -47, -46, -45)))
        assertEquals(-46, SuoCryptoAuth.aggregateRssiBurst(listOf(-68, -62, -46, -45)))
        assertEquals(-72, SuoCryptoAuth.aggregateRssiBurst(listOf(-75, -73, -72, -70)))
        assertEquals(-71, SuoCryptoAuth.aggregateRssiBurst(listOf(-73, -72, -71, -35)))
        assertEquals(-46, SuoCryptoAuth.aggregateRssiBurst(listOf(-64, -47, -46)))
        assertNull(SuoCryptoAuth.aggregateRssiBurst(listOf(127, -125)))
    }

    @Test
    fun writeTypeFallback_switchesToLongWriteWhenWindowsMtuTooSmall() {
        assertTrue(SuoCryptoAuth.shouldUseWriteWithoutResponse(supportsNoResponse = true, negotiatedMtu = 185, payloadSize = 66))
        assertFalse(SuoCryptoAuth.shouldUseWriteWithoutResponse(supportsNoResponse = true, negotiatedMtu = 23, payloadSize = 66))
        assertFalse(SuoCryptoAuth.shouldUseWriteWithoutResponse(supportsNoResponse = true, negotiatedMtu = 64, payloadSize = 66))
        assertTrue(SuoCryptoAuth.shouldUseWriteWithoutResponse(supportsNoResponse = true, negotiatedMtu = 69, payloadSize = 66))
        assertFalse(SuoCryptoAuth.shouldUseWriteWithoutResponse(supportsNoResponse = false, negotiatedMtu = 185, payloadSize = 66))
    }
}
