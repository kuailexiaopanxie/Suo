package com.opensesame.companion.ble

import android.Manifest
import android.annotation.SuppressLint
import android.bluetooth.BluetoothAdapter
import android.bluetooth.BluetoothDevice
import android.bluetooth.BluetoothGatt
import android.bluetooth.BluetoothGattCallback
import android.bluetooth.BluetoothGattCharacteristic
import android.bluetooth.BluetoothGattDescriptor
import android.bluetooth.BluetoothManager
import android.bluetooth.BluetoothProfile
import android.bluetooth.le.ScanCallback
import android.bluetooth.le.ScanFilter
import android.bluetooth.le.ScanResult
import android.bluetooth.le.ScanSettings
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.content.pm.PackageManager
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.os.ParcelUuid
import androidx.core.content.ContextCompat
import com.opensesame.companion.core.ChallengePacket
import com.opensesame.companion.core.CredentialStore
import com.opensesame.companion.core.PairedComputerCredential
import com.opensesame.companion.core.QrPairingPayload
import com.opensesame.companion.core.ResponseFlags
import com.opensesame.companion.core.SuoCryptoAuth
import com.opensesame.companion.core.SuoGattConstants
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.update
import java.util.UUID

data class ComputerLiveState(
    val isConnected: Boolean = false,
    val isLocked: Boolean = false,
    val lastRssi: Int? = null,
    val lastHeartbeatMs: Long? = null,
    val statusMessage: String = "等待靠近自动连接..."
)

data class CompanionUiSnapshot(
    val pairedComputers: List<PairedComputerCredential> = emptyList(),
    val selectedComputerId: String? = null,
    val liveStates: Map<String, ComputerLiveState> = emptyMap(),
    val bluetoothEnabled: Boolean = true,
    val hasBlePermissions: Boolean = false,
    val customPhoneName: String = "",
    val defaultPhoneName: String = "Android",
    val globalStatusMessage: String = "打开电脑端「芝麻开门」生成二维码后扫码认主"
) {
    val selectedComputer: PairedComputerCredential?
        get() = pairedComputers.firstOrNull { it.macId == selectedComputerId } ?: pairedComputers.firstOrNull()

    val selectedLiveState: ComputerLiveState
        get() = selectedComputer?.let { liveStates[it.macId] }
            ?: ComputerLiveState(statusMessage = globalStatusMessage)

    val connectedCount: Int
        get() = liveStates.values.count { it.isConnected }
}

/**
 * Multi-computer Android BLE Central manager supporting simultaneous guarding of MacBook & Windows PCs:
 * - Strict per-GATT serial operation queue with timeout watchdog (prevents Android BLE dropped ops)
 * - Automatic ATT MTU 185 negotiation so 56-88B HMAC-SHA256 responses never truncate at 20B
 * - Android 10-15 (API 29-35) dual-overload GATT callbacks
 * - Mac "Suo-XXXX" RPA rotation matching + Windows PC name/address matching
 */
class MultiComputerBleManager(context: Context) {
    private val appContext = context.applicationContext
    private val mainHandler = Handler(Looper.getMainLooper())
    private val store = CredentialStore(appContext)
    private val btManager = appContext.getSystemService(Context.BLUETOOTH_SERVICE) as? BluetoothManager

    private val _uiState = MutableStateFlow(buildInitialSnapshot())
    val uiState: StateFlow<CompanionUiSnapshot> = _uiState.asStateFlow()

    private class DeviceSession(
        val macId: String,
        val deviceAddress: String,
        val createdAtMs: Long = System.currentTimeMillis(),
        var gatt: BluetoothGatt? = null,
        var isConnected: Boolean = false,
        var connectedAtMs: Long = 0L,
        var lastChallengeAtMs: Long = 0L,
        var didProbeSilence: Boolean = false,
        var emptyServiceRetries: Int = 0,
        var isSubscribed: Boolean = false,
        var servicesDiscovered: Boolean = false,
        var challengeChar: BluetoothGattCharacteristic? = null,
        var responseChar: BluetoothGattCharacteristic? = null,
        var statusChar: BluetoothGattCharacteristic? = null,
        var latestChallenge: ChallengePacket? = null,
        var pendingFlags: Int = 0,
        val opQueue: ArrayDeque<() -> Boolean> = ArrayDeque(),
        var opInFlight: Boolean = false,
        var opTimeoutRunnable: Runnable? = null
    )

