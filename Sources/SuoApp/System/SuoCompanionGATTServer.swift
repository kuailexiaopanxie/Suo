import AppKit
import CoreBluetooth
import CoreImage
import Foundation
import SuoCore

/// Read-only diagnostic telemetry emitted by `SuoCompanionGATTServer` for the Settings diagnostics drawer.
public struct CompanionDiagnosticSnapshot: Equatable {
    public var serviceRegistered: Bool = false
    public var isAdvertising: Bool = false
    public var subscribedCentralCount: Int = 0
    public var isHighFrequencyMode: Bool = false
    public var challengeIntervalMs: Int = 2200
    public var lastChallengeSentAt: Date?
    public var lastVerifiedResponseAt: Date?
    public var consecutiveChallengeTimeouts: Int = 0
    public var lastAuthFailure: ResponseVerificationFailure?
    public var lastAuthFailureAt: Date?
    public var lastCommunicationError: String?
    public var lastCommunicationErrorAt: Date?
    public var rssiWindowCapacity: Int = 3
    public var rssiWindowMaxAge: TimeInterval = 2.5
    public var rssiActiveWindowCount: Int = 0
    public var recentSpreadDB: Double?

    public init() {}
}

/// Yado-inspired macOS BLE GATT Server (`CBPeripheralManager`) implementing:
/// - Ephemeral 180-second QR pairing exchanging a 32-byte HMAC-SHA256 shared secret (completely decoupled from iCloud)
/// - Dynamic-frequency Challenge-Response (`2.2s` normal seated -> `0.75s` when leaving/locked/calibrating)
/// - Real over-the-air fresh RF RSSI verification (eliminates stale idle-connection hardware RSSI caching)
/// - iPhone Face ID unlock command & remote lock command handling with strict anti-replay nonces
public final class SuoCompanionGATTServer: NSObject, CBPeripheralManagerDelegate {
    private static let serviceUUID = CBUUID(string: SuoGATTConstants.serviceUUIDString)
    private static let challengeCharUUID = CBUUID(string: SuoGATTConstants.challengeCharUUIDString)
    private static let responseCharUUID = CBUUID(string: SuoGATTConstants.responseCharUUIDString)
    private static let statusCharUUID = CBUUID(string: SuoGATTConstants.statusCharUUIDString)

    private var peripheralManager: CBPeripheralManager?
    private let gattQueue = DispatchQueue(label: "com.suo.proximitylock.companion-gatt", qos: .userInteractive)

    private var challengeChar: CBMutableCharacteristic?
    private var responseChar: CBMutableCharacteristic?
    private var statusChar: CBMutableCharacteristic?
    private var serviceRegistered = false

    private var macID: String = ""
    private var activeSecret: Data?
    private var pendingPairingSecret: Data?
    private var pendingPairingExpiresAt: Date?
    private var isServerEnabled: Bool = false

    private var subscribedCentrals: [UUID: CBCentral] = [:]
    private var challengeSequence: UInt32 = 1
    private var recentChallenges: [(packet: ChallengePacket, issuedAt: Date)] = []

    private var isHighFrequencyMode: Bool = false
    private var isMacScreenLocked: Bool = false
    private var challengeTimer: DispatchSourceTimer?
    private var lastChallengeSentAt: Date?
    private var lastVerifiedResponseAt: Date?
    private var awaitingResponseSinceLastChallenge: Bool = false
    private var consecutiveChallengeTimeouts: Int = 0
    private var lastAuthFailure: ResponseVerificationFailure?
    private var lastAuthFailureAt: Date?
    private var lastCommunicationError: String?
    private var lastCommunicationErrorAt: Date?

    private let rssiFilter = RSSIFilter(
        medianWindowSize: 3,
        windowMaxAgeSeconds: 2.5,
        processNoiseQ: 0.85,
        measurementNoiseR: 2.2
    )

