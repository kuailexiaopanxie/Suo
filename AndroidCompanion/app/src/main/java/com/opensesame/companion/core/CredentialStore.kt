package com.opensesame.companion.core

import android.content.Context
import android.os.Build
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import org.json.JSONArray
import org.json.JSONObject
import java.security.KeyStore
import java.util.Base64
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec

data class PairedComputerCredential(
    val macId: String,
    val macName: String,
    val serviceUuid: String,
    val secretBase64: String,
    val deviceAddress: String? = null,
    val platformHint: String = "macOS"
) {
    fun secretBytes(): ByteArray? = try {
        val raw = Base64.getDecoder().decode(secretBase64)
        if (raw.size == 32) raw else null
    } catch (_: Exception) {
        null
    }

    fun toJson(): JSONObject = JSONObject().apply {
        put("macId", macId)
        put("macName", macName)
        put("serviceUuid", serviceUuid)
        put("secretBase64", secretBase64)
        if (!deviceAddress.isNullOrBlank()) put("deviceAddress", deviceAddress)
        put("platformHint", platformHint)
    }

    companion object {
        fun fromJson(obj: JSONObject): PairedComputerCredential? {
            val macId = obj.optString("macId", "").trim()
            val secret = obj.optString("secretBase64", "").trim()
            if (macId.isEmpty() || secret.isEmpty()) return null
            return PairedComputerCredential(
                macId = macId,
                macName = obj.optString("macName", "电脑").ifBlank { "电脑" },
                serviceUuid = obj.optString("serviceUuid", SuoGattConstants.SERVICE_UUID_STRING),
                secretBase64 = secret,
                deviceAddress = obj.optString("deviceAddress", "").ifBlank { null },
                platformHint = obj.optString("platformHint", "macOS").ifBlank { "macOS" }
            )
        }
    }
}

/**
 * Hardware-backed Android Keystore (AES-256-GCM) credential vault storing paired Mac & Windows
 * 32-byte HMAC shared secrets locally on device (never backed up, never leaves device).
 */
class CredentialStore(context: Context) {
    private val prefs = context.applicationContext.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)

    @Synchronized
    fun loadAll(): List<PairedComputerCredential> {
        val encryptedB64 = prefs.getString(KEY_PAIRED_ENC, null) ?: return emptyList()
        return try {
            val plain = decryptString(encryptedB64)
            val arr = JSONArray(plain)
            buildList {
                for (i in 0 until arr.length()) {
                    val item = PairedComputerCredential.fromJson(arr.getJSONObject(i))
                    if (item != null) add(item)
                }
            }
        } catch (_: Exception) {
            emptyList()
        }
    }

    @Synchronized
    fun upsert(credential: PairedComputerCredential): List<PairedComputerCredential> {
        val list = loadAll().toMutableList()
        val idx = list.indexOfFirst { it.macId == credential.macId }
        if (idx >= 0) {
            list[idx] = credential
        } else {
            list.add(credential)
        }
        saveAll(list)
        return list
    }

    @Synchronized
    fun delete(macId: String): List<PairedComputerCredential> {
        val list = loadAll().filterNot { it.macId == macId }
        saveAll(list)
        return list
    }

    @Synchronized
    private fun saveAll(list: List<PairedComputerCredential>) {
        val arr = JSONArray()
        list.forEach { arr.put(it.toJson()) }
        val encryptedB64 = encryptString(arr.toString())
        prefs.edit().putString(KEY_PAIRED_ENC, encryptedB64).apply()
    }

    fun getCustomDeviceName(): String {
        return prefs.getString(KEY_CUSTOM_PHONE_NAME, "")?.trim().orEmpty()
    }

    fun setCustomDeviceName(name: String) {
        prefs.edit().putString(KEY_CUSTOM_PHONE_NAME, name.trim()).apply()
    }

    fun resolveBroadcastPhoneName(): String {
        val custom = getCustomDeviceName()
        if (custom.isNotEmpty()) return custom
        return Build.MODEL?.trim().takeUnless { it.isNullOrEmpty() } ?: "Android"
    }

    private fun getOrCreateMasterKey(): SecretKey {
        val ks = KeyStore.getInstance(KEYSTORE_PROVIDER).apply { load(null) }
        val existing = ks.getKey(KEY_ALIAS, null) as? SecretKey
        if (existing != null) return existing

        val generator = KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES, KEYSTORE_PROVIDER)
        val spec = KeyGenParameterSpec.Builder(
            KEY_ALIAS,
            KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT
        )
            .setBlockModes(KeyProperties.BLOCK_MODE_GCM)
            .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
            .setKeySize(256)
            .build()
        generator.init(spec)
        return generator.generateKey()
    }

    private fun encryptString(plaintext: String): String {
        val cipher = Cipher.getInstance("AES/GCM/NoPadding")
        cipher.init(Cipher.ENCRYPT_MODE, getOrCreateMasterKey())
        val iv = cipher.iv
        val ciphertext = cipher.doFinal(plaintext.toByteArray(Charsets.UTF_8))
        val packed = ByteArray(1 + iv.size + ciphertext.size)
        packed[0] = iv.size.toByte()
        System.arraycopy(iv, 0, packed, 1, iv.size)
        System.arraycopy(ciphertext, 0, packed, 1 + iv.size, ciphertext.size)
        return Base64.getEncoder().encodeToString(packed)
    }

    private fun decryptString(encoded: String): String {
        val packed = Base64.getDecoder().decode(encoded)
        val ivLen = packed[0].toInt() and 0xFF
        val iv = packed.copyOfRange(1, 1 + ivLen)
        val ciphertext = packed.copyOfRange(1 + ivLen, packed.size)
        val cipher = Cipher.getInstance("AES/GCM/NoPadding")
        cipher.init(Cipher.DECRYPT_MODE, getOrCreateMasterKey(), GCMParameterSpec(128, iv))
        val plain = cipher.doFinal(ciphertext)
        return String(plain, Charsets.UTF_8)
    }

    companion object {
        private const val KEYSTORE_PROVIDER = "AndroidKeyStore"
        private const val KEY_ALIAS = "opensesame_companion_master_key_v1"
        private const val PREFS_NAME = "opensesame_companion_vault"
        private const val KEY_PAIRED_ENC = "paired_computers_v1_enc"
        private const val KEY_CUSTOM_PHONE_NAME = "custom_phone_name"
    }
}
