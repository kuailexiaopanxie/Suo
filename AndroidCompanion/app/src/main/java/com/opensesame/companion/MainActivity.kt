package com.opensesame.companion

import android.Manifest
import android.annotation.SuppressLint
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.os.PowerManager
import android.provider.Settings
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.compose.setContent
import androidx.activity.enableEdgeToEdge
import androidx.activity.result.contract.ActivityResultContracts
import androidx.biometric.BiometricManager
import androidx.biometric.BiometricPrompt
import androidx.compose.foundation.BorderStroke
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.statusBarsPadding
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Button
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.LinearProgressIndicator
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.core.content.ContextCompat
import androidx.fragment.app.FragmentActivity
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleEventObserver
import androidx.lifecycle.compose.LocalLifecycleOwner
import com.opensesame.companion.ble.CompanionUiSnapshot
import com.opensesame.companion.ble.MultiComputerBleManager
import com.opensesame.companion.ble.SesameGuardService
import com.opensesame.companion.core.PairedComputerCredential
import com.opensesame.companion.ui.QrScannerScreen
import com.opensesame.companion.ui.SesamePalette
import com.opensesame.companion.ui.SesameSeedLogo
import com.opensesame.companion.ui.rememberSesamePalette
import com.opensesame.companion.update.AndroidAppUpdater
import com.opensesame.companion.update.AndroidUpdatePhase
import com.opensesame.companion.update.AndroidUpdateState

class MainActivity : FragmentActivity() {
    private lateinit var bleManager: MultiComputerBleManager
    private lateinit var updater: AndroidAppUpdater

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        enableEdgeToEdge()

        bleManager = MultiComputerBleManager.getInstance(this)
        updater = AndroidAppUpdater(this)
        bleManager.start()
        SesameGuardService.startIfPermitted(this)
        updater.scheduleStartupCheckIfNeeded()

        setContent {
            SesameCompanionRoot(
                activity = this,
                bleManager = bleManager,
                updater = updater
            )
        }
    }

    fun authenticateAndUnlock(computer: PairedComputerCredential, onFeedback: (String) -> Unit) {
        val authenticators = BiometricManager.Authenticators.BIOMETRIC_STRONG or
            BiometricManager.Authenticators.BIOMETRIC_WEAK or
            BiometricManager.Authenticators.DEVICE_CREDENTIAL

        val canAuth = BiometricManager.from(this).canAuthenticate(authenticators)
        if (canAuth != BiometricManager.BIOMETRIC_SUCCESS) {
            // Device has no screen lock enrolled; still allow explicit user tap unlock
            bleManager.sendBiometricUnlockApproved(computer.macId)
            return
        }

        val executor = ContextCompat.getMainExecutor(this)
        val prompt = BiometricPrompt(
            this,
            executor,
            object : BiometricPrompt.AuthenticationCallback() {
                override fun onAuthenticationSucceeded(result: BiometricPrompt.AuthenticationResult) {
                    bleManager.sendBiometricUnlockApproved(computer.macId)
                }

                override fun onAuthenticationError(errorCode: Int, errString: CharSequence) {
                    if (errorCode != BiometricPrompt.ERROR_NEGATIVE_BUTTON &&
                        errorCode != BiometricPrompt.ERROR_USER_CANCELED
                    ) {
                        onFeedback("身份验证未通过：$errString")
                    }
                }
            }
        )

        val info = BiometricPrompt.PromptInfo.Builder()
            .setTitle("芝麻开门")
            .setSubtitle("验证身份以安全解锁 ${computer.macName}")
            .setAllowedAuthenticators(authenticators)
            .build()

        prompt.authenticate(info)
    }
}

