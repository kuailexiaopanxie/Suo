import AppKit
import CoreBluetooth
import Foundation
import ServiceManagement
import SuoCore

public enum SettingsTab: String, CaseIterable, Identifiable {
    case pairing = "设备认主"
    case presetsAndPower = "距离档位与电源"
    case security = "安全防护与自检"

    public var id: String { rawValue }
}

public enum StatusSeverity: Equatable {
    case normal
    case warning
    case error
    case muted
}

public enum UnlockAuthOutcome: Equatable {
    case notTriggered
    case waiting
    case succeeded(Date)
    case failed(String)
}

public enum MenuBarAlertKind: Equatable {
    case bluetoothUnavailable
    case unpaired
    case credentialMismatch
    case responseTimeout
    case bluetoothDisconnected
    case temporarilyUnresponsive
    case missingAccessibility
    case missingPassword
    case circuitBroken
}

public struct MenuBarAlertSpec: Equatable {
    public let kind: MenuBarAlertKind
    public let reason: String
    public let severity: StatusSeverity
    public let primaryActionTitle: String
    public let detailsTab: SettingsTab
}

public struct StatusIndicatorValue: Equatable {
    public let label: String
    public let severity: StatusSeverity
}

public enum CalibrationPhase: Equatable {
    case idle
    case samplingNear(progress: Double)
    case readyForFar(nearRSSI: Double)
    case samplingFar(nearRSSI: Double, progress: Double)
    case completed(nearRSSI: Double, farRSSI: Double)
    case failed(String)
}

/// Minimal observable model dedicated strictly to the macOS menu bar status icon.
/// Fires `objectWillChange` ONLY when the door open/closed icon or leaving countdown actually changes.
@MainActor
public final class MenuBarIconModel: ObservableObject {
    @Published public private(set) var isDoorOpen: Bool = true
    @Published public private(set) var leavingCountdownSeconds: Int? = nil

    public func update(from state: ProximityState) {
        let open = state.isDoorOpen
        let countdown: Int?
        if case .debounceLeaving(let remaining, let suppressed) = state, !suppressed {
            countdown = max(1, Int(ceil(remaining)))
        } else {
            countdown = nil
        }
        if isDoorOpen != open {
            isDoorOpen = open
        }
        if leavingCountdownSeconds != countdown {
            leavingCountdownSeconds = countdown
        }
    }
}