    // Callbacks (delivered on MainActor/main queue)
    public var onBluetoothStateChange: ((CBManagerState) -> Void)?
    public var onPairingStateChange: ((BLEPairingState) -> Void)?
    public var onPairingCompleted: ((String, Data) -> Void)?
    public var onCompanionConnectionChanged: ((Bool) -> Void)?
    public var onAuthenticatedHeartbeat: ((Int, Double, [RSSISample], Int, String, Date) -> Void)?
    public var onFaceIDUnlockRequested: ((Double, String) -> Void)?
    public var onRemoteLockRequested: ((String) -> Void)?
    public var onDiagnosticsUpdated: ((CompanionDiagnosticSnapshot) -> Void)?

    public override init() {
        super.init()
    }

    deinit {
        challengeTimer?.cancel()
    }

    /// Starts or updates the Mac GATT Server using the persistent Mac ID and stored 32-byte shared secret (if already paired).
    public func configure(macID: String, sharedSecret: Data?, enabled: Bool) {
        gattQueue.async { [weak self] in
            guard let self else { return }
            self.macID = macID
            self.activeSecret = sharedSecret
            self.isServerEnabled = enabled

            if enabled {
                if self.peripheralManager == nil {
                    self.peripheralManager = CBPeripheralManager(delegate: self, queue: self.gattQueue)
                } else if let pm = self.peripheralManager, pm.state == .poweredOn {
                    self.ensureServiceAndAdvertising(on: pm)
                }
                self.rescheduleChallengeTimer()
            } else {
                self.stopAdvertisingAndTimers()
            }
        }
    }

    /// Updates dynamic Challenge-Response cadence (`0.75s` fast when leaving/locked/calibrating, `2.2s` normal seated).
    public func updateRuntimeFlags(highFrequency: Bool, isScreenLocked: Bool) {
        gattQueue.async { [weak self] in
            guard let self else { return }
            let freqChanged = (self.isHighFrequencyMode != highFrequency)
            let lockChanged = (self.isMacScreenLocked != isScreenLocked)
            self.isHighFrequencyMode = highFrequency
            self.isMacScreenLocked = isScreenLocked

            if freqChanged {
                self.rescheduleChallengeTimer()
            }
            if lockChanged {
                self.pushLockStatusNotification()
            }
        }
    }

    /// Generates an ephemeral 180-second QR payload containing a fresh 32-byte HMAC secret and ensures BLE advertising is live.
    public func startQRPairing(macID: String, macName: String) {
        gattQueue.async { [weak self] in
            guard let self else { return }
            self.macID = macID
            self.isServerEnabled = true

            let freshSecret = SuoCryptoAuth.generateSharedSecret()
            let now = Date()
            let payload = QRPairingPayload(
                macId: macID,
                macName: macName,
                secret: freshSecret,
                validForSeconds: 180,
                now: now
            )

            guard let qrText = payload.encodeQRString() else {
                self.emitPairingState(.failed("生成配对二维码失败"))
                return
            }

            self.pendingPairingSecret = freshSecret
            self.pendingPairingExpiresAt = now.addingTimeInterval(180)
            self.isHighFrequencyMode = true

            if self.peripheralManager == nil {
                self.peripheralManager = CBPeripheralManager(delegate: self, queue: self.gattQueue)
            } else if let pm = self.peripheralManager, pm.state == .poweredOn {
                self.ensureServiceAndAdvertising(on: pm)
            }
            self.rescheduleChallengeTimer()
            self.emitPairingState(.waitingForQRScan(qrContent: qrText, expiresAt: now.addingTimeInterval(180)))
        }
    }

    public func cancelQRPairing() {
        gattQueue.async { [weak self] in
            guard let self else { return }
            self.pendingPairingSecret = nil
            self.pendingPairingExpiresAt = nil
            self.emitPairingState(.idle)
        }
    }

    public func resetFilter() {
        gattQueue.async { [weak self] in
            self?.rssiFilter.reset()
        }
    }