@Composable
private fun SesameCompanionRoot(
    activity: MainActivity,
    bleManager: MultiComputerBleManager,
    updater: AndroidAppUpdater
) {
    val palette = rememberSesamePalette()
    val state by bleManager.uiState.collectAsState()
    val updateState by updater.state.collectAsState()
    val context = LocalContext.current
    val lifecycleOwner = LocalLifecycleOwner.current

    var showScanner by remember { mutableStateOf(false) }
    var bannerMessage by remember { mutableStateOf<String?>(null) }
    var showUnpairDialogFor by remember { mutableStateOf<PairedComputerCredential?>(null) }
    var showRenameDialog by remember { mutableStateOf(false) }
    var batteryOptIgnored by remember { mutableStateOf(isIgnoringBatteryOptimizations(context)) }

    val blePermissionLauncher = rememberLauncherForActivityResult(
        ActivityResultContracts.RequestMultiplePermissions()
    ) {
        bleManager.refreshPermissionsAndBluetooth()
        SesameGuardService.startIfPermitted(context)
    }

    val cameraPermissionLauncher = rememberLauncherForActivityResult(
        ActivityResultContracts.RequestPermission()
    ) { granted ->
        if (granted) {
            showScanner = true
        } else {
            bannerMessage = "需要相机权限才能扫描电脑端二维码"
        }
    }

    // Request BLE + notification permissions cleanly on first launch
    LaunchedEffect(Unit) {
        val needed = buildList {
            addAll(MultiComputerBleManager.requiredBlePermissions())
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                add(Manifest.permission.POST_NOTIFICATIONS)
            }
        }.filter {
            ContextCompat.checkSelfPermission(context, it) != PackageManager.PERMISSION_GRANTED
        }
        if (needed.isNotEmpty()) {
            blePermissionLauncher.launch(needed.toTypedArray())
        }
    }

    // Refresh battery optimization & BLE permissions when returning from Android System Settings
    DisposableEffect(lifecycleOwner) {
        val observer = LifecycleEventObserver { _, event ->
            if (event == Lifecycle.Event.ON_RESUME) {
                batteryOptIgnored = isIgnoringBatteryOptimizations(context)
                bleManager.refreshPermissionsAndBluetooth()
                SesameGuardService.startIfPermitted(context)
            }
        }
        lifecycleOwner.lifecycle.addObserver(observer)
        onDispose { lifecycleOwner.lifecycle.removeObserver(observer) }
    }

    fun openQrScanner() {
        val camGranted = ContextCompat.checkSelfPermission(context, Manifest.permission.CAMERA) == PackageManager.PERMISSION_GRANTED
        if (camGranted) {
            showScanner = true
        } else {
            cameraPermissionLauncher.launch(Manifest.permission.CAMERA)
        }
    }

    if (showScanner) {
        QrScannerScreen(
            onQrScanned = { text ->
                showScanner = false
                val (_, msg) = bleManager.applyScannedQrCode(text)
                bannerMessage = msg
            },
            onClose = { showScanner = false }
        )
        return
    }

    Surface(
        modifier = Modifier.fillMaxSize(),
        color = palette.canvasBg
    ) {
        Column(
            modifier = Modifier
                .fillMaxSize()
                .statusBarsPadding()
                .verticalScroll(rememberScrollState())
                .padding(horizontal = 16.dp, vertical = 14.dp),
            verticalArrangement = Arrangement.spacedBy(12.dp)
        ) {
            // 1. Minimal Brand Header
            Row(
                modifier = Modifier.fillMaxWidth(),
                verticalAlignment = Alignment.CenterVertically
            ) {
                SesameSeedLogo(
                    inkColor = palette.textPrimary,
                    highlightColor = palette.canvasBg,
                    modifier = Modifier.size(26.dp)
                )
                Spacer(modifier = Modifier.width(8.dp))
                Column(modifier = Modifier.weight(1f)) {
                    Text(
                        text = "芝麻",
                        fontSize = 18.sp,
                        fontWeight = FontWeight.SemiBold,
                        color = palette.textPrimary
                    )
                    Text(
                        text = if (state.pairedComputers.isEmpty()) "跨平台加密近场钥匙" else "已守护 ${state.pairedComputers.size} 台电脑",
                        fontSize = 12.sp,
                        color = palette.textSecondary
                    )
                }

                if (state.pairedComputers.isNotEmpty()) {
                    SoftCompactButton(
                        text = "+ 添加电脑",
                        palette = palette,
                        onClick = { openQrScanner() }
                    )
                }
            }

            // Permission / Bluetooth warning strip when needed
            if (!state.hasBlePermissions || !state.bluetoothEnabled) {
                GroupedCard(palette = palette) {
                    Row(
                        modifier = Modifier
                            .fillMaxWidth()
                            .background(palette.orangeTint)
                            .padding(horizontal = 14.dp, vertical = 11.dp),
                        verticalAlignment = Alignment.CenterVertically
                    ) {
                        StatusDot(color = palette.orange)
                        Spacer(modifier = Modifier.width(8.dp))
                        Text(
                            text = if (!state.hasBlePermissions) "需要授予蓝牙权限以保持后台守护" else "手机蓝牙已关闭，请开启蓝牙",
                            fontSize = 12.5.sp,
                            color = palette.orange,
                            modifier = Modifier.weight(1f)
                        )
                        if (!state.hasBlePermissions) {
                            SoftCompactButton(
                                text = "授予权限",
                                palette = palette,
                                onClick = {
                                    blePermissionLauncher.launch(MultiComputerBleManager.requiredBlePermissions())
                                }
                            )
                        }
                    }
                }
            }

            // Optional transient feedback banner
            if (!bannerMessage.isNullOrBlank()) {
                GroupedCard(palette = palette) {
                    Row(
                        modifier = Modifier
                            .fillMaxWidth()
                            .padding(horizontal = 14.dp, vertical = 10.dp),
                        verticalAlignment = Alignment.CenterVertically
                    ) {
                        Text(
                            text = bannerMessage!!,
                            fontSize = 12.5.sp,
                            color = palette.textSecondary,
                            modifier = Modifier.weight(1f)
                        )
                        Text(
                            text = "知道了",
                            fontSize = 12.sp,
                            color = palette.textPrimary,
                            fontWeight = FontWeight.Medium,
                            modifier = Modifier
                                .clickable { bannerMessage = null }
                                .padding(horizontal = 6.dp, vertical = 2.dp)
                        )
                    }
                }
            }

            // 2. Multi-Computer Switcher (appears cleanly when 2+ computers are paired)
            if (state.pairedComputers.size >= 2) {
                Row(
                    modifier = Modifier
                        .fillMaxWidth()
                        .horizontalScroll(rememberScrollState()),
                    horizontalArrangement = Arrangement.spacedBy(8.dp)
                ) {
                    state.pairedComputers.forEach { comp ->
                        val active = comp.macId == state.selectedComputer?.macId
                        val connected = state.liveStates[comp.macId]?.isConnected == true
                        Row(
                            modifier = Modifier
                                .clip(RoundedCornerShape(10.dp))
                                .background(if (active) palette.surface else palette.softButtonFill)
                                .border(
                                    width = 1.dp,
                                    color = if (active) palette.borderSubtle else Color.Transparent,
                                    shape = RoundedCornerShape(10.dp)
                                )
                                .clickable { bleManager.selectComputer(comp.macId) }
                                .padding(horizontal = 12.dp, vertical = 8.dp),
                            verticalAlignment = Alignment.CenterVertically
                        ) {
                            StatusDot(color = if (connected) palette.green else palette.textMuted)
                            Spacer(modifier = Modifier.width(6.dp))
                            Text(
                                text = comp.macName,
                                fontSize = 13.sp,
                                fontWeight = if (active) FontWeight.SemiBold else FontWeight.Normal,
                                color = if (active) palette.textPrimary else palette.textSecondary
                            )
                        }
                    }
                }
            }

            // 3. Main Paired Computer Card OR Empty Pairing Card
            val selected = state.selectedComputer
            if (selected == null) {
                EmptyPairingCard(
                    palette = palette,
                    onScanClick = { openQrScanner() }
                )
            } else {
                PairedComputerCard(
                    computer = selected,
                    snapshot = state,
                    palette = palette,
                    onUnlockClick = {
                        activity.authenticateAndUnlock(selected) { msg -> bannerMessage = msg }
                    },
                    onLockClick = { bleManager.triggerRemoteLock(selected.macId) },
                    onReconnectClick = { bleManager.ensureConnectionsAndScan() },
                    onUnpairClick = { showUnpairDialogFor = selected }
                )
            }

            // 4. Device Settings, OEM Background Survival & In-App Updates Card
            GroupedCard(palette = palette) {
                Column {
                    // Phone display name
                    Row(
                        modifier = Modifier
                            .fillMaxWidth()
                            .clickable { showRenameDialog = true }
                            .padding(horizontal = 15.dp, vertical = 12.dp),
                        verticalAlignment = Alignment.CenterVertically
                    ) {
                        Column(modifier = Modifier.weight(1f)) {
                            Text("本机展示名称", fontSize = 13.5.sp, fontWeight = FontWeight.Medium, color = palette.textPrimary)
                            Text(
                                text = "显示在电脑端菜单栏与托盘中",
                                fontSize = 11.5.sp,
                                color = palette.textMuted
                            )
                        }
                        Text(
                            text = state.customPhoneName.ifBlank { state.defaultPhoneName },
                            fontSize = 13.sp,
                            color = palette.textSecondary
                        )
                        Spacer(modifier = Modifier.width(6.dp))
                        Text("修改", fontSize = 12.sp, color = palette.textPrimary, fontWeight = FontWeight.Medium)
                    }

                    HorizontalDivider(color = palette.divider, thickness = 0.8.dp)

                    // Background survival / battery optimization (crucial for Xiaomi/Huawei/OPPO/vivo!)
                    Row(
                        modifier = Modifier
                            .fillMaxWidth()
                            .padding(horizontal = 15.dp, vertical = 12.dp),
                        verticalAlignment = Alignment.CenterVertically
                    ) {
                        Column(modifier = Modifier.weight(1f)) {
                            Row(verticalAlignment = Alignment.CenterVertically) {
                                Text("后台防杀保活", fontSize = 13.5.sp, fontWeight = FontWeight.Medium, color = palette.textPrimary)
                                Spacer(modifier = Modifier.width(6.dp))
                                StatusDot(color = if (batteryOptIgnored) palette.green else palette.orange)
                            }
                            Text(
                                text = if (batteryOptIgnored) "已允许后台无限制运行，息屏不易断连" else "建议允许忽略电池优化，防止锁屏后被系统清理",
                                fontSize = 11.5.sp,
                                color = palette.textMuted
                            )
                        }
                        Spacer(modifier = Modifier.width(8.dp))
                        if (!batteryOptIgnored) {
                            SoftCompactButton(
                                text = "去开启",
                                palette = palette,
                                onClick = { requestIgnoreBatteryOptimizations(context) }
                            )
                        } else {
                            Text("已开启", fontSize = 12.sp, color = palette.green, fontWeight = FontWeight.Medium)
                        }
                    }

                    HorizontalDivider(color = palette.divider, thickness = 0.8.dp)

                    // In-app update row (shared update-manifest.json)
                    AndroidUpdateRow(
                        currentVersion = updater.currentVersion,
                        updateState = updateState,
                        palette = palette,
                        onCheck = { updater.checkForUpdates(userInitiated = true) },
                        onInstall = { updater.downloadAndInstall(activity) },
                        onOpenWeb = { updater.openReleasesPage(activity) }
                    )
                }
            }

            Spacer(modifier = Modifier.height(16.dp))
        }
    }

    // Unpair confirmation dialog
    showUnpairDialogFor?.let { target ->
        AlertDialog(
            onDismissRequest = { showUnpairDialogFor = null },
            title = { Text("解除认主？") },
            text = { Text("将移除「${target.macName}」的本地 32 字节加密密钥，后续需重新扫码认主。") },
            confirmButton = {
                TextButton(onClick = {
                    bleManager.unpairComputer(target.macId)
                    showUnpairDialogFor = null
                }) {
                    Text("解除认主", color = palette.red)
                }
            },
            dismissButton = {
                TextButton(onClick = { showUnpairDialogFor = null }) {
                    Text("取消")
                }
            }
        )
    }

    // Rename phone dialog
    if (showRenameDialog) {
        var draft by remember(showRenameDialog) { mutableStateOf(state.customPhoneName) }
        AlertDialog(
            onDismissRequest = { showRenameDialog = false },
            title = { Text("修改本机展示名称") },
            text = {
                OutlinedTextField(
                    value = draft,
                    onValueChange = { draft = it },
                    singleLine = true,
                    placeholder = { Text(state.defaultPhoneName) }
                )
            },
            confirmButton = {
                TextButton(onClick = {
                    bleManager.updateCustomPhoneName(draft)
                    showRenameDialog = false
                }) { Text("保存") }
            },
            dismissButton = {
                TextButton(onClick = { showRenameDialog = false }) { Text("取消") }
            }
        )
    }
}