@MainActor
public final class AppCoordinator: ObservableObject {
    private static let configDefaultsKey = "com.suo.proximitylock.config.v2"
    private static let clockFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f
    }()

    public let menuBarIconModel = MenuBarIconModel()
    public let updater = AppUpdateManager()

    private var isNormalizingConfig = false

    @Published public var config: ProximityConfig {
        didSet {
            guard !isNormalizingConfig else { return }
            if config.needsHysteresisAdjustment {
                isNormalizingConfig = true
                config = config.withEnforcedHysteresis()
                isNormalizingConfig = false
            }
            guard config != oldValue else { return }
            saveConfig()
            syncCompanionServer()
            if config.isMonitoringEnabled && !oldValue.isMonitoringEnabled {
                companionServer.retryConnection()
            }
        }
    }

    @Published public private(set) var state: ProximityState = .paused(.noTargetDevice)
    @Published public private(set) var bluetoothState: CBManagerState = .unknown
    @Published public private(set) var currentRawRSSI: Int?
    @Published public private(set) var currentFilteredRSSI: Double?
    private var lastMeasuredFilteredRSSI: Double?
    @Published public private(set) var lastPacketAt: Date?
    @Published public private(set) var rssiSamples: [RSSISample] = []

    @Published public private(set) var isCompanionConnected: Bool = false
    @Published public private(set) var companionMotionState: DeviceMotionState = .unknown
    @Published public private(set) var lastSampleIntervalMs: Int = 0
    @Published public private(set) var activeMeetingAppName: String?
    @Published public private(set) var diagnostics = CompanionDiagnosticSnapshot()
    @Published public private(set) var lastUnlockAuthOutcome: UnlockAuthOutcome = .notTriggered
    @Published public private(set) var isRecoveringGuard: Bool = false
    @Published public var selectedSettingsTab: SettingsTab = .pairing

    @Published public private(set) var isAccessibilityGranted: Bool = false
    @Published public private(set) var hasKeychainPassword: Bool = false
    @Published public private(set) var launchAtLoginEnabled: Bool = false
    @Published public private(set) var powerStatusBadge: String = "检测中"
    @Published public private(set) var lastEventMessage: String = "尚未认主设备"
    @Published public private(set) var isRunningSelfTest: Bool = false
    @Published public var calibrationPhase: CalibrationPhase = .idle
    @Published public private(set) var blePairingState: BLEPairingState = .idle
    @Published public private(set) var qrCountdownText: String = ""

    private let stateMachine = ProximityStateMachine()
    private let companionServer = SuoCompanionGATTServer()
    private let powerManager = MacBookPowerManager()
    private let lockController = ScreenLockController.shared
    private let keychain = KeychainManager.shared

    private var heartbeatTimer: Timer?
    private var currentHeartbeatInterval: TimeInterval = 0
    private var lastSlowSystemPollAt: Date = .distantPast
    private var cachedClamshellUndocked: Bool = false
    private var cachedMeetingApp: String?
    private var lastSentHighFreqFlag: Bool?
    private var lastSentLockedFlag: Bool?
    private var unlockTaskInFlight = false
    private var recoveringStartedAt: Date?
    private var calibrationSamples: [Double] = []
    private var calibrationTimer: Timer?

    public init() {
        if let rawData = UserDefaults.standard.data(forKey: Self.configDefaultsKey)
            ?? UserDefaults.standard.data(forKey: "com.suo.proximitylock.config.v1"),
           var decoded = try? JSONDecoder().decode(ProximityConfig.self, from: rawData) {
            decoded.hasCompanionSecret = KeychainManager.shared.hasCompanionSecret()
            self.config = decoded
        } else {
            var initial = ProximityConfig()
            initial.hasCompanionSecret = KeychainManager.shared.hasCompanionSecret()
            self.config = initial
        }

        setupCallbacks()
        refreshSystemPermissionsAndStatus()
        syncCompanionServer()
        startHeartbeat()
        updater.scheduleStartupCheckIfNeeded()
    }

    public var currentProximityZone: ProximityZone? {
        guard let rssi = currentFilteredRSSI,
              let seen = lastPacketAt,
              Date().timeIntervalSince(seen) < max(12.0, config.signalLostTimeoutSeconds) else {
            return nil
        }
        return ProximityZone.classify(
            rssi: rssi,
            lockThreshold: config.lockThresholdRSSI,
            unlockThreshold: config.unlockThresholdRSSI
        )
    }

    /// True ONLY when a cryptographically verified Challenge-Response packet arrived within the active freshness window.
    public var hasFreshVerifiedResponse: Bool {
        guard config.hasCompanionSecret, let seen = lastPacketAt else { return false }
        return Date().timeIntervalSince(seen) < max(12.0, config.signalLostTimeoutSeconds * 2.0)
    }

    public var hasActiveCredentialMismatch: Bool {
        guard config.hasCompanionSecret,
              diagnostics.lastAuthFailure == .invalidSignature,
              let failedAt = diagnostics.lastAuthFailureAt else {
            return false
        }
        if let seen = lastPacketAt, seen > failedAt { return false }
        return true
    }

    public var hasActiveResponseTimeout: Bool {
        guard config.hasCompanionSecret, isCompanionConnected, !hasActiveCredentialMismatch else { return false }
        if diagnostics.consecutiveChallengeTimeouts >= 2 { return true }
        if let sent = diagnostics.lastChallengeSentAt,
           Date().timeIntervalSince(sent) >= 5.0 {
            if let seen = lastPacketAt {
                return Date().timeIntervalSince(seen) >= max(6.0, config.signalLostTimeoutSeconds)
            }
            return true
        }
        return false
    }

    public var hasTransientUnresponsiveIssue: Bool {
        guard config.hasCompanionSecret, isCompanionConnected, !hasActiveCredentialMismatch, !hasActiveResponseTimeout else {
            return false
        }
        guard let fail = diagnostics.lastAuthFailure,
              fail != .invalidSignature,
              let failedAt = diagnostics.lastAuthFailureAt else {
            return false
        }
        if let seen = lastPacketAt, seen > failedAt { return false }
        return Date().timeIntervalSince(failedAt) < 15.0
    }

    // MARK: - Unified User-Facing Status Presentation (Strict Truthfulness)

    public var boundDeviceShortName: String {
        guard config.hasCompanionSecret else { return "未认主设备" }
        let custom = config.companionCustomName.trimmingCharacters(in: .whitespacesAndNewlines)
        if !custom.isEmpty { return custom }
        let name = config.companionPeerName.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? "手机" : name
    }

    public func updateCustomCompanionName(_ newName: String) {
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        config.companionCustomName = trimmed
    }

    public var menuBarHeadlineTitle: String {
        if let alert = menuBarAlert {
            switch alert.kind {
            case .bluetoothUnavailable: return "蓝牙不可用"
            case .unpaired: return "尚未认主"
            case .credentialMismatch: return "身份验证失败"
            case .responseTimeout: return "手机响应超时"
            case .bluetoothDisconnected: return "芝麻连接断开"
            case .temporarilyUnresponsive: return "手机暂时无响应"
            case .circuitBroken: return "自动解锁已暂停"
            case .missingAccessibility, .missingPassword:
                break
            }
        }
        if isRecoveringGuard {
            return "正在恢复守护"
        }
        switch state {
        case .unlockedNear:
            return "门已开启 · 守护中"
        case .debounceLeaving(_, let suppressed):
            return suppressed ? "操作中 · 暂缓关门" : "门即将关闭"
        case .lockedAway:
            return "门已关闭 · 静候芝麻"
        case .unlocking:
            return "正在芝麻开门"
        case .manualLockCooldown:
            return "门已手动关闭"
        case .paused(.temporary), .paused(.disabled):
            return "守护已暂停"
        case .paused(.activeMeetingOrVideo):
            return "会议保护中"
        case .paused(.clamshellClosed):
            return "已合盖休眠"
        case .paused(.noTargetDevice):
            return "尚未认主"
        case .unknown:
            return "蓝牙不可用"
        case .circuitBroken:
            return "自动解锁已暂停"
        }
    }

    public var menuBarHeadlineSubtitle: String {
        if isRecoveringGuard {
            return "正在重新连接并验证手机"
        }
        guard config.hasCompanionSecret else {
            return "请扫码建立安全连接"
        }
        return "芝麻 · \(boundDeviceShortName)"
    }

    public var connectionIndicator: StatusIndicatorValue {
        if bluetoothState != .poweredOn && bluetoothState != .unknown {
            return StatusIndicatorValue(label: "蓝牙未开", severity: .error)
        }
        guard config.hasCompanionSecret else {
            return StatusIndicatorValue(label: "未认主", severity: .muted)
        }
        return isCompanionConnected
            ? StatusIndicatorValue(label: "已连接", severity: .normal)
            : StatusIndicatorValue(label: "已断开", severity: .warning)
    }

    public var authIndicator: StatusIndicatorValue {
        guard config.hasCompanionSecret else {
            return StatusIndicatorValue(label: "未认主", severity: .muted)
        }
        if hasActiveCredentialMismatch {
            return StatusIndicatorValue(label: "验证失败", severity: .error)
        }
        if hasActiveResponseTimeout || hasTransientUnresponsiveIssue {
            return StatusIndicatorValue(label: "验证中", severity: .warning)
        }
        if hasFreshVerifiedResponse {
            return StatusIndicatorValue(label: "验证通过", severity: .normal)
        }
        if isCompanionConnected {
            return StatusIndicatorValue(label: "验证中", severity: .warning)
        }
        return StatusIndicatorValue(label: "未检测", severity: .muted)
    }

    public var guardIndicator: StatusIndicatorValue {
        if !config.isMonitoringEnabled {
            return StatusIndicatorValue(label: "已暂停", severity: .muted)
        }
        if isRecoveringGuard {
            return StatusIndicatorValue(label: "恢复中", severity: .warning)
        }
        if hasActiveCredentialMismatch {
            return StatusIndicatorValue(label: "异常", severity: .error)
        }
        if hasActiveResponseTimeout || hasTransientUnresponsiveIssue {
            return StatusIndicatorValue(label: "异常", severity: .warning)
        }
        switch state {
        case .unlockedNear, .debounceLeaving, .lockedAway, .unlocking, .manualLockCooldown:
            if config.hasCompanionSecret && !isCompanionConnected && !hasFreshVerifiedResponse {
                return StatusIndicatorValue(label: "异常", severity: .warning)
            }
            return StatusIndicatorValue(label: "运行中", severity: .normal)
        case .paused(.activeMeetingOrVideo):
            return StatusIndicatorValue(label: "已暂缓", severity: .normal)
        case .paused(.temporary), .paused(.disabled), .paused(.clamshellClosed):
            return StatusIndicatorValue(label: "已暂停", severity: .muted)
        case .paused(.noTargetDevice):
            return StatusIndicatorValue(label: "未就绪", severity: .muted)
        case .unknown, .circuitBroken:
            return StatusIndicatorValue(label: "异常", severity: .error)
        }
    }

    /// Returns a concise actionable alert ONLY when a genuine error or missing prerequisite exists.
    public var menuBarAlert: MenuBarAlertSpec? {
        if bluetoothState != .poweredOn && bluetoothState != .unknown {
            return MenuBarAlertSpec(
                kind: .bluetoothUnavailable,
                reason: "蓝牙未开启或不可用",
                severity: .error,
                primaryActionTitle: "蓝牙设置",
                detailsTab: .security
            )
        }
        if !config.hasCompanionSecret {
            return MenuBarAlertSpec(
                kind: .unpaired,
                reason: "尚未认主手机",
                severity: .warning,
                primaryActionTitle: "扫码认主",
                detailsTab: .pairing
            )
        }
        if case .circuitBroken = state {
            return MenuBarAlertSpec(
                kind: .circuitBroken,
                reason: "自动解锁连续失败已暂停",
                severity: .error,
                primaryActionTitle: "重新保存",
                detailsTab: .security
            )
        }
        if config.isMonitoringEnabled {
            if hasActiveCredentialMismatch {
                return MenuBarAlertSpec(
                    kind: .credentialMismatch,
                    reason: "身份凭据不匹配",
                    severity: .error,
                    primaryActionTitle: "重新认主",
                    detailsTab: .security
                )
            }
            if hasActiveResponseTimeout {
                return MenuBarAlertSpec(
                    kind: .responseTimeout,
                    reason: "手机响应超时",
                    severity: .warning,
                    primaryActionTitle: "重试连接",
                    detailsTab: .security
                )
            }
            if hasTransientUnresponsiveIssue {
                return MenuBarAlertSpec(
                    kind: .temporarilyUnresponsive,
                    reason: "手机暂时无响应",
                    severity: .warning,
                    primaryActionTitle: "重试连接",
                    detailsTab: .security
                )
            }
            if !isCompanionConnected && !isRecoveringGuard {
                if case .paused = state {
                    // Don't alert while user intentionally paused or in meeting
                } else {
                    return MenuBarAlertSpec(
                        kind: .bluetoothDisconnected,
                        reason: "蓝牙连接断开",
                        severity: .warning,
                        primaryActionTitle: "重试连接",
                        detailsTab: .security
                    )
                }
            }
        }
        if config.unlockMode == .fullAutoPassword {
            if !isAccessibilityGranted {
                return MenuBarAlertSpec(
                    kind: .missingAccessibility,
                    reason: "未授予辅助功能权限",
                    severity: .warning,
                    primaryActionTitle: "前往授权",
                    detailsTab: .security
                )
            }
            if !hasKeychainPassword {
                return MenuBarAlertSpec(
                    kind: .missingPassword,
                    reason: "尚未保存本机开机密码",
                    severity: .warning,
                    primaryActionTitle: "去保存",
                    detailsTab: .security
                )
            }
        }
        return nil
    }

    public func referenceDistanceText(for rssi: Double?) -> String {
        guard let rssi else { return "-- m" }
        let meters = RSSIFilter.referenceMeters(
            forRSSI: rssi,
            nearAnchor: config.calibratedNearRSSI,
            farAnchor: config.calibratedFarRSSI
        )
        return String(format: "约 %.1f m", meters)
    }

    public var currentReferenceDistanceText: String {
        guard hasFreshVerifiedResponse, let rssi = currentFilteredRSSI else { return "-- m" }
        return referenceDistanceText(for: rssi)
    }

    public var signalTrendPlainText: String {
        guard hasFreshVerifiedResponse else { return "暂未收到手机信号" }
        return RSSIFilter.describeSignalTrend(
            samples: rssiSamples,
            currentRSSI: currentFilteredRSSI,
            lockThreshold: config.lockThresholdRSSI,
            unlockThreshold: config.unlockThresholdRSSI
        )
    }

    public var lastVerifiedResponseDisplay: String {
        guard let seen = lastPacketAt else { return "未检测到" }
        let age = max(0, Int(Date().timeIntervalSince(seen)))
        let rel = age < 60 ? "\(age) 秒前" : "\(age / 60) 分钟前"
        return "\(Self.clockFormatter.string(from: seen))（\(rel)）"
    }

    public var liveCadenceLabel: String {
        if hasFreshVerifiedResponse {
            if lastSampleIntervalMs > 0 {
                let sec = Double(lastSampleIntervalMs) / 1000.0
                return String(format: "约每 %.1f 秒", sec)
            }
            return "持续感应中"
        }
        if isCompanionConnected {
            return "等待验证"
        }
        return config.hasCompanionSecret ? "等待连接" : "尚未认主"
    }

    public func retryCompanionConnection() {
        isRecoveringGuard = true
        recoveringStartedAt = Date()
        syncCompanionServer()
        companionServer.retryConnection()
        logEvent("正在重新连接并验证手机")
    }

    private func syncCompanionServer() {
        let secret = keychain.readCompanionSecret()
        companionServer.configure(
            macID: config.macDeviceID.uuidString,
            sharedSecret: secret,
            enabled: config.isMonitoringEnabled
        )
    }

    // MARK: - QR Pairing (Dual-End Encrypted 32-byte HMAC Secret)

    public func startCompanionQRPairing() {
        let macName = Host.current().localizedName ?? "MacBook"
        companionServer.startQRPairing(macID: config.macDeviceID.uuidString, macName: macName)
        logEvent("已生成 3 分钟一次性暗号码，请用手机「芝麻」扫码认主")
    }

    public func cancelCompanionQRPairing() {
        companionServer.cancelQRPairing()
        qrCountdownText = ""
        logEvent("已关闭暗号码")
    }

    public func unbindCompanionDevice() {
        keychain.deleteCompanionSecret()
        config.hasCompanionSecret = false
        config.companionPeerName = ""
        config.companionCustomName = ""
        isCompanionConnected = false
        companionMotionState = .unknown
        currentRawRSSI = nil
        currentFilteredRSSI = nil
        lastMeasuredFilteredRSSI = nil
        lastPacketAt = nil
        lastSampleIntervalMs = 0
        rssiSamples.removeAll()
        calibrationPhase = .idle
        blePairingState = .idle
        powerManager.releaseStandbyAssertion()
        logEvent("已解除认主并清除本机安全凭据")
        evaluateTickNow()
    }

    // MARK: - Distance Presets

    public func selectDistancePreset(_ preset: DistancePreset) {
        var updated = config
        updated.applyDistancePreset(preset)
        config = updated
        logEvent("已切换距离档位「\(preset.title)」")
    }

    // MARK: - Keychain & System Permissions

    public func refreshSystemPermissionsAndStatus() {
        let trusted = lockController.isAccessibilityTrusted(prompt: false)
        if isAccessibilityGranted != trusted { isAccessibilityGranted = trusted }
        let hasPwd = keychain.hasStoredPassword()
        if hasKeychainPassword != hasPwd { hasKeychainPassword = hasPwd }
        let launch = (SMAppService.mainApp.status == .enabled)
        if launchAtLoginEnabled != launch { launchAtLoginEnabled = launch }
        let badge = powerManager.powerStatusBadge
        if powerStatusBadge != badge { powerStatusBadge = badge }
        lastSlowSystemPollAt = Date()
    }

    public func requestAccessibilityPermission() {
        _ = lockController.isAccessibilityTrusted(prompt: true)
        lockController.openAccessibilitySettings()
    }

    public func openBluetoothPrivacySettings() {
        lockController.openBluetoothSettings()
    }

    public func saveUnlockPassword(_ password: String) throws {
        try keychain.savePassword(password)
        hasKeychainPassword = keychain.hasStoredPassword()
        if case .circuitBroken = stateMachine.state {
            stateMachine.resetCircuitBreaker(isScreenLocked: lockController.isScreenLocked())
            updateStateIfChanged(stateMachine.state)
        }
        logEvent("开机密码已存入本机安全存储")
    }

    public func clearUnlockPassword() {
        keychain.deletePassword()
        hasKeychainPassword = false
        logEvent("已清除本机安全存储中的开机密码")
    }

    public func setLaunchAtLogin(_ enabled: Bool) {
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
            launchAtLoginEnabled = (SMAppService.mainApp.status == .enabled)
            logEvent(enabled ? "已开启登录自启" : "已关闭登录自启")
        } catch {
            launchAtLoginEnabled = (SMAppService.mainApp.status == .enabled)
            logEvent("自启设置失败：\(error.localizedDescription)")
        }
    }

    // MARK: - Quick Pause & Self-Test

    public func pauseFor(minutes: Int) {
        stateMachine.pauseTemporarily(minutes: minutes)
        updateStateIfChanged(stateMachine.state)
        powerManager.releaseStandbyAssertion()
        logEvent("已暂停守护 \(minutes) 分钟")
    }

    public func resumeMonitoring() {
        stateMachine.clearTemporaryPause()
        config.isMonitoringEnabled = true
        if config.hasCompanionSecret && !hasFreshVerifiedResponse {
            isRecoveringGuard = true
            recoveringStartedAt = Date()
            companionServer.retryConnection()
        }
        evaluateTickNow()
        logEvent("正在恢复守护")
    }

    public func resetCircuitBreaker() {
        stateMachine.resetCircuitBreaker(isScreenLocked: lockController.isScreenLocked())
        updateStateIfChanged(stateMachine.state)
        logEvent("已重置安全熔断状态")
    }

    public func runSelfTestLockAndUnlock() {
        guard !isRunningSelfTest else { return }
        if config.unlockMode == .fullAutoPassword {
            guard isAccessibilityGranted else {
                logEvent("自检中止：请先授予辅助功能权限")
                requestAccessibilityPermission()
                return
            }
            guard hasKeychainPassword else {
                logEvent("自检中止：请先在本机安全存储中保存开机密码")
                return
            }
        }

        isRunningSelfTest = true
        logEvent("自检开始：1.5 秒后自动关门，随后自动芝麻开门...")

        Task {
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            lockController.lockScreen(sleepDisplayAfterLock: false)
            try? await Task.sleep(nanoseconds: 2_600_000_000)
            await performAutoUnlock(isSelfTest: true, customMessage: nil)
            isRunningSelfTest = false
        }
    }

    // MARK: - Two-Step Direct Real-World Calibration

    public func startCalibrationStep1Near() {
        guard config.hasBoundTarget else {
            calibrationPhase = .failed("请先用手机「芝麻」完成扫码认主")
            return
        }
        calibrationTimer?.invalidate()
        calibrationSamples.removeAll()
        calibrationPhase = .samplingNear(progress: 0.0)

        companionServer.updateRuntimeFlags(highFrequency: true, isScreenLocked: false)
        companionServer.triggerImmediateChallenge()

        let start = Date()
        let duration: TimeInterval = 3.2
        calibrationTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] timer in
            Task { @MainActor in
                guard let self else { timer.invalidate(); return }
                if let rssi = self.lastMeasuredFilteredRSSI,
                   let seen = self.lastPacketAt,
                   Date().timeIntervalSince(seen) < 3.0 {
                    self.calibrationSamples.append(rssi)
                }
                let elapsed = Date().timeIntervalSince(start)
                self.calibrationPhase = .samplingNear(progress: min(1.0, elapsed / duration))

                if elapsed >= duration {
                    timer.invalidate()
                    guard !self.calibrationSamples.isEmpty else {
                        self.calibrationPhase = .failed("未收到实时加密心跳，请确保手机「芝麻」处于连接状态")
                        return
                    }
                    let sorted = self.calibrationSamples.sorted()
                    self.calibrationPhase = .readyForFar(nearRSSI: sorted[sorted.count / 2])
                }
            }
        }
    }

    public func startCalibrationStep2Far(nearRSSI: Double) {
        calibrationTimer?.invalidate()
        calibrationSamples.removeAll()
        calibrationPhase = .samplingFar(nearRSSI: nearRSSI, progress: 0.0)

        let start = Date()
        let duration: TimeInterval = 4.5
        calibrationTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] timer in
            Task { @MainActor in
                guard let self else { timer.invalidate(); return }
                if let rssi = self.lastMeasuredFilteredRSSI,
                   let seen = self.lastPacketAt,
                   seen >= start {
                    self.calibrationSamples.append(rssi)
                }
                let elapsed = Date().timeIntervalSince(start)
                self.calibrationPhase = .samplingFar(nearRSSI: nearRSSI, progress: min(1.0, elapsed / duration))

                if elapsed >= duration {
                    timer.invalidate()
                    let farMedian: Double
                    if self.calibrationSamples.isEmpty {
                        farMedian = nearRSSI - 18.0
                    } else {
                        let sorted = self.calibrationSamples.sorted()
                        farMedian = sorted[sorted.count / 2]
                    }

                    var updated = self.config
                    updated.applyRealWorldCalibration(nearRSSI: nearRSSI, farRSSI: farMedian)
                    self.config = updated
                    self.calibrationPhase = .completed(nearRSSI: nearRSSI, farRSSI: farMedian)
                    self.logEvent("实景标定已生效")
                }
            }
        }
    }

    public func cancelCalibration() {
        calibrationTimer?.invalidate()
        calibrationTimer = nil
        calibrationPhase = .idle
    }

    // MARK: - Internal Wiring & Heartbeat

    private func updateStateIfChanged(_ newState: ProximityState) {
        if state != newState {
            state = newState
        }
        menuBarIconModel.update(from: newState)
    }

    private func setupCallbacks() {
        companionServer.onBluetoothStateChange = { [weak self] newState in
            Task { @MainActor in
                guard let self, self.bluetoothState != newState else { return }
                self.bluetoothState = newState
            }
        }

        companionServer.onPairingStateChange = { [weak self] newState in
            Task { @MainActor in
                guard let self else { return }
                if self.blePairingState != newState {
                    self.blePairingState = newState
                }
                self.refreshQRCountdown()
                self.rescheduleHeartbeatIfNeeded()
            }
        }

        companionServer.onPairingCompleted = { [weak self] phoneName, secret in
            Task { @MainActor in
                guard let self else { return }
                do {
                    try self.keychain.saveCompanionSecret(secret)
                    var updated = self.config
                    updated.hasCompanionSecret = true
                    updated.companionPeerName = phoneName
                    self.config = updated
                    if !self.qrCountdownText.isEmpty { self.qrCountdownText = "" }
                    if self.isRecoveringGuard { self.isRecoveringGuard = false }
                    self.logEvent("已认主 \(phoneName)，设备身份验证正常")
                    self.evaluateTickNow()
                } catch {
                    self.blePairingState = .failed("保存安全凭据失败，请重试")
                }
            }
        }

        companionServer.onCompanionConnectionChanged = { [weak self] connected in
            Task { @MainActor in
                guard let self else { return }
                if self.isCompanionConnected != connected {
                    self.isCompanionConnected = connected
                }
                if !connected && self.companionMotionState != .unknown {
                    self.companionMotionState = .unknown
                }
                self.logEvent(connected ? "芝麻已连接" : "芝麻连接断开")
                self.evaluateTickNow()
            }
        }

        companionServer.onDiagnosticsUpdated = { [weak self] snapshot in
            Task { @MainActor in
                guard let self, self.diagnostics != snapshot else { return }
                self.diagnostics = snapshot
            }
        }

        companionServer.onAuthenticatedHeartbeat = { [weak self] raw, filtered, history, intervalMs, phoneName, motionState, seenAt in
            Task { @MainActor in
                guard let self else { return }
                if self.lastSampleIntervalMs != intervalMs { self.lastSampleIntervalMs = intervalMs }
                if self.companionMotionState != motionState { self.companionMotionState = motionState }
                let trimmedPhone = phoneName.trimmingCharacters(in: .whitespacesAndNewlines)
                let isGeneric = trimmedPhone.isEmpty || trimmedPhone == "iPhone" || trimmedPhone == "iPhone 伴侣" || trimmedPhone == "已绑定 iPhone" || trimmedPhone == "手机" || trimmedPhone == "手机伴侣"
                if !trimmedPhone.isEmpty {
                    if !isGeneric && self.config.companionPeerName != trimmedPhone {
                        self.config.companionPeerName = trimmedPhone
                    } else if self.config.companionPeerName.isEmpty {
                        self.config.companionPeerName = trimmedPhone
                    }
                }
                if self.currentRawRSSI != raw { self.currentRawRSSI = raw }
                self.lastMeasuredFilteredRSSI = filtered
                if self.currentFilteredRSSI != filtered { self.currentFilteredRSSI = filtered }
                self.lastPacketAt = seenAt
                self.rssiSamples = history
                if self.isRecoveringGuard { self.isRecoveringGuard = false }
                self.recoveringStartedAt = nil
                self.evaluateTickNow()
            }
        }

        companionServer.onFaceIDUnlockRequested = { [weak self] filteredRSSI, phoneName in
            Task { @MainActor in
                guard let self else { return }
                guard self.lockController.isScreenLocked() else { return }
                guard filteredRSSI >= self.config.lockThresholdRSSI - 6.0 else {
                    self.logEvent("收到 \(phoneName) 面容 ID 开门指令，但距离过远（\(Int(filteredRSSI)) dBm）已忽略")
                    return
                }
                self.logEvent("面容 ID 验签通过，正在芝麻开门...")
                await self.performAutoUnlock(isSelfTest: false, customMessage: "面容 ID 验签通过 · 芝麻开门！")
            }
        }

        companionServer.onRemoteLockRequested = { [weak self] phoneName in
            Task { @MainActor in
                guard let self else { return }
                self.logEvent("收到 \(phoneName) 远程关门指令，已立即落锁")
                self.lockController.lockScreen(sleepDisplayAfterLock: self.config.sleepDisplayOnLock)
            }
        }

        powerManager.onSystemWake = { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                self.companionServer.resetFilter()
                self.companionServer.triggerImmediateChallenge()
                let locked = self.lockController.isScreenLocked()
                self.stateMachine.handleSystemDidWake(isScreenLocked: locked)
                self.updateStateIfChanged(self.stateMachine.state)
                self.lastSlowSystemPollAt = .distantPast
                let badge = self.powerManager.powerStatusBadge
                if self.powerStatusBadge != badge { self.powerStatusBadge = badge }
                self.logEvent("MacBook 已唤醒，正在呼唤芝麻")
            }
        }

        powerManager.onScreenLocked = { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                if !self.isRunningSelfTest {
                    self.stateMachine.handleSystemScreenLocked()
                    self.updateStateIfChanged(self.stateMachine.state)
                    if self.state == .lockedAway {
                        self.powerManager.updateStandbyAssertionForLockedState(
                            batteryStandbyMinutes: self.config.batteryStandbyMinutes
                        )
                    }
                    self.syncCompanionRuntimeFlags(highFrequency: true, isScreenLocked: true)
                    let badge = self.powerManager.powerStatusBadge
                    if self.powerStatusBadge != badge { self.powerStatusBadge = badge }
                }
            }
        }

        powerManager.onScreenUnlocked = { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                self.stateMachine.handleSystemScreenUnlocked()
                self.updateStateIfChanged(self.stateMachine.state)
                self.syncCompanionRuntimeFlags(highFrequency: false, isScreenLocked: false)
                self.lastSlowSystemPollAt = .distantPast
                let badge = self.powerManager.powerStatusBadge
                if self.powerStatusBadge != badge { self.powerStatusBadge = badge }
                self.logEvent("门已开启")
            }
        }
    }

    private var desiredHeartbeatInterval: TimeInterval {
        if calibrationPhase != .idle || isRecoveringGuard {
            return 0.4
        }
        if case .waitingForQRScan = blePairingState {
            return 0.5
        }
        switch state {
        case .debounceLeaving, .unlocking:
            return 0.4
        default:
            return 1.2
        }
    }

    private func startHeartbeat() {
        rescheduleHeartbeatIfNeeded()
    }

    private func rescheduleHeartbeatIfNeeded() {
        let desired = desiredHeartbeatInterval
        guard heartbeatTimer == nil || abs(currentHeartbeatInterval - desired) > 0.05 else { return }
        heartbeatTimer?.invalidate()
        currentHeartbeatInterval = desired
        let timer = Timer.scheduledTimer(withTimeInterval: desired, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                self.evaluateTickNow()
                self.refreshQRCountdown()
                if self.isRecoveringGuard,
                   let started = self.recoveringStartedAt,
                   Date().timeIntervalSince(started) > 4.0 {
                    self.isRecoveringGuard = false
                    self.recoveringStartedAt = nil
                }
                self.rescheduleHeartbeatIfNeeded()
            }
        }
        // Enable macOS Timer Coalescing so CPU cores stay asleep during steady state
        timer.tolerance = desired >= 1.0 ? 0.35 : 0.08
        heartbeatTimer = timer
    }

    private func syncCompanionRuntimeFlags(highFrequency: Bool, isScreenLocked: Bool) {
        guard lastSentHighFreqFlag != highFrequency || lastSentLockedFlag != isScreenLocked else { return }
        lastSentHighFreqFlag = highFrequency
        lastSentLockedFlag = isScreenLocked
        companionServer.updateRuntimeFlags(highFrequency: highFrequency, isScreenLocked: isScreenLocked)
    }

    private func refreshQRCountdown() {
        let nextText: String
        if case .waitingForQRScan(_, let expiresAt) = blePairingState {
            let secs = max(0, Int(expiresAt.timeIntervalSinceNow.rounded(.up)))
            nextText = String(format: "%02d:%02d", secs / 60, secs % 60)
        } else {
            nextText = ""
        }
        if qrCountdownText != nextText {
            qrCountdownText = nextText
        }
    }

    private func currentBluetoothHealthIssue() -> BluetoothHealthReason? {
        switch bluetoothState {
        case .poweredOn, .unknown, .resetting:
            return nil
        case .poweredOff:
            return .poweredOff
        case .unauthorized:
            return .unauthorized
        case .unsupported:
            return .unavailable
        @unknown default:
            return nil
        }
    }

    private func evaluateTickNow() {
        guard !isRunningSelfTest else { return }

        let now = Date()
        let locked = lockController.isScreenLocked()
        let hidIdle = lockController.hidIdleSeconds()
        let btIssue = currentBluetoothHealthIssue()

        // Throttle expensive IOKit / TCC system queries (IOPMCopyAssertionsByProcess, PowerSources, AX)
        // to once every 3.0s during steady state, while refreshing immediately if leaving countdown is active.
        let isLeavingActive: Bool = {
            if case .debounceLeaving = state { return true }
            return false
        }()
        if isLeavingActive || now.timeIntervalSince(lastSlowSystemPollAt) >= 3.0 {
            lastSlowSystemPollAt = now
            cachedClamshellUndocked = powerManager.isUndockedClamshellClosed()
            cachedMeetingApp = (!locked && config.enableMeetingProtection)
                ? powerManager.activeDisplaySleepBlockerAppName()
                : nil

            let trusted = lockController.isAccessibilityTrusted(prompt: false)
            if isAccessibilityGranted != trusted { isAccessibilityGranted = trusted }
            let badge = powerManager.powerStatusBadge
            if powerStatusBadge != badge { powerStatusBadge = badge }
        }

        let clamshellUndocked = cachedClamshellUndocked
        let meetingApp: String? = (!locked && config.enableMeetingProtection) ? cachedMeetingApp : nil
        if activeMeetingAppName != meetingApp {
            activeMeetingAppName = meetingApp
        }

        if clamshellUndocked {
            powerManager.releaseStandbyAssertion()
        }

        var effectiveRSSI = lastMeasuredFilteredRSSI
        if let base = lastMeasuredFilteredRSSI, let seen = lastPacketAt {
            let silence = now.timeIntervalSince(seen)
            let inHighFreq = (lastSentHighFreqFlag == true)
            let graceStart: TimeInterval = !isCompanionConnected ? 1.5 : (inHighFreq ? 2.2 : 4.5)
            if silence > graceStart {
                let decayed = max(-100.0, base - (silence - graceStart) * 5.0)
                effectiveRSSI = decayed
                if currentFilteredRSSI != decayed {
                    currentFilteredRSSI = decayed
                }
            }
        }

        let companionLinkLost = config.hasCompanionSecret && !isCompanionConnected
        let isBorderlineOrWeak = effectiveRSSI.map { $0 <= config.unlockThresholdRSSI + 2.0 } ?? true
        let phoneActivelyMoving = (companionMotionState == .moving && hasFreshVerifiedResponse)
        let needsHighFreq = locked || isBorderlineOrWeak || phoneActivelyMoving || (calibrationPhase != .idle)
        syncCompanionRuntimeFlags(highFrequency: needsHighFreq, isScreenLocked: locked)

        let action = stateMachine.evaluateTick(
            now: now,
            filteredRSSI: effectiveRSSI,
            lastPacketAt: lastPacketAt,
            isScreenLocked: locked,
            hidIdleSeconds: hidIdle,
            isClamshellClosed: clamshellUndocked,
            bluetoothHealthIssue: btIssue,
            activeMeetingApp: meetingApp,
            isCompanionLinkLost: companionLinkLost,
            config: config
        )

        updateStateIfChanged(stateMachine.state)
        rescheduleHeartbeatIfNeeded()

        guard let action else { return }

        switch action {
        case .lockScreen:
            logEvent("芝麻已远离，已自动关门落锁")
            powerManager.updateStandbyAssertionForLockedState(
                batteryStandbyMinutes: config.batteryStandbyMinutes
            )
            let badge = powerManager.powerStatusBadge
            if powerStatusBadge != badge { powerStatusBadge = badge }
            lockController.lockScreen(sleepDisplayAfterLock: config.sleepDisplayOnLock)

        case .wakeAndUnlock:
            Task {
                await performAutoUnlock(isSelfTest: false, customMessage: nil)
            }

        case .clearStoredPasswordDueToFailures:
            keychain.deletePassword()
            hasKeychainPassword = false
            lastUnlockAuthOutcome = .failed("连续 2 次未解锁，已自动清除本机安全存储中的密码")
            logEvent("安全保护：连续 2 次解锁失败，已自动清除已保存密码")
        }
    }

    private func performAutoUnlock(isSelfTest: Bool, customMessage: String?) async {
        guard !unlockTaskInFlight else { return }
        unlockTaskInFlight = true
        lastUnlockAuthOutcome = .waiting
        defer { unlockTaskInFlight = false }

        let password: String?
        if config.unlockMode == .fullAutoPassword {
            do {
                password = try keychain.readPassword()
            } catch {
                lastUnlockAuthOutcome = .failed("读取本机安全存储失败")
                logEvent("读取本机安全存储失败")
                return
            }
        } else {
            password = nil
        }

        let result = await lockController.wakeAndAutoUnlock(
            password: password,
            mode: config.unlockMode
        )

        switch result {
        case .injectedPassword:
            lastUnlockAuthOutcome = .succeeded(Date())
            logEvent(customMessage ?? (isSelfTest ? "自检完成，开关门正常" : "身份验证通过，已自动开门"))
        case .wokeDisplayOnly:
            lastUnlockAuthOutcome = .succeeded(Date())
            logEvent("已自动点亮屏幕")
        case .alreadyUnlocked, .abortedScreenAlreadyUnlocked:
            lastUnlockAuthOutcome = .succeeded(Date())
            logEvent("门已处于开启状态")
        case .missingAccessibilityPermission:
            lastUnlockAuthOutcome = .failed("缺少辅助功能权限")
            logEvent("自动开门未执行：缺少辅助功能权限")
        case .missingPassword:
            lastUnlockAuthOutcome = .failed("尚未保存本机开机密码")
            logEvent("自动开门未执行：尚未保存本机开机密码")
        }
    }

    private func saveConfig() {
        if let encoded = try? JSONEncoder().encode(config) {
            UserDefaults.standard.set(encoded, forKey: Self.configDefaultsKey)
        }
    }

    private func logEvent(_ text: String) {
        lastEventMessage = "[\(Self.clockFormatter.string(from: Date()))] \(text)"
    }
}