    private val sessionsByMacId = mutableMapOf<String, DeviceSession>()
    private var pendingPairingMacId: String? = null
    private var isScanning = false
    private var btReceiverRegistered = false
    private var watchdogRunning = false

    private val watchdogRunnable: Runnable = object : Runnable {
        override fun run() {
            runConnectionWatchdogTick()
            if (watchdogRunning) {
                mainHandler.postDelayed(this, 3000L)
            }
        }
    }

    private val btStateReceiver = object : BroadcastReceiver() {
        override fun onReceive(context: Context?, intent: Intent?) {
            if (intent?.action != BluetoothAdapter.ACTION_STATE_CHANGED) return
            val state = intent.getIntExtra(BluetoothAdapter.EXTRA_STATE, BluetoothAdapter.ERROR)
            mainHandler.post {
                val enabled = state == BluetoothAdapter.STATE_ON
                _uiState.update { it.copy(bluetoothEnabled = enabled) }
                if (enabled) {
                    ensureConnectionsAndScan()
                } else {
                    stopScanning()
                    disconnectAllInternal("请开启手机蓝牙")
                }
            }
        }
    }

    private val scanCallback = object : ScanCallback() {
        override fun onScanResult(callbackType: Int, result: ScanResult) {
            mainHandler.post { handleScanResult(result) }
        }

        override fun onBatchScanResults(results: MutableList<ScanResult>) {
            mainHandler.post { results.forEach { handleScanResult(it) } }
        }

        override fun onScanFailed(errorCode: Int) {
            mainHandler.post {
                isScanning = false
                mainHandler.postDelayed({ ensureConnectionsAndScan() }, 4000L)
            }
        }
    }

    private fun buildInitialSnapshot(): CompanionUiSnapshot {
        val saved = store.loadAll()
        val live = saved.associate { comp ->
            comp.macId to ComputerLiveState(statusMessage = "已认主 ${comp.macName}，等待连接...")
        }
        val adapter = btManager?.adapter
        return CompanionUiSnapshot(
            pairedComputers = saved,
            selectedComputerId = saved.firstOrNull()?.macId,
            liveStates = live,
            bluetoothEnabled = adapter?.isEnabled == true,
            hasBlePermissions = hasBlePermissions(appContext),
            customPhoneName = store.getCustomDeviceName(),
            defaultPhoneName = Build.MODEL?.trim().takeUnless { it.isNullOrEmpty() } ?: "Android",
            globalStatusMessage = if (saved.isEmpty()) "打开电脑端「芝麻开门」生成二维码后扫码认主" else "正在后台守护已认主电脑"
        )
    }

    fun start() {
        mainHandler.post {
            if (!btReceiverRegistered) {
                ContextCompat.registerReceiver(
                    appContext,
                    btStateReceiver,
                    IntentFilter(BluetoothAdapter.ACTION_STATE_CHANGED),
                    ContextCompat.RECEIVER_NOT_EXPORTED
                )
                btReceiverRegistered = true
            }
            refreshPermissionsAndBluetooth()
            startWatchdogIfNeeded()
            ensureConnectionsAndScan()
        }
    }

    fun refreshPermissionsAndBluetooth() {
        mainHandler.post {
            val permOk = hasBlePermissions(appContext)
            val btOn = btManager?.adapter?.isEnabled == true
            _uiState.update { it.copy(hasBlePermissions = permOk, bluetoothEnabled = btOn) }
            if (permOk && btOn) {
                startWatchdogIfNeeded()
                runConnectionWatchdogTick()
                ensureConnectionsAndScan()
            }
        }
    }

    private fun startWatchdogIfNeeded() {
        if (watchdogRunning) return
        watchdogRunning = true
        mainHandler.removeCallbacks(watchdogRunnable)
        mainHandler.postDelayed(watchdogRunnable, 3000L)
    }