@Composable
private fun EmptyPairingCard(
    palette: SesamePalette,
    onScanClick: () -> Unit
) {
    GroupedCard(palette = palette) {
        Column(
            modifier = Modifier
                .fillMaxWidth()
                .padding(horizontal = 20.dp, vertical = 26.dp),
            horizontalAlignment = Alignment.CenterHorizontally
        ) {
            SesameSeedLogo(
                inkColor = palette.textPrimary,
                highlightColor = palette.surface,
                modifier = Modifier.size(44.dp)
            )
            Spacer(modifier = Modifier.height(14.dp))
            Text(
                text = "尚未认主电脑",
                fontSize = 16.sp,
                fontWeight = FontWeight.SemiBold,
                color = palette.textPrimary
            )
            Spacer(modifier = Modifier.height(6.dp))
            Text(
                text = "在 Mac 或 Windows 端打开「芝麻开门」生成配对二维码，扫码即可建立 32 字节纯本地加密连接，无需登录云账号。",
                fontSize = 12.5.sp,
                color = palette.textSecondary,
                lineHeight = 18.sp
            )
            Spacer(modifier = Modifier.height(18.dp))
            Button(
                onClick = onScanClick,
                colors = ButtonDefaults.buttonColors(
                    containerColor = palette.textPrimary,
                    contentColor = palette.surface
                ),
                shape = RoundedCornerShape(8.dp),
                modifier = Modifier.fillMaxWidth()
            ) {
                Text("扫码认主电脑", fontSize = 14.sp, fontWeight = FontWeight.Medium)
            }
        }
    }
}