    public func triggerImmediateChallenge() {
        gattQueue.async { [weak self] in
            self?.broadcastFreshChallenge()
        }
    }

    /// Re-ensures BLE GATT advertising and immediately dispatches a fresh challenge if a central is subscribed.
    public func retryConnection() {
        gattQueue.async { [weak self] in
            guard let self else { return }
            self.consecutiveChallengeTimeouts = 0
            self.awaitingResponseSinceLastChallenge = false
            if let pm = self.peripheralManager, pm.state == .poweredOn, self.isServerEnabled {
                self.ensureServiceAndAdvertising(on: pm)
            }
            self.broadcastFreshChallenge()
            self.emitDiagnostics()
        }
    }

    private func emitDiagnostics() {
        let intervalMs = (isHighFrequencyMode || pendingPairingSecret != nil) ? 750 : 2200
        var snap = CompanionDiagnosticSnapshot()
        snap.serviceRegistered = serviceRegistered
        snap.isAdvertising = peripheralManager?.isAdvertising ?? false
        snap.subscribedCentralCount = subscribedCentrals.count
        snap.isHighFrequencyMode = isHighFrequencyMode
        snap.challengeIntervalMs = intervalMs
        snap.lastChallengeSentAt = lastChallengeSentAt
        snap.lastVerifiedResponseAt = lastVerifiedResponseAt
        snap.consecutiveChallengeTimeouts = consecutiveChallengeTimeouts
        snap.lastAuthFailure = lastAuthFailure
        snap.lastAuthFailureAt = lastAuthFailureAt
        snap.lastCommunicationError = lastCommunicationError
        snap.lastCommunicationErrorAt = lastCommunicationErrorAt
        snap.rssiWindowCapacity = rssiFilter.windowCapacity
        snap.rssiWindowMaxAge = rssiFilter.windowMaxAge
        snap.rssiActiveWindowCount = rssiFilter.activeWindowCount
        snap.recentSpreadDB = rssiFilter.recentSpreadDB

        DispatchQueue.main.async { [weak self] in
            self?.onDiagnosticsUpdated?(snap)
        }
    }

    // MARK: - GATT Setup & Dynamic Challenge Cadence

    private func ensureServiceAndAdvertising(on pm: CBPeripheralManager) {
        if !serviceRegistered {
            pm.removeAllServices()

            let chChar = CBMutableCharacteristic(
                type: Self.challengeCharUUID,
                properties: [.read, .notify],
                value: nil,
                permissions: [.readable]
            )
            let respChar = CBMutableCharacteristic(
                type: Self.responseCharUUID,
                properties: [.write, .writeWithoutResponse],
                value: nil,
                permissions: [.writeable]
            )
            let stChar = CBMutableCharacteristic(
                type: Self.statusCharUUID,
                properties: [.read, .notify],
                value: nil,
                permissions: [.readable]
            )

            let service = CBMutableService(type: Self.serviceUUID, primary: true)
            service.characteristics = [chChar, respChar, stChar]
            self.challengeChar = chChar
            self.responseChar = respChar
            self.statusChar = stChar
            pm.add(service)
        } else if !pm.isAdvertising {
            startBLEAdvertising(on: pm)
        }
    }

    private func startBLEAdvertising(on pm: CBPeripheralManager) {
        let shortName = "Suo-\(macID.prefix(4))"
        pm.startAdvertising([
            CBAdvertisementDataLocalNameKey: shortName,
            CBAdvertisementDataServiceUUIDsKey: [Self.serviceUUID]
        ])
    }

    private func stopAdvertisingAndTimers() {
        challengeTimer?.cancel()
        challengeTimer = nil
        if let pm = peripheralManager, pm.isAdvertising {
            pm.stopAdvertising()
        }
    }

