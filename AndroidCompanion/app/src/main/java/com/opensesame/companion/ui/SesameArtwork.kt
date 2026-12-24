package com.opensesame.companion.ui

import androidx.compose.foundation.Canvas
import androidx.compose.foundation.isSystemInDarkTheme
import androidx.compose.runtime.Composable
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.Path
import androidx.compose.ui.graphics.drawscope.Fill

data class SesamePalette(
    val canvasBg: Color,
    val surface: Color,
    val borderSubtle: Color,
    val divider: Color,
    val textPrimary: Color,
    val textSecondary: Color,
    val textMuted: Color,
    val softButtonFill: Color,
    val green: Color,
    val orange: Color,
    val red: Color,
    val greenTint: Color,
    val orangeTint: Color
)

@Composable
fun rememberSesamePalette(): SesamePalette {
    val dark = isSystemInDarkTheme()
    return if (dark) {
        SesamePalette(
            canvasBg = Color(0xFF1C1C1E),
            surface = Color(0xFF262629),
            borderSubtle = Color(0xFF38383C),
            divider = Color(0xFF323236),
            textPrimary = Color(0xFFF5F5F7),
            textSecondary = Color(0xFFA1A1A6),
            textMuted = Color(0xFF8E8E93),
            softButtonFill = Color(0xFF333337),
            green = Color(0xFF30D158),
            orange = Color(0xFFFF9F0A),
            red = Color(0xFFFF453A),
            greenTint = Color(0x1E30D158),
            orangeTint = Color(0x24FF9F0A)
        )
    } else {
        SesamePalette(
            canvasBg = Color(0xFFF5F5F7),
            surface = Color(0xFFFFFFFF),
            borderSubtle = Color(0xFFE5E5E6),
            divider = Color(0xFFEBEBED),
            textPrimary = Color(0xFF1D1D1F),
            textSecondary = Color(0xFF6E6E73),
            textMuted = Color(0xFF86868B),
            softButtonFill = Color(0xFFF0F0F3),
            green = Color(0xFF28A759),
            orange = Color(0xFFE17A1E),
            red = Color(0xFFD9383A),
            greenTint = Color(0x1428A759),
            orangeTint = Color(0x16E17A1E)
        )
    }
}

/** Monochrome Black Sesame seed vector matching macOS & iOS brand artwork. */
@Composable
fun SesameSeedLogo(
    inkColor: Color,
    highlightColor: Color,
    modifier: Modifier = Modifier
) {
    Canvas(modifier = modifier) {
        val w = size.width
        val h = size.height
        val body = Path().apply {
            moveTo(w * 0.24f, h * 0.72f)
            cubicTo(w * 0.14f, h * 0.57f, w * 0.24f, h * 0.37f, w * 0.44f, h * 0.24f)
            cubicTo(w * 0.63f, h * 0.13f, w * 0.83f, h * 0.08f, w * 0.90f, h * 0.16f)
            cubicTo(w * 0.98f, h * 0.24f, w * 0.91f, h * 0.46f, w * 0.78f, h * 0.65f)
            cubicTo(w * 0.63f, h * 0.88f, w * 0.34f, h * 0.90f, w * 0.24f, h * 0.72f)
            close()
        }
        drawPath(body, color = inkColor, style = Fill)

        val glint = Path().apply {
            moveTo(w * 0.32f, h * 0.56f)
            cubicTo(w * 0.31f, h * 0.47f, w * 0.41f, h * 0.35f, w * 0.60f, h * 0.24f)
            quadraticTo(w * 0.67f, h * 0.22f, w * 0.63f, h * 0.30f)
            cubicTo(w * 0.50f, h * 0.42f, w * 0.41f, h * 0.52f, w * 0.36f, h * 0.59f)
            close()
        }
        drawPath(glint, color = highlightColor, style = Fill)
    }
}