@Composable
private fun PairedComputerCard(
    computer: PairedComputerCredential,
    snapshot: CompanionUiSnapshot,
    palette: SesamePalette,
    onUnlockClick: () -> Unit,
    onLockClick: () -> Unit,
    onReconnectClick: () -> Unit,
    onUnpairClick: () -> Unit
) {
    val live = snapshot.liveStates[computer.macId] ?: snapshot.selectedLiveState
    GroupedCard(palette = palette) {
        Column(modifier = Modifier.padding(16.dp)) {
            Row(
                modifier = Modifier.fillMaxWidth(),
                verticalAlignment = Alignment.CenterVertically
            ) {
                Column(modifier = Modifier.weight(1f)) {
                    Row(verticalAlignment = Alignment.CenterVertically) {
                        Text(
                            text = computer.macName,
                            fontSize = 16.sp,
                            fontWeight = FontWeight.SemiBold,
                            color = palette.textPrimary,
                            maxLines = 1,
                            overflow = TextOverflow.Ellipsis
                        )
                        Spacer(modifier = Modifier.width(8.dp))
                        Text(
                            text = computer.platformHint,
                            fontSize = 11.sp,
                            color = palette.textSecondary,
                            modifier = Modifier
                                .background(palette.softButtonFill, RoundedCornerShape(4.dp))
                                .padding(horizontal = 6.dp, vertical = 2.dp)
                        )
                    }
                    Spacer(modifier = Modifier.height(4.dp))
                    Row(verticalAlignment = Alignment.CenterVertically) {
                        val hasLiveHeartbeat = live.isConnected && live.lastHeartbeatMs != null
                        StatusDot(color = if (hasLiveHeartbeat) palette.green else palette.orange)
                        Spacer(modifier = Modifier.width(6.dp))
                        Text(
                            text = when {
                                hasLiveHeartbeat && live.isLocked -> "已连接 · 电脑已锁屏"
                                hasLiveHeartbeat -> "已加密连接 · 守护中"
                                live.isConnected -> "已连接 · 正在核验身份"
                                else -> "等待靠近自动重连"
                            },
                            fontSize = 12.5.sp,
                            color = if (hasLiveHeartbeat) palette.green else palette.textSecondary
                        )
                    }
                }

                if (live.isConnected && live.lastRssi != null) {
                    Text(
                        text = "${live.lastRssi} dBm",
                        fontSize = 13.sp,
                        fontFamily = FontFamily.Monospace,
                        fontWeight = FontWeight.SemiBold,
                        color = palette.textPrimary
                    )
                }
            }

            Spacer(modifier = Modifier.height(10.dp))
            Text(
                text = live.statusMessage,
                fontSize = 12.sp,
                color = palette.textMuted
            )

            Spacer(modifier = Modifier.height(14.dp))
            Row(
                modifier = Modifier.fillMaxWidth(),
                horizontalArrangement = Arrangement.spacedBy(8.dp)
            ) {
                Button(
                    onClick = onUnlockClick,
                    enabled = live.isConnected,
                    colors = ButtonDefaults.buttonColors(
                        containerColor = palette.softButtonFill,
                        contentColor = palette.textPrimary,
                        disabledContainerColor = palette.softButtonFill.copy(alpha = 0.5f),
                        disabledContentColor = palette.textMuted
                    ),
                    shape = RoundedCornerShape(8.dp),
                    elevation = ButtonDefaults.buttonElevation(0.dp, 0.dp),
                    modifier = Modifier.weight(1f)
                ) {
                    Text("验证并芝麻开门", fontSize = 13.sp, fontWeight = FontWeight.Medium)
                }

                OutlinedButton(
                    onClick = onLockClick,
                    enabled = live.isConnected,
                    border = BorderStroke(1.dp, palette.borderSubtle),
                    shape = RoundedCornerShape(8.dp),
                    modifier = Modifier.weight(1f)
                ) {
                    Text("一键锁屏", fontSize = 13.sp, color = if (live.isConnected) palette.textPrimary else palette.textMuted)
                }
            }

            Spacer(modifier = Modifier.height(10.dp))
            HorizontalDivider(color = palette.divider, thickness = 0.8.dp)
            Spacer(modifier = Modifier.height(8.dp))

            Row(
                modifier = Modifier.fillMaxWidth(),
                horizontalArrangement = Arrangement.SpaceBetween,
                verticalAlignment = Alignment.CenterVertically
            ) {
                Text(
                    text = "手动重连",
                    fontSize = 12.sp,
                    color = palette.textSecondary,
                    modifier = Modifier
                        .clickable { onReconnectClick() }
                        .padding(vertical = 2.dp)
                )
                Text(
                    text = "解除认主",
                    fontSize = 12.sp,
                    color = palette.red,
                    modifier = Modifier
                        .clickable { onUnpairClick() }
                        .padding(vertical = 2.dp)
                )
            }
        }
    }
}