    @SuppressLint("MissingPermission")
    private fun runConnectionWatchdogTick() {
        val adapter = btManager?.adapter
        if (!hasBlePermissions(appContext) || adapter == null || !adapter.isEnabled) return
        val paired = _uiState.value.pairedComputers
        if (paired.isEmpty()) return

        val now = System.currentTimeMillis()
        var anyDisconnected = false

        for (comp in paired) {
            val session = sessionsByMacId[comp.macId]
            if (session == null) {
                anyDisconnected = true
                continue
            }
            if (!session.isConnected) {
                anyDisconnected = true
                if (now - session.createdAtMs >= 12_000L) {
                    recoverStaleSession(session, "连接超时，正在重新搜索 ${comp.macName}...")
                }
                continue
            }

            val refMs = if (session.lastChallengeAtMs > 0L) session.lastChallengeAtMs else session.connectedAtMs
            val silenceMs = now - refMs
            if (silenceMs >= 12_500L) {
                recoverStaleSession(session, "连接无心跳响应，正在自动重连 ${comp.macName}...")
                anyDisconnected = true
            } else if (silenceMs >= 7_000L && !session.didProbeSilence) {
                session.didProbeSilence = true
                val gatt = session.gatt
                if (gatt != null) {
                    val ch = session.challengeChar
                    if (ch != null) {
                        enqueueOp(session) { gatt.readCharacteristic(ch) }
                    } else if (!session.servicesDiscovered) {
                        try { gatt.discoverServices() } catch (_: Exception) {}
                    }
                }
            }
        }

        if (anyDisconnected && !isScanning) {
            ensureConnectionsAndScan()
        }
    }

    private fun refreshGattCache(gatt: BluetoothGatt): Boolean {
        return try {
            val method = gatt.javaClass.getMethod("refresh")
            (method.invoke(gatt) as? Boolean) == true
        } catch (_: Exception) {
            false
        }
    }

    @SuppressLint("MissingPermission")
    private fun recoverStaleSession(session: DeviceSession, statusMessage: String) {
        if (sessionsByMacId[session.macId] !== session) return
        session.gatt?.let { refreshGattCache(it) }
        disconnectSession(session.macId)
        updateLive(session.macId) {
            it.copy(isConnected = false, statusMessage = statusMessage)
        }
        stopScanning()
        mainHandler.postDelayed({ ensureConnectionsAndScan() }, 900L)
    }

    fun selectComputer(macId: String) {
        _uiState.update { it.copy(selectedComputerId = macId) }
    }

    fun updateCustomPhoneName(name: String) {
        store.setCustomDeviceName(name)
        _uiState.update { it.copy(customPhoneName = name.trim()) }
    }

    fun applyScannedQrCode(qrText: String): Pair<Boolean, String> {
        val payload = QrPairingPayload.decode(qrText)
            ?: return false to "二维码格式无效，请扫描电脑端「芝麻开门」生成的配对二维码"
        if (payload.isExpired()) {
            return false to "二维码已过期，请在电脑端点击重新生成"
        }

        val lower = payload.macName.lowercase()
        val hint = if (lower.contains("mac") || lower.contains("book") || lower.contains("imac")) "macOS" else "Windows"
        val existingAddr = _uiState.value.pairedComputers.firstOrNull { it.macId == payload.macId }?.deviceAddress

        val cred = PairedComputerCredential(
            macId = payload.macId,
            macName = payload.macName,
            serviceUuid = payload.serviceUuid,
            secretBase64 = payload.secretBase64,
            deviceAddress = existingAddr,
            platformHint = hint
        )

        val updated = store.upsert(cred)
        mainHandler.post {
            pendingPairingMacId = cred.macId
            disconnectSession(cred.macId)
            val live = _uiState.value.liveStates.toMutableMap()
            live[cred.macId] = ComputerLiveState(
                statusMessage = "扫码成功！正在连接 ${cred.macName} 完成安全握手..."
            )
            _uiState.update {
                it.copy(
                    pairedComputers = updated,
                    selectedComputerId = cred.macId,
                    liveStates = live,
                    globalStatusMessage = "扫码成功，正在连接 ${cred.macName}..."
                )
            }
            // Start or refresh foreground service & scan aggressively for the new computer
            SesameGuardService.startIfPermitted(appContext)
            stopScanning()
            ensureConnectionsAndScan()
        }
        return true to "扫码成功，正在连接 ${cred.macName}..."
    }

    fun unpairComputer(macId: String) {
        mainHandler.post {
            disconnectSession(macId)
            val updated = store.delete(macId)
            if (pendingPairingMacId == macId) pendingPairingMacId = null
            _uiState.update { st ->
                val nextLive = st.liveStates.toMutableMap().apply { remove(macId) }
                val nextSelected = if (st.selectedComputerId == macId) updated.firstOrNull()?.macId else st.selectedComputerId
                st.copy(
                    pairedComputers = updated,
                    selectedComputerId = nextSelected,
                    liveStates = nextLive,
                    globalStatusMessage = if (updated.isEmpty()) "已解除认主并销毁密钥" else "已解除该电脑认主"
                )
            }
            if (updated.isEmpty()) {
                stopScanning()
                SesameGuardService.stop(appContext)
            } else {
                ensureConnectionsAndScan()
            }
        }
    }

