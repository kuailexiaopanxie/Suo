import CoreBluetooth
import CoreMotion
import Foundation
import LocalAuthentication
import SuoCore
import UIKit

/// Zero-permission 5 Hz hardware accelerometer monitor distinguishing motionless-on-desk vs handheld/walking.
/// Fail-safe: omits `.motionKnown` whenever iOS suspends updates in background so walking while locked is never treated as stationary.
@MainActor
private final class IOSDeviceMotionMonitor {
    private let motionManager = CMMotionManager()
    private var running = false
    private var sampleCount = 0
    private var lastSampleAt: Date?
    private var lastMovementAt: Date = .distantPast

    private var gravityInit = false
    private var gx = 0.0
    private var gy = 0.0
    private var gz = 0.0

    func start() {
        guard !running, motionManager.isAccelerometerAvailable else { return }
        gravityInit = false
        sampleCount = 0
        lastSampleAt = nil
        lastMovementAt = Date()
        motionManager.accelerometerUpdateInterval = 0.2
        running = true
        motionManager.startAccelerometerUpdates(to: .main) { [weak self] data, error in
            guard let self, error == nil, let acc = data?.acceleration else { return }
            self.handleSample(x: acc.x, y: acc.y, z: acc.z)
        }
    }

    func stop() {
        guard running else { return }
        running = false
        motionManager.stopAccelerometerUpdates()
    }

    func currentMotionFlags(now: Date = Date()) -> ResponseFlags {
        guard running,
              sampleCount >= 4,
              let last = lastSampleAt,
              now.timeIntervalSince(last) <= 3.5 else {
            return []
        }
        if now.timeIntervalSince(lastMovementAt) >= 3.0 {
            return [.motionKnown, .deviceStationary]
        }
        return [.motionKnown]
    }

    private func handleSample(x: Double, y: Double, z: Double) {
        guard running else { return }
        let now = Date()
        let linearG: Double
        if !gravityInit {
            gx = x
            gy = y
            gz = z
            gravityInit = true
            linearG = 0.0
        } else {
            let alpha = 0.85
            gx = alpha * gx + (1.0 - alpha) * x
            gy = alpha * gy + (1.0 - alpha) * y
            gz = alpha * gz + (1.0 - alpha) * z
            let lx = x - gx
            let ly = y - gy
            let lz = z - gz
            linearG = sqrt(lx * lx + ly * ly + lz * lz)
        }
        sampleCount += 1
        lastSampleAt = now
        // ~0.038 g (~0.37 m/s^2): motionless desk reads 0.003-0.010 g; picking up/walking reads 0.06-0.40 g
        if linearG >= 0.038 {
            lastMovementAt = now
        }
    }
}

struct ComputerLiveState: Equatable {
    var isConnected: Bool = false
    var isLocked: Bool = false
    var lastRSSI: Int?
    var lastHeartbeatAt: Date?
    var statusMessage: String = "等待靠近自动连接..."
}

/// Multi-computer iOS Companion BLE Central supporting Background State Preservation & Restoration (`bluetooth-central`).
/// Concurrently guards both MacBook and Windows PCs using each computer's independent 32-byte HMAC-SHA256 secret,
/// fresh hardware `readRSSI()`, Face ID authorized unlock, and one-tap remote lock.
@MainActor
final class CompanionBLEClient: NSObject, ObservableObject {
    private static let restoreID = "com.suo.companion.ble.central.v1"
    private static let customDeviceNameKey = "com.suo.companion.customDeviceName"

    @Published private(set) var pairedComputers: [PairedComputerCredential] = []
    @Published var selectedComputerId: String?
    @Published private(set) var liveStates: [String: ComputerLiveState] = [:]
    @Published private(set) var bluetoothState: CBManagerState = .unknown
    @Published private(set) var globalStatusMessage: String = "打开电脑端「芝麻开门」生成暗号码后扫码认主"
    @Published private(set) var lastScanAlertMessage: String?

    @Published var customDeviceName: String {
        didSet {
            UserDefaults.standard.set(customDeviceName, forKey: Self.customDeviceNameKey)
        }
    }

    private var centralManager: CBCentralManager!

    // Per-computer BLE session state keyed by macId
    private var peripheralsByMacId: [String: CBPeripheral] = [:]
    private var macIdByPeripheralUUID: [UUID: String] = [:]
    private var challengeChars: [String: CBCharacteristic] = [:]
    private var responseChars: [String: CBCharacteristic] = [:]
    private var statusChars: [String: CBCharacteristic] = [:]
    private var latestChallenges: [String: ChallengePacket] = [:]
    private var pendingFlagsByMacId: [String: ResponseFlags] = [:]
    private var pendingPairingMacId: String?
    private var pendingPairingStartedAt: Date?

    // Connection health & auto-recovery tracking (handles desktop app restart while BLE ACL stays up)
    private var connectedAtByMacId: [String: Date] = [:]
    private var connectingStartedAtByMacId: [String: Date] = [:]
    private var lastChallengeReceivedAtByMacId: [String: Date] = [:]
    private var didProbeSilenceByMacId: [String: Bool] = [:]
    private var serviceRediscoverAttemptsByMacId: [String: Int] = [:]
    private var identityVerifiedByMacId: [String: Bool] = [:]
    private var knownRemoteMacIdByPeripheralUUID: [UUID: String] = [:]
    private var wrongPeripheralsByMacId: [String: Set<UUID>] = [:]
    private var hasSentInitialResponseByMacId: [String: Bool] = [:]
    private var lastRespondedChallengeSeqByMacId: [String: UInt32] = [:]
    private var burstInFlightByMacId: [String: Bool] = [:]
    private var burstTargetCountByMacId: [String: Int] = [:]
    private var burstDeadlineByMacId: [String: Date] = [:]
    private var burstSamplesByMacId: [String: [Int]] = [:]
    private var burstTaskByMacId: [String: Task<Void, Never>] = [:]
    private var burstSafetyTaskByMacId: [String: Task<Void, Never>] = [:]
    private var isBroadFallbackScanActive: Bool = false
    private var broadFallbackTimerTask: Task<Void, Never>?
    private var lastConnectAttemptByPeripheralUUID: [UUID: Date] = [:]
    private var broadMatchedPeripheralUUIDs: Set<UUID> = []
    private let motionMonitor = IOSDeviceMotionMonitor()
    private var watchdogTimer: Timer?