    private func rescheduleChallengeTimer() {
        challengeTimer?.cancel()
        challengeTimer = nil
        guard isServerEnabled else { return }

        // Dynamic frequency scaling: 750ms when leaving/locked/calibrating/pairing, 2200ms while seated
        let highFreq = (isHighFrequencyMode || pendingPairingSecret != nil)
        let intervalMs = highFreq ? 750 : 2200
        let leewayMs = highFreq ? 60 : 250
        let timer = DispatchSource.makeTimerSource(queue: gattQueue)
        timer.schedule(deadline: .now() + .milliseconds(300), repeating: .milliseconds(intervalMs), leeway: .milliseconds(leewayMs))
        timer.setEventHandler { [weak self] in
            self?.broadcastFreshChallenge()
        }
        timer.resume()
        challengeTimer = timer
    }

    private func broadcastFreshChallenge() {
        guard let pm = peripheralManager, pm.state == .poweredOn,
              let chChar = challengeChar,
              !subscribedCentrals.isEmpty else {
            return
        }

        // Expire pending QR pairing if past 180s
        if let exp = pendingPairingExpiresAt, Date() > exp {
            pendingPairingSecret = nil
            pendingPairingExpiresAt = nil
            emitPairingState(.failed("二维码已过期，请重新生成"))
        }

        if awaitingResponseSinceLastChallenge,
           let lastSent = lastChallengeSentAt,
           Date().timeIntervalSince(lastSent) >= 1.8 {
            consecutiveChallengeTimeouts = min(999, consecutiveChallengeTimeouts + 1)
        }

        challengeSequence &+= 1
        var flags: ChallengeFlags = []
        if isMacScreenLocked { flags.insert(.macScreenLocked) }
        if isHighFrequencyMode { flags.insert(.highFrequencyMode) }
        if pendingPairingSecret != nil { flags.insert(.pairingHandshake) }

        let packet = ChallengePacket(flags: flags, sequence: challengeSequence)
        let now = Date()
        lastChallengeSentAt = now
        awaitingResponseSinceLastChallenge = true
        recentChallenges.append((packet, now))
        // Keep only recent 4 challenges within 12 seconds for anti-replay
        recentChallenges = recentChallenges.filter { now.timeIntervalSince($0.issuedAt) <= 12.0 }.suffix(4)

        let encoded = packet.encode()
        chChar.value = encoded
        _ = pm.updateValue(encoded, for: chChar, onSubscribedCentrals: nil)
        // Avoid double MainActor wakeup during healthy steady state (processVerifiedHeartbeat emits ~50ms later)
        if consecutiveChallengeTimeouts > 0 || lastVerifiedResponseAt == nil {
            emitDiagnostics()
        }
    }

    private func pushLockStatusNotification() {
        guard let pm = peripheralManager, pm.state == .poweredOn,
              let stChar = statusChar else { return }
        let payload = Data([isMacScreenLocked ? 0x01 : 0x00])
        stChar.value = payload
        _ = pm.updateValue(payload, for: stChar, onSubscribedCentrals: nil)
    }

    // MARK: - CBPeripheralManagerDelegate

    public func peripheralManagerDidUpdateState(_ peripheral: CBPeripheralManager) {
        let state = peripheral.state
        DispatchQueue.main.async { [weak self] in
            self?.onBluetoothStateChange?(state)
        }
        if state == .poweredOn && isServerEnabled {
            ensureServiceAndAdvertising(on: peripheral)
            rescheduleChallengeTimer()
        } else if state != .poweredOn {
            subscribedCentrals.removeAll()
            awaitingResponseSinceLastChallenge = false
            consecutiveChallengeTimeouts = 0
            DispatchQueue.main.async { [weak self] in
                self?.onCompanionConnectionChanged?(false)
            }
        }
        emitDiagnostics()
    }

    public func peripheralManagerDidStartAdvertising(_ peripheral: CBPeripheralManager, error: Error?) {
        if let error {
            lastCommunicationError = "蓝牙广播启动失败：\(error.localizedDescription)"
            lastCommunicationErrorAt = Date()
        }
        emitDiagnostics()
    }

