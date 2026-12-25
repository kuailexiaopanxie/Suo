package com.opensesame.companion.ui

import android.annotation.SuppressLint
import android.util.Size
import android.view.MotionEvent
import androidx.camera.core.Camera
import androidx.camera.core.CameraSelector
import androidx.camera.core.FocusMeteringAction
import androidx.camera.core.ImageAnalysis
import androidx.camera.core.ImageProxy
import androidx.camera.core.Preview
import androidx.camera.core.SurfaceOrientedMeteringPointFactory
import androidx.camera.core.resolutionselector.AspectRatioStrategy
import androidx.camera.core.resolutionselector.ResolutionSelector
import androidx.camera.core.resolutionselector.ResolutionStrategy
import androidx.camera.lifecycle.ProcessCameraProvider
import androidx.camera.view.PreviewView
import androidx.compose.foundation.BorderStroke
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.Button
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableFloatStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.compose.ui.viewinterop.AndroidView
import androidx.core.content.ContextCompat
import androidx.lifecycle.compose.LocalLifecycleOwner
import com.opensesame.companion.core.QrLumaDecoder
import kotlinx.coroutines.delay
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean

/**
 * 100% offline CameraX + ZXing QR Code scanner (zero Google Play Services dependency).
 * Hardened for Xiaomi (MIUI/HyperOS), Huawei, OPPO, vivo, Samsung, and Pixel:
 * - Properly strips Camera2 YUV_420_888 rowStride hardware padding
 * - Requests HD 1280x720+ ImageAnalysis resolution for dense 230B JSON QR codes
 * - Center continuous autofocus + tap-to-focus + mild 1.4x default zoom for large-sensor phones
 * - Multi-pass Hybrid + GlobalHistogram + inverted binarization for backlit laptop screens
 */