    override init() {
        self.customDeviceName = UserDefaults.standard.string(forKey: Self.customDeviceNameKey) ?? ""
        super.init()
        let saved = CompanionKeychain.shared.loadAll()
        self.pairedComputers = saved
        self.selectedComputerId = saved.first?.macId
        for comp in saved {
            liveStates[comp.macId] = ComputerLiveState(statusMessage: "已认主 \(comp.macName)，等待连接...")
            if let uuidStr = comp.peripheralUUIDString, let uuid = UUID(uuidString: uuidStr) {
                macIdByPeripheralUUID[uuid] = comp.macId
            }
        }
        centralManager = CBCentralManager(
            delegate: self,
            queue: .main,
            options: [CBCentralManagerOptionRestoreIdentifierKey: Self.restoreID]
        )
        startWatchdogIfNeeded()
    }

    deinit {
        watchdogTimer?.invalidate()
    }

    /// Called when the iOS app returns to foreground so any silently stalled links self-heal immediately.
    func handleAppDidBecomeActive() {
        startWatchdogIfNeeded()
        runConnectionWatchdogTick()
        ensureAllConnectionsAndScan()
    }

    var selectedComputer: PairedComputerCredential? {
        if let id = selectedComputerId, let found = pairedComputers.first(where: { $0.macId == id }) {
            return found
        }
        return pairedComputers.first
    }

    var selectedLiveState: ComputerLiveState {
        guard let id = selectedComputer?.macId else {
            return ComputerLiveState(statusMessage: globalStatusMessage)
        }
        return liveStates[id] ?? ComputerLiveState()
    }

    var isConnectedToSelected: Bool { selectedLiveState.isConnected }
    var isSelectedLocked: Bool { selectedLiveState.isLocked }

    var bluetoothIssueMessage: String? {
        switch bluetoothState {
        case .poweredOn, .unknown:
            return nil
        case .unauthorized:
            return "未授予「芝麻」蓝牙权限，请前往系统设置开启"
        case .poweredOff:
            return "iPhone 蓝牙已关闭，请先开启系统蓝牙"
        case .resetting:
            return "蓝牙模块正在重置，请稍候..."
        case .unsupported:
            return "当前设备不支持低功耗蓝牙"
        @unknown default:
            return "蓝牙状态异常，请检查系统蓝牙设置"
        }
    }

    func openAppSettings() {
        guard let url = URL(string: UIApplication.openSettingsURLString) else { return }
        UIApplication.shared.open(url)
    }

    func applyScannedQRCode(_ qrText: String) -> Bool {
        guard let payload = QRPairingPayload.decode(from: qrText) else {
            let msg = "暗号码格式无效，请扫描电脑端「芝麻开门」生成的二维码"
            globalStatusMessage = msg
            setScanAlert(msg)
            return false
        }
        guard !payload.isExpired() else {
            let msg = "二维码已过期（请检查电脑与手机系统时间），请重新生成"
            globalStatusMessage = msg
            setScanAlert(msg)
            return false
        }

        let lowerName = payload.macName.lowercased()
        let hint = (lowerName.contains("mac") || lowerName.contains("book") || lowerName.contains("imac")) ? "macOS" : "Windows"

        let credential = PairedComputerCredential(
            macId: payload.macId,
            macName: payload.macName,
            serviceUUID: payload.serviceUUID,
            secretBase64: payload.secretBase64,
            peripheralUUIDString: nil,
            platformHint: hint
        )

        do {
            pairedComputers = try CompanionKeychain.shared.upsert(credential)
            selectedComputerId = credential.macId
            pendingPairingMacId = credential.macId
            pendingPairingStartedAt = Date()
            lastScanAlertMessage = nil
            wrongPeripheralsByMacId.removeValue(forKey: credential.macId)
            clearStaleDiscoveryCaches()
            var flags = pendingFlagsByMacId[credential.macId] ?? []
            flags.insert(.pairingConfirm)
            pendingFlagsByMacId[credential.macId] = flags

            updateLiveState(for: credential.macId) { state in
                state.isConnected = false
                state.statusMessage = "扫码成功！正在搜索 \(payload.macName)..."
            }
            globalStatusMessage = "扫码成功，正在搜索 \(payload.macName)..."

            // Force fresh reconnect and fresh CoreBluetooth scan (resets AllowDuplicates deduplication cache)
            disconnect(macId: credential.macId)
            stopBroadFallbackScan()
            ensureAllConnectionsAndScan(forceRestartScan: true)

            // Windows BT drivers occasionally omit 128-bit UUID from primary 31-byte ADV packets.
            // If not found via service-filtered scan within 3.5s while foreground, fall back to hostname-matched broad scan.
            if hint != "macOS" {
                let targetId = credential.macId
                let targetName = credential.macName
                broadFallbackTimerTask = Task { @MainActor [weak self] in
                    try? await Task.sleep(nanoseconds: 3_500_000_000)
                    guard !Task.isCancelled,
                          let self,
                          self.pendingPairingMacId == targetId,
                          self.peripheralsByMacId[targetId]?.state != .connected,
                          self.peripheralsByMacId[targetId]?.state != .connecting,
                          UIApplication.shared.applicationState == .active else {
                        return
                    }
                    self.isBroadFallbackScanActive = true
                    self.updateLiveState(for: targetId) {
                        $0.statusMessage = "正在深度搜索 \(targetName)（请保持电脑蓝牙开启）..."
                    }
                    self.ensureAllConnectionsAndScan(forceRestartScan: true)
                }
            }
            return true
        } catch {
            let msg = "保存安全凭据失败：\(error.localizedDescription)"
            globalStatusMessage = msg
            setScanAlert(msg)
            return false
        }
    }