@Composable
private fun AndroidUpdateRow(
    currentVersion: String,
    updateState: AndroidUpdateState,
    palette: SesamePalette,
    onCheck: () -> Unit,
    onInstall: () -> Unit,
    onOpenWeb: () -> Unit
) {
    Column(
        modifier = Modifier
            .fillMaxWidth()
            .padding(horizontal = 15.dp, vertical = 12.dp)
    ) {
        Row(
            modifier = Modifier.fillMaxWidth(),
            verticalAlignment = Alignment.CenterVertically
        ) {
            Column(modifier = Modifier.weight(1f)) {
                Row(verticalAlignment = Alignment.CenterVertically) {
                    Text("软件版本与更新", fontSize = 13.5.sp, fontWeight = FontWeight.Medium, color = palette.textPrimary)
                    Spacer(modifier = Modifier.width(6.dp))
                    Text("v$currentVersion", fontSize = 11.5.sp, fontFamily = FontFamily.Monospace, color = palette.textMuted)
                }
                Spacer(modifier = Modifier.height(2.dp))
                Text(
                    text = updateState.message,
                    fontSize = 11.5.sp,
                    color = when (updateState.phase) {
                        AndroidUpdatePhase.AVAILABLE -> palette.green
                        AndroidUpdatePhase.FAILED, AndroidUpdatePhase.NEEDS_INSTALL_PERMISSION -> palette.orange
                        else -> palette.textMuted
                    },
                    maxLines = 2,
                    overflow = TextOverflow.Ellipsis
                )
            }

            Spacer(modifier = Modifier.width(8.dp))

            when (updateState.phase) {
                AndroidUpdatePhase.AVAILABLE -> SoftCompactButton("立即更新", palette, onInstall)
                AndroidUpdatePhase.NEEDS_INSTALL_PERMISSION -> SoftCompactButton("继续安装", palette, onInstall)
                AndroidUpdatePhase.DOWNLOADING, AndroidUpdatePhase.VERIFYING -> {
                    Text("更新中...", fontSize = 12.sp, color = palette.textMuted)
                }
                AndroidUpdatePhase.FAILED -> {
                    Row(horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                        SoftCompactButton("重试", palette, onCheck)
                        SoftCompactButton("网页", palette, onOpenWeb)
                    }
                }
                else -> SoftCompactButton(
                    text = if (updateState.phase == AndroidUpdatePhase.CHECKING) "检查中..." else "检查更新",
                    palette = palette,
                    enabled = updateState.phase != AndroidUpdatePhase.CHECKING,
                    onClick = onCheck
                )
            }
        }

        if (updateState.phase == AndroidUpdatePhase.DOWNLOADING) {
            Spacer(modifier = Modifier.height(8.dp))
            LinearProgressIndicator(
                progress = { updateState.progress },
                color = palette.green,
                trackColor = palette.softButtonFill,
                modifier = Modifier
                    .fillMaxWidth()
                    .height(4.dp)
                    .clip(RoundedCornerShape(2.dp))
            )
        }
    }
}