    public func peripheralManager(_ peripheral: CBPeripheralManager, didAdd service: CBService, error: Error?) {
        if let error {
            lastCommunicationError = "GATT 服务注册失败：\(error.localizedDescription)"
            lastCommunicationErrorAt = Date()
            emitPairingState(.failed("配对服务初始化失败，请重试"))
            emitDiagnostics()
            return
        }
        serviceRegistered = true
        lastCommunicationError = nil
        if isServerEnabled {
            startBLEAdvertising(on: peripheral)
        }
        emitDiagnostics()
    }

    public func peripheralManager(_ peripheral: CBPeripheralManager, central: CBCentral, didSubscribeTo characteristic: CBCharacteristic) {
        guard characteristic.uuid == Self.challengeCharUUID else { return }
        let wasEmpty = subscribedCentrals.isEmpty
        subscribedCentrals[central.identifier] = central
        consecutiveChallengeTimeouts = 0
        if wasEmpty {
            DispatchQueue.main.async { [weak self] in
                self?.onCompanionConnectionChanged?(true)
            }
        }
        // Push an immediate fresh challenge so RSSI & pairing handshake complete in < 200ms
        broadcastFreshChallenge()
        pushLockStatusNotification()
        emitDiagnostics()
    }

    public func peripheralManager(_ peripheral: CBPeripheralManager, central: CBCentral, didUnsubscribeFrom characteristic: CBCharacteristic) {
        guard characteristic.uuid == Self.challengeCharUUID else { return }
        subscribedCentrals.removeValue(forKey: central.identifier)
        if subscribedCentrals.isEmpty {
            awaitingResponseSinceLastChallenge = false
            consecutiveChallengeTimeouts = 0
            DispatchQueue.main.async { [weak self] in
                self?.onCompanionConnectionChanged?(false)
            }
        }
        emitDiagnostics()
    }

    public func peripheralManager(_ peripheral: CBPeripheralManager, didReceiveRead request: CBATTRequest) {
        if request.characteristic.uuid == Self.challengeCharUUID {
            if let latest = recentChallenges.last?.packet {
                request.value = latest.encode()
            } else {
                challengeSequence &+= 1
                let pkt = ChallengePacket(sequence: challengeSequence)
                recentChallenges.append((pkt, Date()))
                request.value = pkt.encode()
            }
            peripheral.respond(to: request, withResult: .success)
        } else if request.characteristic.uuid == Self.statusCharUUID {
            request.value = Data([isMacScreenLocked ? 0x01 : 0x00])
            peripheral.respond(to: request, withResult: .success)
        } else {
            peripheral.respond(to: request, withResult: .attributeNotFound)
        }
    }

    public func peripheralManager(_ peripheral: CBPeripheralManager, didReceiveWrite requests: [CBATTRequest]) {
        for req in requests {
            guard req.characteristic.uuid == Self.responseCharUUID,
                  let data = req.value else {
                peripheral.respond(to: req, withResult: .invalidAttributeValueLength)
                continue
            }
            handleIncomingSignedResponse(data)
            peripheral.respond(to: req, withResult: .success)
        }
    }