    private func setScanAlert(_ message: String) {
        lastScanAlertMessage = message
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 6_000_000_000)
            if self?.lastScanAlertMessage == message {
                self?.lastScanAlertMessage = nil
            }
        }
    }

    private func clearStaleDiscoveryCaches() {
        var activeVerifiedUUIDs: Set<UUID> = []
        for (macId, p) in peripheralsByMacId where p.state == .connected && identityVerifiedByMacId[macId] == true {
            activeVerifiedUUIDs.insert(p.identifier)
        }
        knownRemoteMacIdByPeripheralUUID = knownRemoteMacIdByPeripheralUUID.filter { activeVerifiedUUIDs.contains($0.key) }
        macIdByPeripheralUUID = macIdByPeripheralUUID.filter { activeVerifiedUUIDs.contains($0.key) }
        lastConnectAttemptByPeripheralUUID.removeAll()
        broadMatchedPeripheralUUIDs.removeAll()
    }

    private func stopBroadFallbackScan() {
        broadFallbackTimerTask?.cancel()
        broadFallbackTimerTask = nil
        isBroadFallbackScanActive = false
    }

    func unpairComputer(macId: String) {
        disconnect(macId: macId)
        if let updated = try? CompanionKeychain.shared.delete(macId: macId) {
            pairedComputers = updated
        } else {
            pairedComputers.removeAll { $0.macId == macId }
        }
        liveStates.removeValue(forKey: macId)
        latestChallenges.removeValue(forKey: macId)
        pendingFlagsByMacId.removeValue(forKey: macId)
        wrongPeripheralsByMacId.removeValue(forKey: macId)
        if pendingPairingMacId == macId {
            pendingPairingMacId = nil
            stopBroadFallbackScan()
        }
        clearStaleDiscoveryCaches()
        if selectedComputerId == macId {
            selectedComputerId = pairedComputers.first?.macId
        }
        globalStatusMessage = pairedComputers.isEmpty ? "已解除认主并销毁密钥" : "已解除该电脑认主"
        ensureAllConnectionsAndScan(forceRestartScan: true)
    }

    /// Evaluates iPhone Face ID and dispatches an HMAC-SHA256 signed unlock authorization to the selected computer.
    func triggerFaceIDUnlock() {
        guard let comp = selectedComputer else { return }
        guard liveStates[comp.macId]?.isConnected == true, peripheralsByMacId[comp.macId] != nil else {
            updateLiveState(for: comp.macId) { $0.statusMessage = "当前未连接到 \(comp.macName)，请靠近后重试" }
            ensureAllConnectionsAndScan()
            return
        }

        let context = LAContext()
        var authError: NSError?
        let policy: LAPolicy = context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: &authError)
            ? .deviceOwnerAuthenticationWithBiometrics
            : .deviceOwnerAuthentication

        context.evaluatePolicy(policy, localizedReason: "验证身份以安全解锁 \(comp.macName)") { [weak self] success, error in
            Task { @MainActor in
                guard let self else { return }
                if success {
                    var flags = self.pendingFlagsByMacId[comp.macId] ?? []
                    flags.insert(.faceIDUnlockApproved)
                    self.pendingFlagsByMacId[comp.macId] = flags
                    self.requestFreshChallengeOrReplyNow(for: comp.macId)
                    self.updateLiveState(for: comp.macId) { $0.statusMessage = "面容 ID 已通过，正在发送加密解锁指令..." }
                } else {
                    self.updateLiveState(for: comp.macId) { $0.statusMessage = "身份验证已取消：\(error?.localizedDescription ?? "")" }
                }
            }
        }
    }

    func triggerRemoteLock() {
        guard let comp = selectedComputer else { return }
        guard liveStates[comp.macId]?.isConnected == true, peripheralsByMacId[comp.macId] != nil else {
            updateLiveState(for: comp.macId) { $0.statusMessage = "未连接到 \(comp.macName)" }
            return
        }
        var flags = pendingFlagsByMacId[comp.macId] ?? []
        flags.insert(.remoteLockRequested)
        pendingFlagsByMacId[comp.macId] = flags
        requestFreshChallengeOrReplyNow(for: comp.macId)
        updateLiveState(for: comp.macId) { $0.statusMessage = "已发送远程一键锁屏指令" }
    }

    // MARK: - Multi-Computer BLE Lifecycle

    func ensureAllConnectionsAndScan(forceRestartScan: Bool = false) {
        guard centralManager.state == .poweredOn else { return }
        guard !pairedComputers.isEmpty else {
            centralManager.stopScan()
            stopBroadFallbackScan()
            return
        }

        let serviceUUIDs = Array(Set(pairedComputers.map { CBUUID(string: $0.serviceUUID) }))

        // Catch peripherals already connected to iOS at the OS Bluetooth layer (e.g. paired Windows PCs)
        // which may not appear in scanForPeripherals results while connected.
        let osConnected = centralManager.retrieveConnectedPeripherals(withServices: serviceUUIDs)
        for p in osConnected {
            let alreadyLive = peripheralsByMacId.contains { (id, existing) in
                existing.identifier == p.identifier && existing.state == .connected && identityVerifiedByMacId[id] == true
            }
            if alreadyLive { continue }
            guard let macId = resolveMacId(for: p),
                  let comp = pairedComputers.first(where: { $0.macId == macId }) else {
                continue
            }
            if let existing = peripheralsByMacId[macId],
               existing.identifier == p.identifier,
               existing.state == .connected || existing.state == .connecting {
                continue
            }
            peripheralsByMacId[macId] = p
            macIdByPeripheralUUID[p.identifier] = macId
            connectingStartedAtByMacId[macId] = Date()
            p.delegate = self
            centralManager.connect(p, options: nil)
            updateLiveState(for: macId) { $0.statusMessage = "发现已连蓝牙 \(comp.macName)，正在建立加密链路..." }
        }

        var needsScan = false
        for comp in pairedComputers {
            if let existing = peripheralsByMacId[comp.macId], existing.state == .connected {
                continue
            }
            if let existing = peripheralsByMacId[comp.macId], existing.state == .connecting {
                needsScan = true
                continue
            }
            if let uuidStr = comp.peripheralUUIDString,
               let uuid = UUID(uuidString: uuidStr),
               let known = centralManager.retrievePeripherals(withIdentifiers: [uuid]).first {
                peripheralsByMacId[comp.macId] = known
                macIdByPeripheralUUID[known.identifier] = comp.macId
                connectingStartedAtByMacId[comp.macId] = Date()
                known.delegate = self
                centralManager.connect(known, options: nil)
            }
            needsScan = true
        }

        if needsScan {
            if forceRestartScan && centralManager.isScanning {
                centralManager.stopScan()
            }
            if !centralManager.isScanning {
                let isPairingActive = (pendingPairingMacId != nil)
                let useBroadScan = isBroadFallbackScanActive
                    && isPairingActive
                    && UIApplication.shared.applicationState == .active
                if !useBroadScan {
                    isBroadFallbackScanActive = false
                }
                centralManager.scanForPeripherals(
                    withServices: useBroadScan ? nil : serviceUUIDs,
                    options: [CBCentralManagerScanOptionAllowDuplicatesKey: isPairingActive]
                )
            }
        } else {
            centralManager.stopScan()
            stopBroadFallbackScan()
        }
        startWatchdogIfNeeded()
    }

    private func startWatchdogIfNeeded() {
        guard watchdogTimer == nil else { return }
        watchdogTimer = Timer.scheduledTimer(withTimeInterval: 3.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.runConnectionWatchdogTick()
            }
        }
    }

    private func runConnectionWatchdogTick() {
        guard centralManager.state == .poweredOn else { return }
        guard !pairedComputers.isEmpty else {
            centralManager.stopScan()
            return
        }

        let now = Date()
        var anyDisconnected = false

        for comp in pairedComputers {
            let macId = comp.macId
            guard let p = peripheralsByMacId[macId] else {
                anyDisconnected = true
                continue
            }

            switch p.state {
            case .connected:
                let refDate = lastChallengeReceivedAtByMacId[macId] ?? connectedAtByMacId[macId] ?? now
                let silence = now.timeIntervalSince(refDate)
                if silence >= 12.0 {
                    recoverStaleConnection(
                        for: macId,
                        statusMessage: "连接无心跳响应，正在自动重连 \(comp.macName)..."
                    )
                    anyDisconnected = true
                } else if silence >= 7.0 && didProbeSilenceByMacId[macId] != true {
                    didProbeSilenceByMacId[macId] = true
                    if let ch = challengeChars[macId] {
                        p.readValue(for: ch)
                    }
                    p.discoverServices([CBUUID(string: comp.serviceUUID)])
                }

            case .connecting:
                anyDisconnected = true
                let timeoutSecs: TimeInterval = (macId == pendingPairingMacId) ? 8.0 : 15.0
                if let started = connectingStartedAtByMacId[macId], now.timeIntervalSince(started) >= timeoutSecs {
                    let wasBroadOnly = broadMatchedPeripheralUUIDs.contains(p.identifier)
                    if wasBroadOnly {
                        wrongPeripheralsByMacId[macId, default: []].insert(p.identifier)
                    }
                    let msg = wasBroadOnly
                        ? "未收到 \(comp.macName) 的芝麻服务响应，请检查电脑蓝牙或重启模式服务..."
                        : "连接 \(comp.macName) 建链超时，正在重试..."
                    recoverStaleConnection(
                        for: macId,
                        statusMessage: msg
                    )
                }

            default:
                anyDisconnected = true
            }
        }

        if anyDisconnected && !centralManager.isScanning {
            ensureAllConnectionsAndScan()
        }
    }

    private func recoverStaleConnection(for macId: String, statusMessage: String) {
        challengeChars.removeValue(forKey: macId)
        responseChars.removeValue(forKey: macId)
        statusChars.removeValue(forKey: macId)
        latestChallenges.removeValue(forKey: macId)
        connectedAtByMacId.removeValue(forKey: macId)
        connectingStartedAtByMacId.removeValue(forKey: macId)
        lastChallengeReceivedAtByMacId.removeValue(forKey: macId)
        didProbeSilenceByMacId.removeValue(forKey: macId)
        serviceRediscoverAttemptsByMacId.removeValue(forKey: macId)

        updateLiveState(for: macId) {
            $0.isConnected = false
            $0.statusMessage = statusMessage
        }

        if let p = peripheralsByMacId.removeValue(forKey: macId) {
            centralManager.cancelPeripheralConnection(p)
        }

        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 600_000_000)
            self?.ensureAllConnectionsAndScan()
        }
    }

    private func disconnect(macId: String) {
        if let p = peripheralsByMacId.removeValue(forKey: macId) {
            macIdByPeripheralUUID.removeValue(forKey: p.identifier)
            centralManager.cancelPeripheralConnection(p)
        }
        challengeChars.removeValue(forKey: macId)
        responseChars.removeValue(forKey: macId)
        statusChars.removeValue(forKey: macId)
        latestChallenges.removeValue(forKey: macId)
        connectedAtByMacId.removeValue(forKey: macId)
        connectingStartedAtByMacId.removeValue(forKey: macId)
        lastChallengeReceivedAtByMacId.removeValue(forKey: macId)
        didProbeSilenceByMacId.removeValue(forKey: macId)
        serviceRediscoverAttemptsByMacId.removeValue(forKey: macId)
        identityVerifiedByMacId.removeValue(forKey: macId)
        hasSentInitialResponseByMacId.removeValue(forKey: macId)
        lastRespondedChallengeSeqByMacId.removeValue(forKey: macId)
        cancelRssiBurst(for: macId)
        syncMotionMonitorLifecycle()
        updateLiveState(for: macId) { $0.isConnected = false }
    }

    private func cancelRssiBurst(for macId: String) {
        burstTaskByMacId.removeValue(forKey: macId)?.cancel()
        burstSafetyTaskByMacId.removeValue(forKey: macId)?.cancel()
        burstInFlightByMacId[macId] = false
        burstSamplesByMacId.removeValue(forKey: macId)
        burstTargetCountByMacId.removeValue(forKey: macId)
        burstDeadlineByMacId.removeValue(forKey: macId)
    }

    private func finishRssiBurstAndRespond(for macId: String) {
        let samples = burstSamplesByMacId[macId] ?? []
        let aggregated = RSSIFilter.aggregateBurst(samples, allowPositiveCloseRange: true)
        cancelRssiBurst(for: macId)
        if let rssi = aggregated {
            sendSignedResponse(for: macId, usingRSSI: rssi)
        }
    }

    private func syncMotionMonitorLifecycle() {
        let anyActive = peripheralsByMacId.contains { (macId, p) in
            p.state == .connected && identityVerifiedByMacId[macId] == true
        }
        if anyActive {
            motionMonitor.start()
        } else {
            motionMonitor.stop()
        }
    }

    private func requestFreshChallengeOrReplyNow(for macId: String) {
        guard let p = peripheralsByMacId[macId], p.state == .connected else { return }
        if let ch = challengeChars[macId] {
            p.readValue(for: ch)
        } else {
            p.readRSSI()
        }
    }

    private func sendSignedResponse(for macId: String, usingRSSI rssi: Int) {
        guard let comp = pairedComputers.first(where: { $0.macId == macId }),
              let secret = comp.secretData,
              let challenge = latestChallenges[macId],
              lastRespondedChallengeSeqByMacId[macId] != challenge.sequence,
              let p = peripheralsByMacId[macId],
              let respChar = responseChars[macId],
              p.state == .connected else {
            return
        }

        lastRespondedChallengeSeqByMacId[macId] = challenge.sequence
        hasSentInitialResponseByMacId[macId] = true
        var flags: ResponseFlags = [.heartbeat]
        if let queued = pendingFlagsByMacId.removeValue(forKey: macId) {
            flags.formUnion(queued)
        }
        flags.formUnion(motionMonitor.currentMotionFlags())

        let trimmedCustom = customDeviceName.trimmingCharacters(in: .whitespacesAndNewlines)
        let phoneName = trimmedCustom.isEmpty ? UIDevice.current.name : trimmedCustom

        let signedData = SuoCryptoAuth.signResponse(
            challenge: challenge,
            rssi: rssi,
            flags: flags,
            phoneName: phoneName,
            macID: comp.macId,
            secret: secret
        )

        let canFitWithoutResponse = respChar.properties.contains(.writeWithoutResponse)
            && p.maximumWriteValueLength(for: .withoutResponse) >= signedData.count
        let writeType: CBCharacteristicWriteType = canFitWithoutResponse
            ? .withoutResponse
            : .withResponse
        p.writeValue(signedData, for: respChar, type: writeType)

        if flags.contains(.pairingConfirm), pendingPairingMacId == macId {
            pendingPairingMacId = nil
            stopBroadFallbackScan()
            // Drop back to low-power service-filtered scan (or stop if all computers are connected)
            ensureAllConnectionsAndScan(forceRestartScan: true)
        }

        updateLiveState(for: macId) { state in
            state.lastRSSI = rssi
            state.lastHeartbeatAt = Date()
            if flags.contains(.pairingConfirm) {
                state.statusMessage = "已成功与 \(comp.macName) 完成双向安全认主！"
            } else if flags.contains(.faceIDUnlockApproved) {
                state.statusMessage = "已通过面容 ID 向 \(comp.macName) 发送解锁指令"
            } else {
                state.statusMessage = "已加密连接 \(comp.macName)（实时 \(rssi) dBm）"
            }
        }
    }

    private func resolveMacId(for peripheral: CBPeripheral, advertisementData: [String: Any]? = nil) -> String? {
        // 0. Exact identity learned previously from StatusChar (immune to multi-PC collisions!)
        if let verifiedRemoteId = knownRemoteMacIdByPeripheralUUID[peripheral.identifier] {
            return pairedComputers.first(where: { $0.macId.caseInsensitiveCompare(verifiedRemoteId) == .orderedSame })?.macId
        }

        func isBlacklisted(_ macId: String) -> Bool {
            wrongPeripheralsByMacId[macId]?.contains(peripheral.identifier) == true
        }

        // 1. Direct active or persisted peripheral UUID match
        if let known = macIdByPeripheralUUID[peripheral.identifier],
           !isBlacklisted(known),
           pairedComputers.contains(where: { $0.macId == known }) {
            return known
        }
        if let bySavedUUID = pairedComputers.first(where: {
            $0.peripheralUUIDString == peripheral.identifier.uuidString && !isBlacklisted($0.macId)
        }) {
            return bySavedUUID.macId
        }

        // 2. Match explicit "Suo-XXXX" advertisement prefix (macOS GATT Server)
        let advName = (advertisementData?[CBAdvertisementDataLocalNameKey] as? String) ?? peripheral.name ?? ""
        if advName.hasPrefix("Suo-") {
            if let byPrefix = pairedComputers.first(where: { advName == "Suo-\($0.macId.prefix(4))" }) {
                return byPrefix.macId
            }
            return nil
        }

        // 3. Newly scanned pending computer (handles Windows GATT Server which omits custom "Suo-" local name).
        // For macOS targets, hold off non-"Suo-" fallback for 4s so a nearby Windows PC cannot hijack MacBook QR pairing.
        if let pending = pendingPairingMacId,
           !isBlacklisted(pending),
           let pendingComp = pairedComputers.first(where: { $0.macId == pending }),
           peripheralsByMacId[pending]?.state != .connected {
            let elapsed = pendingPairingStartedAt.map { Date().timeIntervalSince($0) } ?? 99.0
            let waitForSuoPrefix = (pendingComp.platformHint == "macOS" && elapsed < 4.0)
            if !waitForSuoPrefix {
                return pending
            }
        }

        // 4. Fallback: match by PC Bluetooth name or any currently unbound disconnected computer.
        // macOS always advertises "Suo-XXXX", so when multiple computers are paired, prefer non-macOS entries for non-"Suo-" ads.
        if !advName.isEmpty,
           let byName = pairedComputers.first(where: {
               $0.macName.caseInsensitiveCompare(advName) == .orderedSame && !isBlacklisted($0.macId)
           }) {
            return byName.macId
        }
        let unboundDisconnected = pairedComputers.filter {
            $0.peripheralUUIDString == nil && !isBlacklisted($0.macId) && peripheralsByMacId[$0.macId]?.state != .connected
        }
        if pairedComputers.count > 1,
           let nonMac = unboundDisconnected.first(where: { $0.platformHint != "macOS" }) {
            return nonMac.macId
        }
        return unboundDisconnected.first?.macId
    }

    private func updateLiveState(for macId: String, mutate: (inout ComputerLiveState) -> Void) {
        var current = liveStates[macId] ?? ComputerLiveState()
        mutate(&current)
        liveStates[macId] = current
    }
}

