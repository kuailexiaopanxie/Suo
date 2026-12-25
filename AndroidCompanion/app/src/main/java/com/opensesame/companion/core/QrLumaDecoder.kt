package com.opensesame.companion.core

import com.google.zxing.BarcodeFormat
import com.google.zxing.BinaryBitmap
import com.google.zxing.DecodeHintType
import com.google.zxing.LuminanceSource
import com.google.zxing.MultiFormatReader
import com.google.zxing.PlanarYUVLuminanceSource
import com.google.zxing.common.GlobalHistogramBinarizer
import com.google.zxing.common.HybridBinarizer

/**
 * Pure-Kotlin YUV Y-plane stride stripper and multi-pass ZXing QR decoder.
 * Fixes Xiaomi/Qualcomm/MediaTek Camera2 YUV_420_888 frames where rowStride > width
 * and improves dense 230-byte JSON QR recognition on bright/glare laptop displays.
 */
object QrLumaDecoder {
    private val decodeHints: Map<DecodeHintType, Any> = mapOf(
        DecodeHintType.POSSIBLE_FORMATS to listOf(BarcodeFormat.QR_CODE),
        DecodeHintType.TRY_HARDER to true,
        DecodeHintType.CHARACTER_SET to "UTF-8",
        DecodeHintType.ALSO_INVERTED to true
    )

    /**
     * Converts a raw Camera2/CameraX Y-plane byte array (potentially padded with rowStride > width
     * or pixelStride > 1, and possibly omitting trailing padding on the final row) into a tightly
     * packed width * height luminance array.
     */
    fun extractTightLuma(
        yBytes: ByteArray,
        width: Int,
        height: Int,
        rowStride: Int,
        pixelStride: Int
    ): ByteArray {
        if (width <= 0 || height <= 0) return ByteArray(0)
        val expected = width * height
        if (pixelStride == 1 && rowStride == width && yBytes.size >= expected) {
            return if (yBytes.size == expected) yBytes else yBytes.copyOfRange(0, expected)
        }

        val out = ByteArray(expected)
        if (pixelStride == 1) {
            for (row in 0 until height) {
                val srcOffset = row * rowStride
                if (srcOffset >= yBytes.size) break
                val copyLen = minOf(width, yBytes.size - srcOffset)
                System.arraycopy(yBytes, srcOffset, out, row * width, copyLen)
            }
        } else {
            for (row in 0 until height) {
                val srcRowStart = row * rowStride
                val dstRowStart = row * width
                for (col in 0 until width) {
                    val idx = srcRowStart + col * pixelStride
                    if (idx >= yBytes.size) break
                    out[dstRowStart + col] = yBytes[idx]
                }
            }
        }
        return out
    }

    /**
     * Multi-pass QR decoding optimized for dense pairing QR codes displayed on laptop screens:
     * 1) Center crop (matches viewfinder) with HybridBinarizer
     * 2) Center crop with GlobalHistogramBinarizer (handles screen backlight & Moire)
     * 3) Full frame with HybridBinarizer
     * 4) Full frame with GlobalHistogramBinarizer
     * 5) Center crop inverted (dark-mode / inverted displays)
     */
    fun decodeQrFromTightLuma(
        luma: ByteArray,
        width: Int,
        height: Int,
        reader: MultiFormatReader = createReader()
    ): String? {
        if (width <= 0 || height <= 0 || luma.size < width * height) return null

        val cropW = (width * 0.76f).toInt().coerceIn(minOf(width, 120), width)
        val cropH = (height * 0.76f).toInt().coerceIn(minOf(height, 120), height)
        val cropLeft = (width - cropW) / 2
        val cropTop = (height - cropH) / 2

        val centerSource = PlanarYUVLuminanceSource(luma, width, height, cropLeft, cropTop, cropW, cropH, false)
        tryDecode(reader, centerSource, useGlobal = false)?.let { return it }
        tryDecode(reader, centerSource, useGlobal = true)?.let { return it }

        val fullSource = PlanarYUVLuminanceSource(luma, width, height, 0, 0, width, height, false)
        tryDecode(reader, fullSource, useGlobal = false)?.let { return it }
        tryDecode(reader, fullSource, useGlobal = true)?.let { return it }

        tryDecode(reader, centerSource.invert(), useGlobal = false)?.let { return it }
        return null
    }

    fun createReader(): MultiFormatReader = MultiFormatReader().apply {
        setHints(decodeHints)
    }

    private fun tryDecode(
        reader: MultiFormatReader,
        source: LuminanceSource,
        useGlobal: Boolean
    ): String? {
        return try {
            val binarizer = if (useGlobal) GlobalHistogramBinarizer(source) else HybridBinarizer(source)
            val result = reader.decodeWithState(BinaryBitmap(binarizer))
            result.text?.takeIf { it.isNotBlank() }
        } catch (_: Exception) {
            null
        } finally {
            reader.reset()
        }
    }
}
