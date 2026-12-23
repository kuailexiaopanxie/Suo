import CoreBluetooth
import Foundation
import LocalAuthentication
import SuoCore
import UIKit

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

    func applyScannedQRCode(_ qrText: String) -> Bool {
        guard let payload = QRPairingPayload.decode(from: qrText) else {
            globalStatusMessage = "暗号码格式无效，请扫描电脑端「芝麻开门」生成的二维码"
            return false
        }
        guard !payload.isExpired() else {
            globalStatusMessage = "二维码已过期，请在电脑端点击重新生成"
            return false
        }

        let lowerName = payload.macName.lowercased()
        let hint = (lowerName.contains("mac") || lowerName.contains("book") || lowerName.contains("imac")) ? "macOS" : "Windows"

        let existingUUID = pairedComputers.first(where: { $0.macId == payload.macId })?.peripheralUUIDString
        let credential = PairedComputerCredential(
            macId: payload.macId,
            macName: payload.macName,
            serviceUUID: payload.serviceUUID,
            secretBase64: payload.secretBase64,
            peripheralUUIDString: existingUUID,
            platformHint: hint
        )

        do {
            pairedComputers = try CompanionKeychain.shared.upsert(credential)
            selectedComputerId = credential.macId
            pendingPairingMacId = credential.macId
            var flags = pendingFlagsByMacId[credential.macId] ?? []
            flags.insert(.pairingConfirm)
            pendingFlagsByMacId[credential.macId] = flags

            updateLiveState(for: credential.macId) { state in
                state.statusMessage = "扫码成功！正在连接 \(payload.macName) 完成安全握手..."
            }
            globalStatusMessage = "扫码成功，正在连接 \(payload.macName)..."

            // Force fresh reconnect to this computer so it immediately receives pairingConfirm
            disconnect(macId: credential.macId)
            ensureAllConnectionsAndScan()
            return true
        } catch {
            globalStatusMessage = "保存安全凭据失败：\(error.localizedDescription)"
            return false
        }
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
        if pendingPairingMacId == macId { pendingPairingMacId = nil }
        if selectedComputerId == macId {
            selectedComputerId = pairedComputers.first?.macId
        }
        globalStatusMessage = pairedComputers.isEmpty ? "已解除认主并销毁密钥" : "已解除该电脑认主"
        ensureAllConnectionsAndScan()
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

    func ensureAllConnectionsAndScan() {
        guard centralManager.state == .poweredOn else { return }
        guard !pairedComputers.isEmpty else {
            centralManager.stopScan()
            return
        }

        var needsScan = false
        for comp in pairedComputers {
            if let existing = peripheralsByMacId[comp.macId], existing.state == .connected {
                continue
            }
            if let uuidStr = comp.peripheralUUIDString,
               let uuid = UUID(uuidString: uuidStr),
               let known = centralManager.retrievePeripherals(withIdentifiers: [uuid]).first {
                peripheralsByMacId[comp.macId] = known
                macIdByPeripheralUUID[known.identifier] = comp.macId
                known.delegate = self
                centralManager.connect(known, options: nil)
            }
            needsScan = true
        }

        if needsScan {
            let serviceUUIDs = Array(Set(pairedComputers.map { CBUUID(string: $0.serviceUUID) }))
            centralManager.scanForPeripherals(
                withServices: serviceUUIDs,
                options: [CBCentralManagerScanOptionAllowDuplicatesKey: false]
            )
        } else {
            centralManager.stopScan()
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
        updateLiveState(for: macId) { $0.isConnected = false }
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
              let p = peripheralsByMacId[macId],
              let respChar = responseChars[macId],
              p.state == .connected else {
            return
        }

        var flags: ResponseFlags = [.heartbeat]
        if let queued = pendingFlagsByMacId.removeValue(forKey: macId) {
            flags.formUnion(queued)
        }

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

        let writeType: CBCharacteristicWriteType = respChar.properties.contains(.writeWithoutResponse)
            ? .withoutResponse
            : .withResponse
        p.writeValue(signedData, for: respChar, type: writeType)

        if flags.contains(.pairingConfirm), pendingPairingMacId == macId {
            pendingPairingMacId = nil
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
        // 1. Direct active or persisted peripheral UUID match
        if let known = macIdByPeripheralUUID[peripheral.identifier],
           pairedComputers.contains(where: { $0.macId == known }) {
            return known
        }
        if let bySavedUUID = pairedComputers.first(where: { $0.peripheralUUIDString == peripheral.identifier.uuidString }) {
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

        // 3. Newly scanned pending computer (handles Windows GATT Server which omits custom "Suo-" local name)
        if let pending = pendingPairingMacId,
           pairedComputers.contains(where: { $0.macId == pending }),
           peripheralsByMacId[pending]?.state != .connected {
            return pending
        }

        // 4. Fallback: match by PC Bluetooth name or any currently unbound disconnected computer
        if !advName.isEmpty,
           let byName = pairedComputers.first(where: { $0.macName.caseInsensitiveCompare(advName) == .orderedSame }) {
            return byName.macId
        }
        return pairedComputers.first(where: { $0.peripheralUUIDString == nil && peripheralsByMacId[$0.macId]?.state != .connected })?.macId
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
                    self.updateLiveState(for: macId) { $0.isConnected = true }
                    p.discoverServices([CBUUID(string: SuoGATTConstants.serviceUUIDString)])
                }
            }
        }
    }

    nonisolated func centralManagerDidUpdateState(_ central: CBCentralManager) {
        let newState = central.state
        Task { @MainActor in
            self.bluetoothState = newState
            if newState == .poweredOn {
                self.ensureAllConnectionsAndScan()
            } else {
                for comp in self.pairedComputers {
                    self.updateLiveState(for: comp.macId) {
                        $0.isConnected = false
                        $0.statusMessage = "请开启 iPhone 蓝牙"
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
            guard let macId = self.resolveMacId(for: peripheral, advertisementData: advertisementData),
                  let comp = self.pairedComputers.first(where: { $0.macId == macId }) else {
                return
            }
            if let existing = self.peripheralsByMacId[macId],
               existing.identifier == peripheral.identifier,
               existing.state == .connected || existing.state == .connecting {
                return
            }

            self.peripheralsByMacId[macId] = peripheral
            self.macIdByPeripheralUUID[peripheral.identifier] = macId
            peripheral.delegate = self
            central.connect(peripheral, options: nil)
            self.updateLiveState(for: macId) { $0.statusMessage = "发现 \(comp.macName)，正在建立加密链路..." }
        }
    }

    nonisolated func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        Task { @MainActor in
            guard let macId = self.resolveMacId(for: peripheral) else { return }
            self.peripheralsByMacId[macId] = peripheral
            self.macIdByPeripheralUUID[peripheral.identifier] = macId
            peripheral.delegate = self
            self.updateLiveState(for: macId) { $0.isConnected = true }

            if var comp = self.pairedComputers.first(where: { $0.macId == macId }),
               comp.peripheralUUIDString != peripheral.identifier.uuidString {
                comp.peripheralUUIDString = peripheral.identifier.uuidString
                if let updated = try? CompanionKeychain.shared.upsert(comp) {
                    self.pairedComputers = updated
                }
            }

            let svcUUID = CBUUID(
                string: self.pairedComputers.first(where: { $0.macId == macId })?.serviceUUID
                    ?? SuoGATTConstants.serviceUUIDString
            )
            peripheral.discoverServices([svcUUID])

            // Stop scanning only when EVERY paired computer is connected
            let allConnected = self.pairedComputers.allSatisfy { self.peripheralsByMacId[$0.macId]?.state == .connected }
            if allConnected {
                central.stopScan()
            }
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
            if let comp = self.pairedComputers.first(where: { $0.macId == macId }) {
                self.updateLiveState(for: macId) {
                    $0.isConnected = false
                    $0.statusMessage = "已离开 \(comp.macName) 范围，靠近后自动重连..."
                }
                // Re-arm hardware background auto-connect!
                central.connect(peripheral, options: nil)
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
        for svc in services {
            peripheral.discoverCharacteristics(targetUUIDs, for: svc)
        }
    }

    nonisolated func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        let chars = service.characteristics ?? []
        Task { @MainActor in
            guard let macId = self.macIdByPeripheralUUID[peripheral.identifier] else { return }
            for ch in chars {
                switch ch.uuid.uuidString.uppercased() {
                case SuoGATTConstants.challengeCharUUIDString:
                    self.challengeChars[macId] = ch
                    peripheral.setNotifyValue(true, for: ch)
                    peripheral.readValue(for: ch)
                case SuoGATTConstants.responseCharUUIDString:
                    self.responseChars[macId] = ch
                case SuoGATTConstants.statusCharUUIDString:
                    self.statusChars[macId] = ch
                    peripheral.setNotifyValue(true, for: ch)
                    peripheral.readValue(for: ch)
                default:
                    break
                }
            }
        }
    }

    nonisolated func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        guard error == nil, let data = characteristic.value else { return }
        let uuidStr = characteristic.uuid.uuidString.uppercased()

        Task { @MainActor in
            guard let macId = self.macIdByPeripheralUUID[peripheral.identifier] else { return }
            if uuidStr == SuoGATTConstants.statusCharUUIDString {
                self.updateLiveState(for: macId) { $0.isLocked = (data.first == 0x01) }
                return
            }

            if uuidStr == SuoGATTConstants.challengeCharUUIDString,
               let challenge = ChallengePacket.decode(data) {
                self.latestChallenges[macId] = challenge
                self.updateLiveState(for: macId) { $0.isLocked = challenge.flags.contains(.macScreenLocked) }
                // Measure fresh RF RSSI immediately after receiving this over-the-air Challenge packet!
                peripheral.readRSSI()
            }
        }
    }

    nonisolated func peripheral(_ peripheral: CBPeripheral, didReadRSSI RSSI: NSNumber, error: Error?) {
        guard error == nil else { return }
        let value = RSSI.intValue
        Task { @MainActor in
            guard let macId = self.macIdByPeripheralUUID[peripheral.identifier],
                  RSSIFilter.isValidRSSI(value, allowPositiveCloseRange: true) else {
                return
            }
            self.sendSignedResponse(for: macId, usingRSSI: value)
        }
    }
}