// MARK: - CBCentralManagerDelegate & CBPeripheralDelegate

extension CompanionBLEClient: CBCentralManagerDelegate, CBPeripheralDelegate {
    nonisolated func centralManager(_ central: CBCentralManager, willRestoreState dict: [String: Any]) {
        let restoredPeripherals = dict[CBCentralManagerRestoredStatePeripheralsKey] as? [CBPeripheral] ?? []
        Task { @MainActor in
            for p in restoredPeripherals {
                guard let macId = self.resolveMacId(for: p) else { continue }
                self.peripheralsByMacId[macId] = p
                self.macIdByPeripheralUUID[p.identifier] = macId
                p.delegate = self
                if p.state == .connected {
                    self.connectedAtByMacId[macId] = Date()
                    self.didProbeSilenceByMacId[macId] = false
                    self.updateLiveState(for: macId) { $0.isConnected = true }
                    p.discoverServices([CBUUID(string: SuoGATTConstants.serviceUUIDString)])
                }
            }
            self.startWatchdogIfNeeded()
        }
    }

    nonisolated func centralManagerDidUpdateState(_ central: CBCentralManager) {
        let newState = central.state
        Task { @MainActor in
            self.bluetoothState = newState
            if newState == .poweredOn {
                self.ensureAllConnectionsAndScan()
            } else {
                let issueMsg = self.bluetoothIssueMessage ?? "请检查系统蓝牙设置"
                for comp in self.pairedComputers {
                    self.updateLiveState(for: comp.macId) {
                        $0.isConnected = false
                        $0.statusMessage = issueMsg
                    }
                }
            }
        }
    }