    fun sendBiometricUnlockApproved(macId: String) {
        mainHandler.post {
            val session = sessionsByMacId[macId]
            val comp = _uiState.value.pairedComputers.firstOrNull { it.macId == macId } ?: return@post
            if (session == null || !session.isConnected) {
                updateLive(macId) { it.copy(statusMessage = "当前未连接到 ${comp.macName}，请靠近后重试") }
                ensureConnectionsAndScan()
                return@post
            }
            session.pendingFlags = session.pendingFlags or ResponseFlags.BIOMETRIC_UNLOCK_APPROVED
            requestFreshChallengeOrRssi(session)
            updateLive(macId) { it.copy(statusMessage = "身份验证通过，正在发送加密解锁指令...") }
        }
    }

    fun triggerRemoteLock(macId: String) {
        mainHandler.post {
            val session = sessionsByMacId[macId]
            val comp = _uiState.value.pairedComputers.firstOrNull { it.macId == macId } ?: return@post
            if (session == null || !session.isConnected) {
                updateLive(macId) { it.copy(statusMessage = "当前未连接到 ${comp.macName}") }
                return@post
            }
            session.pendingFlags = session.pendingFlags or ResponseFlags.REMOTE_LOCK_REQUESTED
            requestFreshChallengeOrRssi(session)
            updateLive(macId) { it.copy(statusMessage = "已发送远程一键锁屏指令") }
        }
    }

    @SuppressLint("MissingPermission")
    fun ensureConnectionsAndScan() {
        val adapter = btManager?.adapter
        if (!hasBlePermissions(appContext) || adapter == null || !adapter.isEnabled) {
            stopScanning()
            return
        }

        val paired = _uiState.value.pairedComputers
        if (paired.isEmpty()) {
            stopScanning()
            return
        }

        val allConnected = paired.all { sessionsByMacId[it.macId]?.isConnected == true }
        if (allConnected) {
            stopScanning()
            return
        }

        if (!isScanning) {
            val scanner = adapter.bluetoothLeScanner ?: return
            val filter = ScanFilter.Builder()
                .setServiceUuid(ParcelUuid(SuoGattConstants.SERVICE_UUID))
                .build()
            val scanMode = if (pendingPairingMacId != null) {
                ScanSettings.SCAN_MODE_LOW_LATENCY
            } else {
                ScanSettings.SCAN_MODE_LOW_POWER
            }
            val settings = ScanSettings.Builder()
                .setScanMode(scanMode)
                .build()
            try {
                scanner.startScan(listOf(filter), settings, scanCallback)
                isScanning = true
            } catch (_: Exception) {
                isScanning = false
            }
        }
    }

    @SuppressLint("MissingPermission")
    private fun stopScanning() {
        if (!isScanning) return
        isScanning = false
        try {
            if (hasBlePermissions(appContext)) {
                btManager?.adapter?.bluetoothLeScanner?.stopScan(scanCallback)
            }
        } catch (_: Exception) {
        }
    }

    @SuppressLint("MissingPermission")
    private fun handleScanResult(result: ScanResult) {
        val device = result.device ?: return
        val advName = result.scanRecord?.deviceName ?: device.name.orEmpty()
        val macId = resolveMacId(device.address, advName) ?: return
        val comp = _uiState.value.pairedComputers.firstOrNull { it.macId == macId } ?: return

        val existing = sessionsByMacId[macId]
        val now = System.currentTimeMillis()
        if (existing != null && (existing.isConnected ||
                (existing.gatt != null && existing.deviceAddress == device.address && now - existing.createdAtMs < 10_000L))) {
            return
        }

        disconnectSession(macId)
        val session = DeviceSession(
            macId = macId,
            deviceAddress = device.address,
            pendingFlags = if (pendingPairingMacId == macId) ResponseFlags.PAIRING_CONFIRM else 0
        )
        sessionsByMacId[macId] = session
        updateLive(macId) { it.copy(statusMessage = "发现 ${comp.macName}，正在建立加密链路...") }

        session.gatt = device.connectGatt(
            appContext,
            false,
            createGattCallback(session),
            BluetoothDevice.TRANSPORT_LE
        )
    }