@SuppressLint("ClickableViewAccessibility")
@Composable
fun QrScannerScreen(
    onQrScanned: (String) -> Unit,
    onClose: () -> Unit
) {
    val context = LocalContext.current
    val lifecycleOwner = LocalLifecycleOwner.current
    val scannedOnce = remember { AtomicBoolean(false) }
    val executor = remember { Executors.newSingleThreadExecutor() }

    var cameraRef by remember { mutableStateOf<Camera?>(null) }
    var providerRef by remember { mutableStateOf<ProcessCameraProvider?>(null) }
    var cameraError by remember { mutableStateOf<String?>(null) }
    var zoomRatio by remember { mutableFloatStateOf(1.4f) }
    var maxZoom by remember { mutableFloatStateOf(2.0f) }

    DisposableEffect(Unit) {
        onDispose {
            try {
                providerRef?.unbindAll()
            } catch (_: Exception) {
            }
            executor.shutdown()
        }
    }

    // Periodic gentle center autofocus so Xiaomi/large-sensor cameras re-lock cleanly onto laptop screens
    LaunchedEffect(cameraRef) {
        val cam = cameraRef ?: return@LaunchedEffect
        val factory = SurfaceOrientedMeteringPointFactory(1f, 1f)
        while (true) {
            try {
                val center = factory.createPoint(0.5f, 0.5f)
                val action = FocusMeteringAction.Builder(center, FocusMeteringAction.FLAG_AF or FocusMeteringAction.FLAG_AE)
                    .setAutoCancelDuration(3, TimeUnit.SECONDS)
                    .build()
                cam.cameraControl.startFocusAndMetering(action)
            } catch (_: Exception) {
            }
            delay(3200L)
        }
    }

    Box(
        modifier = Modifier
            .fillMaxSize()
            .background(Color.Black)
    ) {
        AndroidView(
            modifier = Modifier.fillMaxSize(),
            factory = { ctx ->
                val previewView = PreviewView(ctx).apply {
                    scaleType = PreviewView.ScaleType.FILL_CENTER
                }

                previewView.setOnTouchListener { _, event ->
                    if (event.action == MotionEvent.ACTION_UP) {
                        val cam = cameraRef
                        if (cam != null) {
                            try {
                                val pt = previewView.meteringPointFactory.createPoint(event.x, event.y)
                                val action = FocusMeteringAction.Builder(pt, FocusMeteringAction.FLAG_AF or FocusMeteringAction.FLAG_AE)
                                    .setAutoCancelDuration(3, TimeUnit.SECONDS)
                                    .build()
                                cam.cameraControl.startFocusAndMetering(action)
                            } catch (_: Exception) {
                            }
                        }
                    }
                    true
                }

                val future = ProcessCameraProvider.getInstance(ctx)
                future.addListener({
                    try {
                        val cameraProvider = future.get()
                        providerRef = cameraProvider

                        val resolutionSelector = ResolutionSelector.Builder()
                            .setAspectRatioStrategy(AspectRatioStrategy.RATIO_16_9_FALLBACK_AUTO_STRATEGY)
                            .setResolutionStrategy(
                                ResolutionStrategy(
                                    Size(1280, 720),
                                    ResolutionStrategy.FALLBACK_RULE_CLOSEST_HIGHER_THEN_LOWER
                                )
                            )
                            .build()

                        val preview = Preview.Builder()
                            .setResolutionSelector(resolutionSelector)
                            .build()
                            .also { it.surfaceProvider = previewView.surfaceProvider }

                        val analysis = ImageAnalysis.Builder()
                            .setResolutionSelector(resolutionSelector)
                            .setBackpressureStrategy(ImageAnalysis.STRATEGY_KEEP_ONLY_LATEST)
                            .build()
                            .also { imageAnalysis ->
                                imageAnalysis.setAnalyzer(executor, ZxingQrAnalyzer { code ->
                                    if (scannedOnce.compareAndSet(false, true)) {
                                        ContextCompat.getMainExecutor(ctx).execute {
                                            onQrScanned(code)
                                        }
                                    }
                                })
                            }

                        cameraProvider.unbindAll()
                        val camera = cameraProvider.bindToLifecycle(
                            lifecycleOwner,
                            CameraSelector.DEFAULT_BACK_CAMERA,
                            preview,
                            analysis
                        )
                        cameraRef = camera
                        cameraError = null

                        val zoomState = camera.cameraInfo.zoomState.value
                        val minZ = zoomState?.minZoomRatio ?: 1.0f
                        val maxZ = zoomState?.maxZoomRatio ?: 1.0f
                        maxZoom = maxZ
                        val initialZoom = if (maxZ >= 1.5f) 1.4f.coerceIn(minZ, maxZ) else minZ
                        zoomRatio = initialZoom
                        camera.cameraControl.setZoomRatio(initialZoom)
                    } catch (ex: Exception) {
                        cameraError = "相机启动失败：${ex.localizedMessage ?: "请检查相机权限"}"
                    }
                }, ContextCompat.getMainExecutor(ctx))
                previewView
            }
        )

        // Minimal viewfinder frame
        Column(
            modifier = Modifier.align(Alignment.Center),
            horizontalAlignment = Alignment.CenterHorizontally
        ) {
            Box(
                modifier = Modifier
                    .size(244.dp)
                    .border(BorderStroke(2.dp, Color.White.copy(alpha = 0.88f)), RoundedCornerShape(16.dp))
            )
            Spacer(modifier = Modifier.height(16.dp))
            Text(
                text = cameraError ?: "对准电脑端配对二维码（轻触画面可重新对焦）",
                color = if (cameraError != null) Color(0xFFFFB4A2) else Color.White,
                fontSize = 13.5.sp,
                fontWeight = FontWeight.Medium,
                modifier = Modifier
                    .background(Color.Black.copy(alpha = 0.60f), RoundedCornerShape(8.dp))
                    .padding(horizontal = 14.dp, vertical = 7.dp)
            )
        }

        // Bottom controls: zoom selector (great for Xiaomi close-range focusing) + cancel
        Column(
            modifier = Modifier
                .align(Alignment.BottomCenter)
                .padding(bottom = 40.dp),
            horizontalAlignment = Alignment.CenterHorizontally
        ) {
            if (maxZoom >= 1.5f) {
                Row(
                    horizontalArrangement = Arrangement.spacedBy(8.dp),
                    modifier = Modifier.padding(bottom = 14.dp)
                ) {
                    listOf(1.0f, 1.4f, 2.0f)
                        .filter { it <= maxZoom + 0.05f }
                        .forEach { targetZoom ->
                            val selected = kotlin.math.abs(zoomRatio - targetZoom) < 0.15f
                            Button(
                                onClick = {
                                    val clamped = targetZoom.coerceAtMost(maxZoom)
                                    zoomRatio = clamped
                                    cameraRef?.cameraControl?.setZoomRatio(clamped)
                                },
                                colors = ButtonDefaults.buttonColors(
                                    containerColor = if (selected) Color.White else Color.Black.copy(alpha = 0.55f),
                                    contentColor = if (selected) Color.Black else Color.White
                                ),
                                shape = RoundedCornerShape(20.dp)
                            ) {
                                val label = if (targetZoom == 1.0f) "1x" else if (targetZoom == 2.0f) "2x" else "1.4x"
                                Text(label, fontSize = 12.5.sp, fontWeight = FontWeight.Medium)
                            }
                        }
                }
            }

            Button(
                onClick = onClose,
                colors = ButtonDefaults.buttonColors(
                    containerColor = Color.Black.copy(alpha = 0.65f),
                    contentColor = Color.White
                ),
                shape = RoundedCornerShape(10.dp)
            ) {
                Text("取消扫码", fontSize = 14.sp)
            }
        }
    }
}

private class ZxingQrAnalyzer(
    private val onDecoded: (String) -> Unit
) : ImageAnalysis.Analyzer {
    private val reader = QrLumaDecoder.createReader()

    override fun analyze(image: ImageProxy) {
        try {
            val plane = image.planes.firstOrNull() ?: return
            val buffer = plane.buffer
            buffer.rewind()
            val raw = ByteArray(buffer.remaining())
            buffer.get(raw)

            val tightLuma = QrLumaDecoder.extractTightLuma(
                yBytes = raw,
                width = image.width,
                height = image.height,
                rowStride = plane.rowStride,
                pixelStride = plane.pixelStride
            )

            val decoded = QrLumaDecoder.decodeQrFromTightLuma(
                luma = tightLuma,
                width = image.width,
                height = image.height,
                reader = reader
            )
            if (!decoded.isNullOrBlank()) {
                onDecoded(decoded)
            }
        } catch (_: Exception) {
            // Normal when frame has no QR code
        } finally {
            image.close()
        }
    }
}