    nonisolated func centralManager(
        _ central: CBCentralManager,
        didDiscover peripheral: CBPeripheral,
        advertisementData: [String: Any],
        rssi RSSI: NSNumber
    ) {
        Task { @MainActor in
            let isConnectable = (advertisementData[CBAdvertisementDataIsConnectable] as? NSNumber)?.boolValue ?? true
            guard isConnectable else { return }

            let advName = ((advertisementData[CBAdvertisementDataLocalNameKey] as? String) ?? peripheral.name ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let targetSvcUUID = CBUUID(string: SuoGATTConstants.serviceUUIDString)
            let advServices = (advertisementData[CBAdvertisementDataServiceUUIDsKey] as? [CBUUID] ?? [])
                + (advertisementData[CBAdvertisementDataOverflowServiceUUIDsKey] as? [CBUUID] ?? [])
            let advertisesOurService = advServices.contains(targetSvcUUID)

            if self.isBroadFallbackScanActive {
                if !advertisesOurService {
                    guard let pendingId = self.pendingPairingMacId,
                          let pendingComp = self.pairedComputers.first(where: { $0.macId == pendingId && $0.platformHint != "macOS" }),
                          self.wrongPeripheralsByMacId[pendingId]?.contains(peripheral.identifier) != true else {
                        return
                    }
                    let targetName = pendingComp.macName.trimmingCharacters(in: .whitespacesAndNewlines)
                    let nameMatches = !advName.isEmpty && !targetName.isEmpty && (
                        advName.caseInsensitiveCompare(targetName) == .orderedSame
                        || (advName.count >= 4 && targetName.localizedCaseInsensitiveContains(advName))
                        || (targetName.count >= 4 && advName.localizedCaseInsensitiveContains(targetName))
                    )
                    guard nameMatches else { return }
                }
            }

            guard let macId = self.resolveMacId(for: peripheral, advertisementData: advertisementData),
                  let comp = self.pairedComputers.first(where: { $0.macId == macId }) else {
                return
            }
            let isExplicitMacMatch = advName == "Suo-\(macId.prefix(4))"

            // Prevent two different paired computer slots from connecting to the same BLE peripheral simultaneously,
            // while allowing a freshly scanned pending computer to take over a stale non-verified slot (e.g. reinstalled Windows).
            if let conflictingMacId = self.peripheralsByMacId.first(where: {
                $0.key != macId && $0.value.identifier == peripheral.identifier
            })?.key {
                let conflictIsLive = (self.peripheralsByMacId[conflictingMacId]?.state == .connected)
                    && (self.identityVerifiedByMacId[conflictingMacId] == true)
                if isExplicitMacMatch || (macId == self.pendingPairingMacId && !conflictIsLive) {
                    self.disconnect(macId: conflictingMacId)
                } else {
                    return
                }
            }

            if let existing = self.peripheralsByMacId[macId],
               existing.identifier == peripheral.identifier,
               existing.state == .connected || existing.state == .connecting {
                return
            }

            // Throttle repeated AllowDuplicates discoveries for the same peripheral
            let now = Date()
            if let lastTry = self.lastConnectAttemptByPeripheralUUID[peripheral.identifier],
               now.timeIntervalSince(lastTry) < 2.5 {
                return
            }
            self.lastConnectAttemptByPeripheralUUID[peripheral.identifier] = now

            if advertisesOurService {
                self.broadMatchedPeripheralUUIDs.remove(peripheral.identifier)
            } else {
                self.broadMatchedPeripheralUUIDs.insert(peripheral.identifier)
            }

            self.peripheralsByMacId[macId] = peripheral
            self.macIdByPeripheralUUID[peripheral.identifier] = macId
            self.connectingStartedAtByMacId[macId] = now
            peripheral.delegate = self
            central.connect(peripheral, options: nil)
            let connectText = advertisesOurService
                ? "发现 \(comp.macName) 服务广播，正在建立加密链路..."
                : "发现 \(comp.macName)（未含服务 UUID），正在尝试建链..."
            self.updateLiveState(for: macId) { $0.statusMessage = connectText }
        }
    }

    nonisolated func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        Task { @MainActor in
            guard let macId = self.resolveMacId(for: peripheral) else { return }
            self.peripheralsByMacId[macId] = peripheral
            self.macIdByPeripheralUUID[peripheral.identifier] = macId
            self.connectedAtByMacId[macId] = Date()
            self.connectingStartedAtByMacId.removeValue(forKey: macId)
            self.lastChallengeReceivedAtByMacId.removeValue(forKey: macId)
            self.didProbeSilenceByMacId[macId] = false
            self.serviceRediscoverAttemptsByMacId[macId] = 0
            self.identityVerifiedByMacId[macId] = false
            peripheral.delegate = self
            self.updateLiveState(for: macId) { $0.statusMessage = "已发现设备，正在核验电脑身份..." }

            let svcUUID = CBUUID(
                string: self.pairedComputers.first(where: { $0.macId == macId })?.serviceUUID
                    ?? SuoGATTConstants.serviceUUIDString
            )
            peripheral.discoverServices([svcUUID])
        }
    }

