package com.opensesame.companion.core

import org.json.JSONObject
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.security.MessageDigest
import java.security.SecureRandom
import java.util.Base64
import java.util.UUID
import javax.crypto.Mac
import javax.crypto.spec.SecretKeySpec

/**
 * Wire-compatible BLE GATT UUIDs and HMAC-SHA256 Challenge-Response protocol
 * matching macOS SuoCore and Windows SesameCore byte-for-byte.
 */
object SuoGattConstants {
    const val SERVICE_UUID_STRING = "53554F4B-0001-4000-8000-00805F9B34FB"
    const val CHALLENGE_CHAR_UUID_STRING = "53554F4B-0002-4000-8000-00805F9B34FB"
    const val RESPONSE_CHAR_UUID_STRING = "53554F4B-0003-4000-8000-00805F9B34FB"
    const val STATUS_CHAR_UUID_STRING = "53554F4B-0004-4000-8000-00805F9B34FB"
    const val CCCD_UUID_STRING = "00002902-0000-1000-8000-00805F9B34FB"

    val SERVICE_UUID: UUID = UUID.fromString(SERVICE_UUID_STRING)
    val CHALLENGE_CHAR_UUID: UUID = UUID.fromString(CHALLENGE_CHAR_UUID_STRING)
    val RESPONSE_CHAR_UUID: UUID = UUID.fromString(RESPONSE_CHAR_UUID_STRING)
    val STATUS_CHAR_UUID: UUID = UUID.fromString(STATUS_CHAR_UUID_STRING)
    val CCCD_UUID: UUID = UUID.fromString(CCCD_UUID_STRING)

    const val PROTOCOL_VERSION: Byte = 1
}

data class QrPairingPayload(
    val version: Int,
    val macId: String,
    val macName: String,
    val serviceUuid: String,
    val secretBase64: String,
    val expiresAtSeconds: Double
) {
    fun secretBytes(): ByteArray? = try {
        val raw = Base64.getDecoder().decode(secretBase64)
        if (raw.size == 32) raw else null
    } catch (_: Exception) {
        null
    }

    fun isExpired(nowEpochSeconds: Double = System.currentTimeMillis() / 1000.0): Boolean {
        return nowEpochSeconds > expiresAtSeconds
    }

    companion object {
        fun decode(qrText: String): QrPairingPayload? {
            return try {
                val obj = JSONObject(qrText)
                val v = obj.optInt("v", -1)
                if (v != SuoGattConstants.PROTOCOL_VERSION.toInt()) return null
                val macId = obj.optString("macId", "").trim()
                val macName = obj.optString("macName", "").trim()
                val serviceUuid = obj.optString("serviceUUID", SuoGattConstants.SERVICE_UUID_STRING).trim()
                val secretB64 = obj.optString("secretBase64", "").trim()
                val expiresAt = obj.optDouble("expiresAt", 0.0)
                if (macId.isEmpty() || secretB64.isEmpty()) return null
                val payload = QrPairingPayload(
                    version = v,
                    macId = macId,
                    macName = macName.ifEmpty { "电脑" },
                    serviceUuid = serviceUuid.ifEmpty { SuoGattConstants.SERVICE_UUID_STRING },
                    secretBase64 = secretB64,
                    expiresAtSeconds = expiresAt
                )
                if (payload.secretBytes() == null) null else payload
            } catch (_: Exception) {
                null
            }
        }
    }
}

object ChallengeFlags {
    const val SCREEN_LOCKED: Int = 1 shl 0
    const val HIGH_FREQUENCY_MODE: Int = 1 shl 1
    const val PAIRING_HANDSHAKE: Int = 1 shl 2
}

object ResponseFlags {
    const val HEARTBEAT: Int = 1 shl 0
    const val BIOMETRIC_UNLOCK_APPROVED: Int = 1 shl 1
    const val REMOTE_LOCK_REQUESTED: Int = 1 shl 2
    const val PAIRING_CONFIRM: Int = 1 shl 3
    const val MOTION_KNOWN: Int = 1 shl 4
    const val DEVICE_STATIONARY: Int = 1 shl 5
}