@Composable
private fun GroupedCard(
    palette: SesamePalette,
    content: @Composable () -> Unit
) {
    Box(
        modifier = Modifier
            .fillMaxWidth()
            .clip(RoundedCornerShape(12.dp))
            .background(palette.surface)
            .border(BorderStroke(1.dp, palette.borderSubtle), RoundedCornerShape(12.dp))
    ) {
        content()
    }
}

@Composable
private fun SoftCompactButton(
    text: String,
    palette: SesamePalette,
    onClick: () -> Unit,
    enabled: Boolean = true
) {
    Button(
        onClick = onClick,
        enabled = enabled,
        colors = ButtonDefaults.buttonColors(
            containerColor = palette.softButtonFill,
            contentColor = palette.textPrimary
        ),
        shape = RoundedCornerShape(7.dp),
        elevation = ButtonDefaults.buttonElevation(0.dp, 0.dp),
        contentPadding = PaddingValues(horizontal = 11.dp, vertical = 5.dp),
        modifier = Modifier.height(32.dp)
    ) {
        Text(text, fontSize = 12.sp, fontWeight = FontWeight.Medium)
    }
}

@Composable
private fun StatusDot(color: Color) {
    Box(
        modifier = Modifier
            .size(7.dp)
            .clip(CircleShape)
            .background(color)
    )
}

private fun isIgnoringBatteryOptimizations(context: Context): Boolean {
    val pm = context.getSystemService(Context.POWER_SERVICE) as? PowerManager ?: return true
    return pm.isIgnoringBatteryOptimizations(context.packageName)
}

@SuppressLint("BatteryLife")
private fun requestIgnoreBatteryOptimizations(context: Context) {
    try {
        val intent = Intent(
            Settings.ACTION_REQUEST_IGNORE_BATTERY_OPTIMIZATIONS,
            Uri.parse("package:${context.packageName}")
        ).apply { addFlags(Intent.FLAG_ACTIVITY_NEW_TASK) }
        context.startActivity(intent)
    } catch (_: Exception) {
        try {
            val fallback = Intent(Settings.ACTION_IGNORE_BATTERY_OPTIMIZATION_SETTINGS).apply {
                addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
            }
            context.startActivity(fallback)
        } catch (_: Exception) {
        }
    }
}