    private fun resolveMacId(address: String, advName: String): String? {
        val paired = _uiState.value.pairedComputers
        // 1. Explicit "Suo-XXXX" macOS local name (immune to 15-min BLE MAC rotation)
        if (advName.startsWith("Suo-")) {
            return paired.firstOrNull { advName == "Suo-${it.macId.take(4)}" }?.macId
        }
        // 2. Saved BLE address match (Windows & static peripheral addresses)
        paired.firstOrNull { it.deviceAddress.equals(address, ignoreCase = true) }?.let { return it.macId }
        // 3. Newly scanned pending computer
        val pending = pendingPairingMacId
        if (pending != null && paired.any { it.macId == pending } && sessionsByMacId[pending]?.isConnected != true) {
            return pending
        }
        // 4. Name match or first unpaired-address disconnected computer
        if (advName.isNotBlank()) {
            paired.firstOrNull { it.macName.equals(advName, ignoreCase = true) }?.let { return it.macId }
        }
        return paired.firstOrNull { it.deviceAddress == null && sessionsByMacId[it.macId]?.isConnected != true }?.macId
    }

    @SuppressLint("MissingPermission")
    private fun createGattCallback(session: DeviceSession): BluetoothGattCallback = object : BluetoothGattCallback() {
        override fun onConnectionStateChange(gatt: BluetoothGatt, status: Int, newState: Int) {
            mainHandler.post {
                if (sessionsByMacId[session.macId] !== session) {
                    try { gatt.close() } catch (_: Exception) {}
                    return@post
                }
                val comp = _uiState.value.pairedComputers.firstOrNull { it.macId == session.macId }
                if (newState == BluetoothProfile.STATE_CONNECTED && status == BluetoothGatt.GATT_SUCCESS) {
                    session.isConnected = true
                    session.connectedAtMs = System.currentTimeMillis()
                    session.lastChallengeAtMs = 0L
                    session.didProbeSilence = false
                    session.emptyServiceRetries = 0
                    session.isSubscribed = false
                    session.servicesDiscovered = false
                    updateLive(session.macId) { it.copy(isConnected = true, statusMessage = "已连接 ${comp?.macName ?: "电脑"}，协商加密通道...") }

                    // Persist learned BLE address for fast Windows reconnection
                    if (comp != null && !comp.deviceAddress.equals(session.deviceAddress, ignoreCase = true)) {
                        val updatedList = store.upsert(comp.copy(deviceAddress = session.deviceAddress))
                        _uiState.update { it.copy(pairedComputers = updatedList) }
                    }

                    // Request MTU 185 so 56-88B HMAC responses never truncate at Android's 20B default!
                    val mtuRequested = try { gatt.requestMtu(185) } catch (_: Exception) { false }
                    if (!mtuRequested) {
                        gatt.discoverServices()
                    } else {
                        mainHandler.postDelayed({
                            if (session.isConnected && !session.servicesDiscovered && sessionsByMacId[session.macId] === session) {
                                try { gatt.discoverServices() } catch (_: Exception) {}
                            }
                        }, 1500L)
                    }

                    if (_uiState.value.pairedComputers.all { sessionsByMacId[it.macId]?.isConnected == true }) {
                        stopScanning()
                    }
                } else {
                    val label = comp?.macName ?: "电脑"
                    disconnectSession(session.macId)
                    updateLive(session.macId) {
                        it.copy(isConnected = false, statusMessage = "已离开 $label 范围，靠近后自动重连...")
                    }
                    mainHandler.postDelayed({ ensureConnectionsAndScan() }, 1200L)
                }
            }
        }

        override fun onMtuChanged(gatt: BluetoothGatt, mtu: Int, status: Int) {
            mainHandler.post {
                if (sessionsByMacId[session.macId] !== session || !session.isConnected || session.servicesDiscovered) return@post
                try { gatt.discoverServices() } catch (_: Exception) {}
            }
        }

        override fun onServiceChanged(gatt: BluetoothGatt) {
            mainHandler.post {
                if (sessionsByMacId[session.macId] !== session) return@post
                val comp = _uiState.value.pairedComputers.firstOrNull { it.macId == session.macId }
                session.opTimeoutRunnable?.let { mainHandler.removeCallbacks(it) }
                session.opTimeoutRunnable = null
                session.opQueue.clear()
                session.opInFlight = false
                session.servicesDiscovered = false
                session.isSubscribed = false
                session.challengeChar = null
                session.responseChar = null
                session.statusChar = null
                session.latestChallenge = null
                session.lastChallengeAtMs = 0L
                session.didProbeSilence = false
                session.emptyServiceRetries = 0

                updateLive(session.macId) {
                    it.copy(
                        isConnected = false,
                        statusMessage = "检测到 ${comp?.macName ?: "电脑"} 服务重启，正在重新连接..."
                    )
                }

                refreshGattCache(gatt)
                mainHandler.postDelayed({
                    if (sessionsByMacId[session.macId] === session && session.isConnected) {
                        try { gatt.discoverServices() } catch (_: Exception) {}
                    } else {
                        ensureConnectionsAndScan()
                    }
                }, 450L)
            }
        }

        override fun onServicesDiscovered(gatt: BluetoothGatt, status: Int) {
            mainHandler.post {
                if (sessionsByMacId[session.macId] !== session) return@post
                val comp = _uiState.value.pairedComputers.firstOrNull { it.macId == session.macId }
                val service = if (status == BluetoothGatt.GATT_SUCCESS) gatt.getService(SuoGattConstants.SERVICE_UUID) else null
                val chChar = service?.getCharacteristic(SuoGattConstants.CHALLENGE_CHAR_UUID)
                val respChar = service?.getCharacteristic(SuoGattConstants.RESPONSE_CHAR_UUID)
                val stChar = service?.getCharacteristic(SuoGattConstants.STATUS_CHAR_UUID)

                if (service == null || chChar == null || respChar == null) {
                    session.emptyServiceRetries++
                    if (session.emptyServiceRetries <= 3 && session.isConnected) {
                        refreshGattCache(gatt)
                        mainHandler.postDelayed({
                            if (sessionsByMacId[session.macId] === session && session.isConnected && !session.servicesDiscovered) {
                                try { gatt.discoverServices() } catch (_: Exception) {}
                            }
                        }, 1500L)
                    } else {
                        recoverStaleSession(session, "等待 ${comp?.macName ?: "电脑"} 启动后自动重连...")
                    }
                    return@post
                }

                session.servicesDiscovered = true
                session.emptyServiceRetries = 0
                session.connectedAtMs = System.currentTimeMillis()
                session.didProbeSilence = false
                session.challengeChar = chChar
                session.responseChar = respChar
                session.statusChar = stChar

                enqueueEnableNotification(session, gatt, chChar)
                enqueueOp(session) { gatt.readCharacteristic(chChar) }
                if (stChar != null) {
                    enqueueEnableNotification(session, gatt, stChar)
                    enqueueOp(session) { gatt.readCharacteristic(stChar) }
                }
            }
        }

        override fun onDescriptorWrite(gatt: BluetoothGatt, descriptor: BluetoothGattDescriptor, status: Int) {
            mainHandler.post {
                completeOp(session)
                if (sessionsByMacId[session.macId] !== session) return@post
                if (status != BluetoothGatt.GATT_SUCCESS) {
                    val comp = _uiState.value.pairedComputers.firstOrNull { it.macId == session.macId }
                    recoverStaleSession(session, "安全订阅失效，正在自动重连 ${comp?.macName ?: "电脑"}...")
                    return@post
                }
                if (descriptor.characteristic?.uuid == SuoGattConstants.CHALLENGE_CHAR_UUID) {
                    session.isSubscribed = true
                    updateLive(session.macId) { it.copy(isConnected = true) }
                }
            }
        }

        override fun onCharacteristicRead(
            gatt: BluetoothGatt,
            characteristic: BluetoothGattCharacteristic,
            value: ByteArray,
            status: Int
        ) {
            mainHandler.post {
                completeOp(session)
                if (status == BluetoothGatt.GATT_SUCCESS) {
                    handleCharacteristicValue(session, characteristic.uuid, value)
                }
            }
        }

        @Deprecated("Legacy callback for API 29-32")
        override fun onCharacteristicRead(
            gatt: BluetoothGatt,
            characteristic: BluetoothGattCharacteristic,
            status: Int
        ) {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) return
            val bytes = characteristic.value ?: ByteArray(0)
            mainHandler.post {
                completeOp(session)
                if (status == BluetoothGatt.GATT_SUCCESS) {
                    handleCharacteristicValue(session, characteristic.uuid, bytes)
                }
            }
        }