data class ChallengePacket(
    val version: Byte,
    val flags: Int,
    val sequence: Long,
    val nonce: ByteArray
) {
    fun encode(): ByteArray {
        val buf = ByteBuffer.allocate(BYTE_LENGTH).order(ByteOrder.BIG_ENDIAN)
        buf.put(version)
        buf.put(flags.toByte())
        buf.putInt((sequence and 0xFFFFFFFFL).toInt())
        buf.put(nonce, 0, 16)
        return buf.array()
    }

    val isScreenLocked: Boolean get() = (flags and ChallengeFlags.SCREEN_LOCKED) != 0
    val isHighFrequency: Boolean get() = (flags and ChallengeFlags.HIGH_FREQUENCY_MODE) != 0

    override fun equals(other: Any?): Boolean {
        if (this === other) return true
        if (other !is ChallengePacket) return false
        return version == other.version &&
            flags == other.flags &&
            sequence == other.sequence &&
            nonce.contentEquals(other.nonce)
    }

    override fun hashCode(): Int {
        var result = version.toInt()
        result = 31 * result + flags
        result = 31 * result + sequence.hashCode()
        result = 31 * result + nonce.contentHashCode()
        return result
    }

    companion object {
        const val BYTE_LENGTH = 22

        fun decode(data: ByteArray): ChallengePacket? {
            if (data.size != BYTE_LENGTH) return null
            if (data[0] != SuoGattConstants.PROTOCOL_VERSION) return null
            val flags = data[1].toInt() and 0xFF
            val seq = ByteBuffer.wrap(data, 2, 4).order(ByteOrder.BIG_ENDIAN).int.toLong() and 0xFFFFFFFFL
            val nonce = data.copyOfRange(6, 22)
            return ChallengePacket(data[0], flags, seq, nonce)
        }
    }
}

data class VerifiedResponse(
    val flags: Int,
    val rssi: Int,
    val sequence: Long,
    val nonce: ByteArray,
    val phoneName: String
)

object SuoCryptoAuth {
    private val secureRandom = SecureRandom()

    fun randomBytes(count: Int): ByteArray {
        val out = ByteArray(count)
        secureRandom.nextBytes(out)
        return out
    }

    fun isValidRssi(rssi: Int): Boolean {
        return rssi != 127 && rssi >= -115 && rssi <= 20
    }

    /**
     * BLE ATT Write Without Response cannot fragment payloads larger than (MTU - 3).
     * Fall back to Write With Response (ATT Prepared/Long Write) whenever negotiated MTU is too small.
     */
    fun shouldUseWriteWithoutResponse(
        supportsNoResponse: Boolean,
        negotiatedMtu: Int,
        payloadSize: Int
    ): Boolean {
        if (!supportsNoResponse) return false
        val maxSinglePacket = (negotiatedMtu - 3).coerceAtLeast(20)
        return payloadSize <= maxSinglePacket
    }

    /**
     * Asymmetric upper-envelope aggregator for 3-4 rapid BLE readRemoteRssi() bursts across
     * frequency-hopped channels. Rejects deep destructive multipath nulls (-15..-25 dB) as well
     * as isolated positive outliers.
     */
    fun aggregateRssiBurst(samples: List<Int>): Int? {
        val valid = samples.filter { isValidRssi(it) }.sorted()
        if (valid.isEmpty()) return null
        return when (valid.size) {
            1 -> valid[0]
            2 -> valid[1]
            3 -> if (valid[2] - valid[1] > 8) valid[1] else Math.round((valid[1] + valid[2]) / 2.0f)
            else -> valid[valid.size - 2]
        }
    }

    /** Truncates a UTF-8 phone display name cleanly on character boundaries to <= 32 UTF-8 bytes. */
    fun utf8NameBytesBounded(name: String, maxBytes: Int = 32): ByteArray {
        val sb = StringBuilder()
        var total = 0
        var i = 0
        while (i < name.length) {
            val cp = name.codePointAt(i)
            val charStr = String(Character.toChars(cp))
            val len = charStr.toByteArray(Charsets.UTF_8).size
            if (total + len > maxBytes) break
            sb.append(charStr)
            total += len
            i += Character.charCount(cp)
        }
        return sb.toString().toByteArray(Charsets.UTF_8)
    }