    private func handleIncomingSignedResponse(_ data: Data) {
        let now = Date()
        let validChallenges = recentChallenges.map(\.packet)

        // 1. Check pending QR pairing secret first (for brand-new pairing)
        if let pendingSecret = pendingPairingSecret,
           let exp = pendingPairingExpiresAt,
           now <= exp,
           case .verified(let verified) = SuoCryptoAuth.verifyResponseDetailed(
               data,
               validChallenges: validChallenges,
               macID: macID,
               secret: pendingSecret
           ) {
            consumeChallenge(sequence: verified.sequence)
            activeSecret = pendingSecret
            pendingPairingSecret = nil
            pendingPairingExpiresAt = nil
            lastAuthFailure = nil
            lastAuthFailureAt = nil
            lastCommunicationError = nil
            consecutiveChallengeTimeouts = 0
            awaitingResponseSinceLastChallenge = false
            rssiFilter.reset()

            let phoneLabel = verified.phoneName.isEmpty ? "iPhone" : verified.phoneName
            DispatchQueue.main.async { [weak self] in
                self?.onPairingCompleted?(phoneLabel, pendingSecret)
            }
            emitPairingState(.pairedSuccessfully(deviceName: phoneLabel))
            processVerifiedHeartbeat(verified, now: now)
            return
        }

        // 2. Verify against established 32-byte shared secret
        guard let secret = activeSecret else {
            return
        }

        switch SuoCryptoAuth.verifyResponseDetailed(
            data,
            validChallenges: validChallenges,
            macID: macID,
            secret: secret
        ) {
        case .verified(let verified):
            consumeChallenge(sequence: verified.sequence)
            lastAuthFailure = nil
            lastAuthFailureAt = nil
            lastCommunicationError = nil
            consecutiveChallengeTimeouts = 0
            awaitingResponseSinceLastChallenge = false
            processVerifiedHeartbeat(verified, now: now)

        case .failed(let failure):
            lastAuthFailure = failure
            lastAuthFailureAt = now
            lastCommunicationError = failure.technicalDescription
            lastCommunicationErrorAt = now
            emitDiagnostics()
        }
    }

    private func consumeChallenge(sequence: UInt32) {
        recentChallenges.removeAll { $0.packet.sequence == sequence }
    }

    private func processVerifiedHeartbeat(_ verified: VerifiedResponse, now: Date) {
        let intervalMs: Int
        if let last = lastVerifiedResponseAt {
            intervalMs = max(50, min(10_000, Int(now.timeIntervalSince(last) * 1000.0)))
        } else {
            intervalMs = 0
        }
        lastVerifiedResponseAt = now

        let phoneLabel = verified.phoneName.isEmpty ? "iPhone 伴侣" : verified.phoneName

        if verified.flags.contains(.remoteLockRequested) {
            DispatchQueue.main.async { [weak self] in
                self?.onRemoteLockRequested?(phoneLabel)
            }
            return
        }

        guard let filtered = rssiFilter.process(rawRSSI: verified.rssi, allowPositiveCloseRange: true, timestamp: now) else {
            return
        }
        let history = rssiFilter.samples

        DispatchQueue.main.async { [weak self] in
            self?.onAuthenticatedHeartbeat?(verified.rssi, filtered, history, intervalMs, phoneLabel, now)
        }
        emitDiagnostics()

        if verified.flags.contains(.faceIDUnlockApproved) {
            DispatchQueue.main.async { [weak self] in
                self?.onFaceIDUnlockRequested?(filtered, phoneLabel)
            }
        }
    }

    private func emitPairingState(_ state: BLEPairingState) {
        DispatchQueue.main.async { [weak self] in
            self?.onPairingStateChange?(state)
        }
    }

    /// Generates a crisp native macOS QR code image using `CoreImage` (`CIQRCodeGenerator`).
    public static func generateQRCodeImage(from content: String, size: CGFloat = 176) -> NSImage? {
        guard let data = content.data(using: .utf8),
              let filter = CIFilter(name: "CIQRCodeGenerator") else {
            return nil
        }
        filter.setValue(data, forKey: "inputMessage")
        filter.setValue("M", forKey: "inputCorrectionLevel")
        guard let ciImage = filter.outputImage else { return nil }

        let scaleX = size / ciImage.extent.size.width
        let scaleY = size / ciImage.extent.size.height
        let transformed = ciImage.transformed(by: CGAffineTransform(scaleX: scaleX, y: scaleY))
        let context = CIContext()
        if let cgImage = context.createCGImage(transformed, from: transformed.extent) {
            return NSImage(cgImage: cgImage, size: NSSize(width: size, height: size))
        }
        let rep = NSCIImageRep(ciImage: transformed)
        let nsImage = NSImage(size: rep.size)
        nsImage.addRepresentation(rep)
        return nsImage
    }
}