        override fun onCharacteristicChanged(
            gatt: BluetoothGatt,
            characteristic: BluetoothGattCharacteristic,
            value: ByteArray
        ) {
            mainHandler.post { handleCharacteristicValue(session, characteristic.uuid, value) }
        }

        @Deprecated("Legacy callback for API 29-32")
        override fun onCharacteristicChanged(
            gatt: BluetoothGatt,
            characteristic: BluetoothGattCharacteristic
        ) {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) return
            val bytes = characteristic.value ?: return
            mainHandler.post { handleCharacteristicValue(session, characteristic.uuid, bytes) }
        }

        override fun onCharacteristicWrite(
            gatt: BluetoothGatt,
            characteristic: BluetoothGattCharacteristic,
            status: Int
        ) {
            mainHandler.post {
                completeOp(session)
                if (sessionsByMacId[session.macId] !== session) return@post
                if (status != BluetoothGatt.GATT_SUCCESS) {
                    val comp = _uiState.value.pairedComputers.firstOrNull { it.macId == session.macId }
                    recoverStaleSession(session, "通信句柄已失效，正在自动重连 ${comp?.macName ?: "电脑"}...")
                }
            }
        }

        override fun onReadRemoteRssi(gatt: BluetoothGatt, rssi: Int, status: Int) {
            mainHandler.post {
                completeOp(session)
                if (status == BluetoothGatt.GATT_SUCCESS && SuoCryptoAuth.isValidRssi(rssi)) {
                    sendSignedResponse(session, rssi)
                }
            }
        }
    }

    @SuppressLint("MissingPermission")
    private fun enqueueEnableNotification(
        session: DeviceSession,
        gatt: BluetoothGatt,
        characteristic: BluetoothGattCharacteristic
    ) {
        enqueueOp(session) {
            gatt.setCharacteristicNotification(characteristic, true)
            val cccd = characteristic.getDescriptor(SuoGattConstants.CCCD_UUID) ?: return@enqueueOp false
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                gatt.writeDescriptor(cccd, BluetoothGattDescriptor.ENABLE_NOTIFICATION_VALUE) == android.bluetooth.BluetoothStatusCodes.SUCCESS
            } else {
                @Suppress("DEPRECATION")
                cccd.value = BluetoothGattDescriptor.ENABLE_NOTIFICATION_VALUE
                @Suppress("DEPRECATION")
                gatt.writeDescriptor(cccd)
            }
        }
    }

    private fun enqueueOp(session: DeviceSession, op: () -> Boolean) {
        session.opQueue.addLast(op)
        drainQueue(session)
    }

    private fun completeOp(session: DeviceSession) {
        session.opTimeoutRunnable?.let { mainHandler.removeCallbacks(it) }
        session.opTimeoutRunnable = null
        session.opInFlight = false
        drainQueue(session)
    }

    private fun drainQueue(session: DeviceSession) {
        if (session.opInFlight || !session.isConnected) return
        while (session.opQueue.isNotEmpty()) {
            val next = session.opQueue.removeFirst()
            session.opInFlight = true
            val started = try { next() } catch (_: Exception) { false }
            if (started) {
                val watchdog = Runnable {
                    if (session.opInFlight) {
                        session.opInFlight = false
                        drainQueue(session)
                    }
                }
                session.opTimeoutRunnable = watchdog
                mainHandler.postDelayed(watchdog, 2500L)
                return
            } else {
                session.opInFlight = false
            }
        }
    }

    @SuppressLint("MissingPermission")
    private fun handleCharacteristicValue(session: DeviceSession, charUuid: UUID, data: ByteArray) {
        if (sessionsByMacId[session.macId] !== session) return
        if (charUuid == SuoGattConstants.STATUS_CHAR_UUID) {
            val locked = data.firstOrNull() == 0x01.toByte()
            updateLive(session.macId) { it.copy(isLocked = locked) }
            return
        }
        if (charUuid == SuoGattConstants.CHALLENGE_CHAR_UUID) {
            val challenge = ChallengePacket.decode(data) ?: return
            session.latestChallenge = challenge
            session.lastChallengeAtMs = System.currentTimeMillis()
            session.didProbeSilence = false
            updateLive(session.macId) { it.copy(isConnected = true, isLocked = challenge.isScreenLocked) }
            val gatt = session.gatt ?: return
            enqueueOp(session) { gatt.readRemoteRssi() }
        }
    }

    @SuppressLint("MissingPermission")
    private fun requestFreshChallengeOrRssi(session: DeviceSession) {
        val gatt = session.gatt ?: return
        val chChar = session.challengeChar
        if (chChar != null) {
            enqueueOp(session) { gatt.readCharacteristic(chChar) }
        } else {
            enqueueOp(session) { gatt.readRemoteRssi() }
        }
    }

    @SuppressLint("MissingPermission")
    private fun sendSignedResponse(session: DeviceSession, rssi: Int) {
        val comp = _uiState.value.pairedComputers.firstOrNull { it.macId == session.macId } ?: return
        val secret = comp.secretBytes() ?: return
        val challenge = session.latestChallenge ?: return
        val gatt = session.gatt ?: return
        val respChar = session.responseChar ?: return

        val flags = ResponseFlags.HEARTBEAT or session.pendingFlags
        session.pendingFlags = 0

        val phoneName = store.resolveBroadcastPhoneName()
        val signedPacket = SuoCryptoAuth.signResponse(
            challenge = challenge,
            rssi = rssi,
            flags = flags,
            phoneName = phoneName,
            macId = comp.macId,
            secret = secret
        )

        val supportsNoResp = (respChar.properties and BluetoothGattCharacteristic.PROPERTY_WRITE_NO_RESPONSE) != 0
        val writeType = if (supportsNoResp) {
            BluetoothGattCharacteristic.WRITE_TYPE_NO_RESPONSE
        } else {
            BluetoothGattCharacteristic.WRITE_TYPE_DEFAULT
        }

        enqueueOp(session) {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                gatt.writeCharacteristic(respChar, signedPacket, writeType) == android.bluetooth.BluetoothStatusCodes.SUCCESS
            } else {
                @Suppress("DEPRECATION")
                respChar.value = signedPacket
                respChar.writeType = writeType
                @Suppress("DEPRECATION")
                gatt.writeCharacteristic(respChar)
            }
        }

        if ((flags and ResponseFlags.PAIRING_CONFIRM) != 0 && pendingPairingMacId == comp.macId) {
            pendingPairingMacId = null
        }

        val msg = when {
            (flags and ResponseFlags.PAIRING_CONFIRM) != 0 -> "已成功与 ${comp.macName} 完成双向安全认主！"
            (flags and ResponseFlags.BIOMETRIC_UNLOCK_APPROVED) != 0 -> "已通过验证向 ${comp.macName} 发送解锁指令"
            else -> "已加密连接 ${comp.macName}（实时 $rssi dBm）"
        }
        updateLive(comp.macId) {
            it.copy(
                isConnected = true,
                lastRssi = rssi,
                lastHeartbeatMs = System.currentTimeMillis(),
                statusMessage = msg
            )
        }
    }

    @SuppressLint("MissingPermission")
    private fun disconnectSession(macId: String) {
        val session = sessionsByMacId.remove(macId) ?: return
        session.opTimeoutRunnable?.let { mainHandler.removeCallbacks(it) }
        session.opQueue.clear()
        session.isConnected = false
        try {
            session.gatt?.disconnect()
            session.gatt?.close()
        } catch (_: Exception) {
        }
        session.gatt = null
    }

    private fun disconnectAllInternal(reason: String) {
        sessionsByMacId.keys.toList().forEach { macId ->
            disconnectSession(macId)
            updateLive(macId) { it.copy(isConnected = false, statusMessage = reason) }
        }
    }

    private fun updateLive(macId: String, mutate: (ComputerLiveState) -> ComputerLiveState) {
        _uiState.update { st ->
            val current = st.liveStates[macId] ?: ComputerLiveState()
            val updatedMap = st.liveStates.toMutableMap()
            updatedMap[macId] = mutate(current)
            st.copy(liveStates = updatedMap)
        }
    }

    companion object {
        @Volatile
        private var instance: MultiComputerBleManager? = null

        fun getInstance(context: Context): MultiComputerBleManager {
            return instance ?: synchronized(this) {
                instance ?: MultiComputerBleManager(context).also { instance = it }
            }
        }

        fun requiredBlePermissions(): Array<String> {
            return if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
                arrayOf(Manifest.permission.BLUETOOTH_SCAN, Manifest.permission.BLUETOOTH_CONNECT)
            } else {
                arrayOf(Manifest.permission.ACCESS_FINE_LOCATION)
            }
        }

        fun hasBlePermissions(context: Context): Boolean {
            return requiredBlePermissions().all {
                ContextCompat.checkSelfPermission(context, it) == PackageManager.PERMISSION_GRANTED
            }
        }
    }
}