    fun signResponse(
        challenge: ChallengePacket,
        rssi: Int,
        flags: Int,
        phoneName: String,
        macId: String,
        secret: ByteArray
    ): ByteArray {
        require(secret.size == 32) { "Shared secret must be 32 bytes" }
        val clampedRssi = rssi.coerceIn(-120, 20).toByte()
        val nameBytes = utf8NameBytesBounded(phoneName, 32)

        val bodyLen = 24 + nameBytes.size
        val bodyBuf = ByteBuffer.allocate(bodyLen).order(ByteOrder.BIG_ENDIAN)
        bodyBuf.put(SuoGattConstants.PROTOCOL_VERSION)
        bodyBuf.put(flags.toByte())
        bodyBuf.put(clampedRssi)
        bodyBuf.putInt((challenge.sequence and 0xFFFFFFFFL).toInt())
        bodyBuf.put(challenge.nonce, 0, 16)
        bodyBuf.put(nameBytes.size.toByte())
        bodyBuf.put(nameBytes)
        val body = bodyBuf.array()

        val macIdBytes = macId.toByteArray(Charsets.UTF_8)
        val mac = Mac.getInstance("HmacSHA256")
        mac.init(SecretKeySpec(secret, "HmacSHA256"))
        mac.update(body)
        mac.update(macIdBytes)
        val tag = mac.doFinal()

        return ByteArray(bodyLen + 32).also { out ->
            System.arraycopy(body, 0, out, 0, bodyLen)
            System.arraycopy(tag, 0, out, bodyLen, 32)
        }
    }

    fun verifyResponse(
        packet: ByteArray,
        validChallenges: List<ChallengePacket>,
        macId: String,
        secret: ByteArray
    ): VerifiedResponse? {
        if (packet.size < 56 || secret.size != 32) return null
        if (packet[0] != SuoGattConstants.PROTOCOL_VERSION) return null
        val nameLen = packet[23].toInt() and 0xFF
        val bodyEnd = 24 + nameLen
        if (packet.size != bodyEnd + 32) return null

        val body = packet.copyOfRange(0, bodyEnd)
        val receivedTag = packet.copyOfRange(bodyEnd, bodyEnd + 32)

        val mac = Mac.getInstance("HmacSHA256")
        mac.init(SecretKeySpec(secret, "HmacSHA256"))
        mac.update(body)
        mac.update(macId.toByteArray(Charsets.UTF_8))
        val expectedTag = mac.doFinal()
        if (!MessageDigest.isEqual(receivedTag, expectedTag)) return null

        val seq = ByteBuffer.wrap(packet, 3, 4).order(ByteOrder.BIG_ENDIAN).int.toLong() and 0xFFFFFFFFL
        val nonce = packet.copyOfRange(7, 23)
        val matched = validChallenges.any { it.sequence == seq && it.nonce.contentEquals(nonce) }
        if (!matched) return null

        val flags = packet[1].toInt() and 0xFF
        val rssi = packet[2].toInt() // signed byte -128..127
        val phoneName = String(packet, 24, nameLen, Charsets.UTF_8)
        return VerifiedResponse(flags, rssi, seq, nonce, phoneName)
    }
}

data class DecodedStatusPayload(
    val isScreenLocked: Boolean,
    val remoteMacId: String?
)

object StatusPayload {
    fun encode(isScreenLocked: Boolean, macId: String): ByteArray {
        val idBytes = macId.toByteArray(Charsets.UTF_8)
        return ByteArray(1 + idBytes.size).also { out ->
            out[0] = if (isScreenLocked) 0x01 else 0x00
            System.arraycopy(idBytes, 0, out, 1, idBytes.size)
        }
    }

    fun decode(data: ByteArray): DecodedStatusPayload? {
        if (data.isEmpty()) return null
        val locked = data[0] == 0x01.toByte()
        if (data.size == 1) return DecodedStatusPayload(locked, null)
        val id = String(data, 1, data.size - 1, Charsets.UTF_8).trim()
        return DecodedStatusPayload(locked, id.ifEmpty { null })
    }
}