    nonisolated func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        Task { @MainActor in
            if let macId = self.macIdByPeripheralUUID[peripheral.identifier] ?? self.resolveMacId(for: peripheral) {
                self.connectingStartedAtByMacId.removeValue(forKey: macId)
                if self.peripheralsByMacId[macId]?.identifier == peripheral.identifier {
                    self.peripheralsByMacId.removeValue(forKey: macId)
                }
                self.updateLiveState(for: macId) {
                    $0.isConnected = false
                    $0.statusMessage = "连接未完成，正在自动重试..."
                }
            }
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            self.ensureAllConnectionsAndScan()
        }
    }

    nonisolated func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        Task { @MainActor in
            guard let macId = self.macIdByPeripheralUUID[peripheral.identifier]
                ?? self.resolveMacId(for: peripheral) else {
                return
            }
            self.challengeChars.removeValue(forKey: macId)
            self.responseChars.removeValue(forKey: macId)
            self.statusChars.removeValue(forKey: macId)
            self.latestChallenges.removeValue(forKey: macId)
            self.connectedAtByMacId.removeValue(forKey: macId)
            self.connectingStartedAtByMacId.removeValue(forKey: macId)
            self.lastChallengeReceivedAtByMacId.removeValue(forKey: macId)
            self.didProbeSilenceByMacId.removeValue(forKey: macId)
            self.serviceRediscoverAttemptsByMacId.removeValue(forKey: macId)
            self.identityVerifiedByMacId.removeValue(forKey: macId)
            self.hasSentInitialResponseByMacId.removeValue(forKey: macId)
            self.lastRespondedChallengeSeqByMacId.removeValue(forKey: macId)
            self.cancelRssiBurst(for: macId)
            self.syncMotionMonitorLifecycle()

            if let comp = self.pairedComputers.first(where: { $0.macId == macId }) {
                self.updateLiveState(for: macId) {
                    $0.isConnected = false
                    $0.statusMessage = "已断开 \(comp.macName)，靠近或软件重启后自动重连..."
                }
                // Re-arm hardware background auto-connect!
                self.peripheralsByMacId[macId] = peripheral
                self.connectingStartedAtByMacId[macId] = Date()
                peripheral.delegate = self
                central.connect(peripheral, options: nil)
                self.ensureAllConnectionsAndScan()
            }
        }
    }

    /// Fires when the Mac/Windows app quits or restarts and tears down / recreates its GATT service
    /// while the OS-level BLE ACL connection remains alive.
    nonisolated func peripheral(_ peripheral: CBPeripheral, didModifyServices invalidatedServices: [CBService]) {
        let affectsOurService = invalidatedServices.isEmpty || invalidatedServices.contains {
            $0.uuid.uuidString.uppercased() == SuoGATTConstants.serviceUUIDString
        }
        guard affectsOurService else { return }

        Task { @MainActor in
            guard let macId = self.macIdByPeripheralUUID[peripheral.identifier]
                ?? self.resolveMacId(for: peripheral),
                  let comp = self.pairedComputers.first(where: { $0.macId == macId }) else {
                return
            }
            self.challengeChars.removeValue(forKey: macId)
            self.responseChars.removeValue(forKey: macId)
            self.statusChars.removeValue(forKey: macId)
            self.latestChallenges.removeValue(forKey: macId)
            self.lastChallengeReceivedAtByMacId.removeValue(forKey: macId)
            self.didProbeSilenceByMacId[macId] = false
            self.serviceRediscoverAttemptsByMacId[macId] = 0
            self.identityVerifiedByMacId.removeValue(forKey: macId)

            self.updateLiveState(for: macId) {
                $0.isConnected = false
                $0.statusMessage = "检测到 \(comp.macName) 服务重启，正在重新连接..."
            }

            let svcUUID = CBUUID(string: comp.serviceUUID)
            try? await Task.sleep(nanoseconds: 450_000_000)
            if self.peripheralsByMacId[macId]?.identifier == peripheral.identifier,
               peripheral.state == .connected {
                peripheral.discoverServices([svcUUID])
            } else {
                self.ensureAllConnectionsAndScan()
            }
        }
    }

    nonisolated func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        let services = peripheral.services ?? []
        let targetUUIDs = [
            CBUUID(string: SuoGATTConstants.challengeCharUUIDString),
            CBUUID(string: SuoGATTConstants.responseCharUUIDString),
            CBUUID(string: SuoGATTConstants.statusCharUUIDString)
        ]
        let matching = services.filter { $0.uuid.uuidString.uppercased() == SuoGATTConstants.serviceUUIDString }

        if error == nil, !matching.isEmpty {
            Task { @MainActor in
                if let macId = self.macIdByPeripheralUUID[peripheral.identifier] {
                    self.serviceRediscoverAttemptsByMacId[macId] = 0
                }
            }
            for svc in matching {
                peripheral.discoverCharacteristics(targetUUIDs, for: svc)
            }
            return
        }

        // Computer app may currently be mid-restart: retry discovery a few times, then cycle connection & scan
        Task { @MainActor in
            guard let macId = self.macIdByPeripheralUUID[peripheral.identifier]
                ?? self.resolveMacId(for: peripheral),
                  let comp = self.pairedComputers.first(where: { $0.macId == macId }) else {
                return
            }
            let attempts = (self.serviceRediscoverAttemptsByMacId[macId] ?? 0) + 1
            self.serviceRediscoverAttemptsByMacId[macId] = attempts

            if attempts <= 3 && peripheral.state == .connected {
                let svcUUID = CBUUID(string: comp.serviceUUID)
                try? await Task.sleep(nanoseconds: 1_500_000_000)
                if self.peripheralsByMacId[macId]?.identifier == peripheral.identifier,
                   peripheral.state == .connected,
                   self.challengeChars[macId] == nil {
                    peripheral.discoverServices([svcUUID])
                }
            } else {
                self.recoverStaleConnection(
                    for: macId,
                    statusMessage: "等待 \(comp.macName) 启动后自动重连..."
                )
            }
        }
    }

    nonisolated func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        let chars = service.characteristics ?? []
        Task { @MainActor in
            guard let macId = self.macIdByPeripheralUUID[peripheral.identifier] else { return }
            if error != nil {
                if let comp = self.pairedComputers.first(where: { $0.macId == macId }) {
                    self.recoverStaleConnection(for: macId, statusMessage: "正在刷新 \(comp.macName) 连接...")
                }
                return
            }
            var foundChallenge = false
            var foundResponse = false
            var foundStatus: CBCharacteristic?
            for ch in chars {
                switch ch.uuid.uuidString.uppercased() {
                case SuoGATTConstants.challengeCharUUIDString:
                    self.challengeChars[macId] = ch
                    foundChallenge = true
                case SuoGATTConstants.responseCharUUIDString:
                    self.responseChars[macId] = ch
                    foundResponse = true
                case SuoGATTConstants.statusCharUUIDString:
                    self.statusChars[macId] = ch
                    foundStatus = ch
                default:
                    break
                }
            }
            if foundChallenge && foundResponse {
                self.connectedAtByMacId[macId] = Date()
                self.didProbeSilenceByMacId[macId] = false
                self.serviceRediscoverAttemptsByMacId[macId] = 0
                if let st = foundStatus {
                    // Verify computer identity from StatusChar BEFORE subscribing & signing challenges!
                    peripheral.readValue(for: st)
                } else {
                    self.activateVerifiedSession(for: macId, peripheral: peripheral)
                }
            }
        }
    }

    private func activateVerifiedSession(for macId: String, peripheral: CBPeripheral) {
        guard identityVerifiedByMacId[macId] != true else { return }
        identityVerifiedByMacId[macId] = true
        syncMotionMonitorLifecycle()
        updateLiveState(for: macId) { $0.isConnected = true }

        if var comp = pairedComputers.first(where: { $0.macId == macId }),
           comp.peripheralUUIDString != peripheral.identifier.uuidString {
            comp.peripheralUUIDString = peripheral.identifier.uuidString
            if let updated = try? CompanionKeychain.shared.upsert(comp) {
                pairedComputers = updated
            }
        }

        if let ch = challengeChars[macId] {
            peripheral.setNotifyValue(true, for: ch)
            peripheral.readValue(for: ch)
        }
        if let st = statusChars[macId] {
            peripheral.setNotifyValue(true, for: st)
        }

        let allVerified = pairedComputers.allSatisfy {
            peripheralsByMacId[$0.macId]?.state == .connected && identityVerifiedByMacId[$0.macId] == true
        }
        if allVerified {
            centralManager.stopScan()
        }
    }

    nonisolated func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?) {
        guard error != nil,
              characteristic.uuid.uuidString.uppercased() == SuoGATTConstants.challengeCharUUIDString else {
            return
        }
        Task { @MainActor in
            guard let macId = self.macIdByPeripheralUUID[peripheral.identifier],
                  let comp = self.pairedComputers.first(where: { $0.macId == macId }) else {
                return
            }
            self.recoverStaleConnection(for: macId, statusMessage: "安全订阅已失效，正在自动重连 \(comp.macName)...")
        }
    }

    nonisolated func peripheral(_ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?) {
        guard error != nil,
              characteristic.uuid.uuidString.uppercased() == SuoGATTConstants.responseCharUUIDString else {
            return
        }
        Task { @MainActor in
            guard let macId = self.macIdByPeripheralUUID[peripheral.identifier],
                  let comp = self.pairedComputers.first(where: { $0.macId == macId }) else {
                return
            }
            self.recoverStaleConnection(for: macId, statusMessage: "通信句柄已过期，正在自动重连 \(comp.macName)...")
        }
    }

    nonisolated func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        guard error == nil, let data = characteristic.value else { return }
        let uuidStr = characteristic.uuid.uuidString.uppercased()

        Task { @MainActor in
            guard let macId = self.macIdByPeripheralUUID[peripheral.identifier] else { return }
            if uuidStr == SuoGATTConstants.statusCharUUIDString {
                if let parsed = StatusPayload.decode(data) {
                    if let remoteId = parsed.macID {
                        self.knownRemoteMacIdByPeripheralUUID[peripheral.identifier] = remoteId
                        if remoteId.caseInsensitiveCompare(macId) != .orderedSame {
                            // Connected to a different OpenSesame computer on the same desk!
                            self.wrongPeripheralsByMacId[macId, default: []].insert(peripheral.identifier)
                            if var comp = self.pairedComputers.first(where: { $0.macId == macId }),
                               comp.peripheralUUIDString == peripheral.identifier.uuidString {
                                comp.peripheralUUIDString = nil
                                if let updated = try? CompanionKeychain.shared.upsert(comp) {
                                    self.pairedComputers = updated
                                }
                            }
                            let targetName = self.pairedComputers.first(where: { $0.macId == macId })?.macName ?? "电脑"
                            self.disconnect(macId: macId)
                            self.updateLiveState(for: macId) {
                                $0.isConnected = false
                                $0.statusMessage = "跳过附近其他电脑，继续搜索 \(targetName)..."
                            }
                            self.ensureAllConnectionsAndScan()
                            return
                        }
                    }
                    self.updateLiveState(for: macId) { $0.isLocked = parsed.isScreenLocked }
                    self.activateVerifiedSession(for: macId, peripheral: peripheral)
                }
                return
            }

            if uuidStr == SuoGATTConstants.challengeCharUUIDString,
               let challenge = ChallengePacket.decode(data) {
                self.latestChallenges[macId] = challenge
                self.lastChallengeReceivedAtByMacId[macId] = Date()
                self.didProbeSilenceByMacId[macId] = false
                self.updateLiveState(for: macId) {
                    $0.isConnected = true
                    $0.isLocked = challenge.flags.contains(.macScreenLocked)
                }

                // Starvation-free multi-channel burst sampling:
                // - Initial handshake, urgent Face ID / remote lock, or 0.75s high-freq mode: 1 instant read
                // - Calm seated 2.2s mode: up to 3 reads x 35ms capped by a hard 320ms wall-clock deadline
                let queued = self.pendingFlagsByMacId[macId] ?? []
                let isUrgent = queued.contains(.faceIDUnlockApproved)
                    || queued.contains(.remoteLockRequested)
                    || queued.contains(.pairingConfirm)
                let highFreq = challenge.flags.contains(.highFrequencyMode) || challenge.flags.contains(.macScreenLocked)

                if self.burstInFlightByMacId[macId] == true {
                    if isUrgent, !(self.burstSamplesByMacId[macId]?.isEmpty ?? true) {
                        self.finishRssiBurstAndRespond(for: macId)
                    }
                    return
                }

                let useSeatedBurst = (self.hasSentInitialResponseByMacId[macId] == true) && !isUrgent && !highFreq
                self.cancelRssiBurst(for: macId)
                self.burstInFlightByMacId[macId] = true
                self.burstTargetCountByMacId[macId] = useSeatedBurst ? 3 : 1
                self.burstDeadlineByMacId[macId] = Date().addingTimeInterval(useSeatedBurst ? 0.38 : 0.0)
                self.burstSamplesByMacId[macId] = []

                self.burstSafetyTaskByMacId[macId] = Task { @MainActor [weak self] in
                    try? await Task.sleep(nanoseconds: 750_000_000)
                    guard !Task.isCancelled, let self, self.burstInFlightByMacId[macId] == true else { return }
                    self.finishRssiBurstAndRespond(for: macId)
                }

                peripheral.readRSSI()
            }
        }
    }

    nonisolated func peripheral(_ peripheral: CBPeripheral, didReadRSSI RSSI: NSNumber, error: Error?) {
        let value = RSSI.intValue
        let hasError = (error != nil)
        Task { @MainActor in
            guard let macId = self.macIdByPeripheralUUID[peripheral.identifier],
                  self.burstInFlightByMacId[macId] == true else {
                return
            }
            if !hasError && RSSIFilter.isValidRSSI(value, allowPositiveCloseRange: true) {
                self.burstSamplesByMacId[macId, default: []].append(value)
            }

            let targetCount = self.burstTargetCountByMacId[macId] ?? 1
            let samples = self.burstSamplesByMacId[macId] ?? []
            let withinBudget = self.burstDeadlineByMacId[macId].map { Date() < $0 } ?? false

            if !hasError && self.burstInFlightByMacId[macId] == true && withinBudget && samples.count < targetCount && peripheral.state == .connected {
                self.burstTaskByMacId[macId]?.cancel()
                self.burstTaskByMacId[macId] = Task { @MainActor [weak self] in
                    try? await Task.sleep(nanoseconds: 35_000_000)
                    guard !Task.isCancelled,
                          let self,
                          self.burstInFlightByMacId[macId] == true,
                          self.peripheralsByMacId[macId]?.identifier == peripheral.identifier,
                          peripheral.state == .connected else {
                        return
                    }
                    if let deadline = self.burstDeadlineByMacId[macId], Date() >= deadline, !(self.burstSamplesByMacId[macId]?.isEmpty ?? true) {
                        self.finishRssiBurstAndRespond(for: macId)
                    } else {
                        peripheral.readRSSI()
                    }
                }
            } else {
                self.finishRssiBurstAndRespond(for: macId)
            }
        }
    }
}
