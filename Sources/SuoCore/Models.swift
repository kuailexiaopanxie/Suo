import Foundation

public enum DistancePreset: String, Codable, CaseIterable, Identifiable {
    case near = "near"
    case medium = "medium"
    case far = "far"
    case customCalibrated = "customCalibrated"

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .near: return "近 · 1m"
        case .medium: return "中 · 3m"
        case .far: return "远 · 5m"
        case .customCalibrated: return "实景标定"
        }
    }

    public var detailText: String {
        switch self {
        case .near:
            return "起身迈出 1~2 步即关门落锁（相对工位衰减 11 dB，开门回差 +8 dB）"
        case .medium:
            return "离开工位走出几步关门落锁（相对工位衰减 18 dB，开门回差 +9 dB · 推荐）"
        case .far:
            return "走出房间或隔间后关门落锁（相对工位衰减 26 dB，开门回差 +10 dB）"
        case .customCalibrated:
            return "直接使用两步实景直采的工位与离开位置信号强度"
        }
    }

    public var dropFromDeskDB: Double {
        switch self {
        case .near: return 11.0
        case .medium: return 18.0
        case .far: return 26.0
        case .customCalibrated: return 18.0
        }
    }

    public var returnHysteresisDB: Double {
        switch self {
        case .near: return 8.0
        case .medium: return 9.0
        case .far: return 10.0
        case .customCalibrated: return 9.0
        }
    }
}

public enum ProximityZone: Equatable {
    case veryClose
    case nearDesk
    case borderZone
    case awayRange

    public var label: String {
        switch self {
        case .veryClose: return "紧贴门边"
        case .nearDesk: return "工位附近"
        case .borderZone: return "临界边缘"
        case .awayRange: return "超出关门线"
        }
    }

    public static func classify(rssi: Double, lockThreshold: Double, unlockThreshold: Double) -> ProximityZone {
        if rssi >= unlockThreshold + 8.0 {
            return .veryClose
        } else if rssi >= unlockThreshold {
            return .nearDesk
        } else if rssi > lockThreshold {
            return .borderZone
        } else {
            return .awayRange
        }
    }
}

public enum UnlockMode: String, Codable, CaseIterable, Identifiable {
    case fullAutoPassword = "fullAutoPassword"
    case wakeOnly = "wakeOnly"

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .fullAutoPassword:
            return "芝麻靠近 / 面容 ID 全自动开门解锁（推荐）"
        case .wakeOnly:
            return "仅点亮屏幕（配合 Apple Watch 原生解锁）"
        }
    }
}

/// Pure dual-end encrypted configuration for 「芝麻开门」(Mac Gate + iPhone Sesame Companion).
public struct ProximityConfig: Codable, Equatable {
    public var isMonitoringEnabled: Bool
    public var macDeviceID: UUID
    public var companionPeerName: String
    public var companionCustomName: String
    public var hasCompanionSecret: Bool

    public var distancePreset: DistancePreset
    public var calibratedNearRSSI: Double
    public var calibratedFarRSSI: Double
    public var unlockThresholdRSSI: Double
    public var lockThresholdRSSI: Double

    public var unlockConfirmSeconds: TimeInterval
    public var leaveConfirmSeconds: TimeInterval
    public var signalLostTimeoutSeconds: TimeInterval
    public var hidActiveSuppressionSeconds: TimeInterval

    public var unlockMode: UnlockMode
    public var sleepDisplayOnLock: Bool
    public var batteryStandbyMinutes: Int

    public var enableMeetingProtection: Bool
    public var clearPasswordOnCircuitBreak: Bool
    public var onlyUnlockAutoLockedSession: Bool

    public static let minHysteresisGap: Double = 8.0

    public init(
        isMonitoringEnabled: Bool = true,
        macDeviceID: UUID = UUID(),
        companionPeerName: String = "",
        companionCustomName: String = "",
        hasCompanionSecret: Bool = false,
        distancePreset: DistancePreset = .medium,
        calibratedNearRSSI: Double = -50.0,
        calibratedFarRSSI: Double = -68.0,
        unlockThresholdRSSI: Double = -59.0,
        lockThresholdRSSI: Double = -68.0,
        unlockConfirmSeconds: TimeInterval = 0.6,
        leaveConfirmSeconds: TimeInterval = 3.0,
        signalLostTimeoutSeconds: TimeInterval = 5.0,
        hidActiveSuppressionSeconds: TimeInterval = 1.5,
        unlockMode: UnlockMode = .fullAutoPassword,
        sleepDisplayOnLock: Bool = true,
        batteryStandbyMinutes: Int = 20,
        enableMeetingProtection: Bool = true,
        clearPasswordOnCircuitBreak: Bool = true,
        onlyUnlockAutoLockedSession: Bool = true
    ) {
        self.isMonitoringEnabled = isMonitoringEnabled
        self.macDeviceID = macDeviceID
        self.companionPeerName = companionPeerName
        self.companionCustomName = companionCustomName
        self.hasCompanionSecret = hasCompanionSecret
        self.distancePreset = distancePreset
        self.calibratedNearRSSI = calibratedNearRSSI
        self.calibratedFarRSSI = calibratedFarRSSI
        self.unlockThresholdRSSI = unlockThresholdRSSI
        self.lockThresholdRSSI = min(lockThresholdRSSI, unlockThresholdRSSI - Self.minHysteresisGap)
        self.unlockConfirmSeconds = max(0.25, unlockConfirmSeconds)
        self.leaveConfirmSeconds = max(1.0, leaveConfirmSeconds)
        self.signalLostTimeoutSeconds = max(3.0, signalLostTimeoutSeconds)
        self.hidActiveSuppressionSeconds = max(0.5, hidActiveSuppressionSeconds)
        self.unlockMode = unlockMode
        self.sleepDisplayOnLock = sleepDisplayOnLock
        self.batteryStandbyMinutes = max(0, batteryStandbyMinutes)
        self.enableMeetingProtection = enableMeetingProtection
        self.clearPasswordOnCircuitBreak = clearPasswordOnCircuitBreak
        self.onlyUnlockAutoLockedSession = onlyUnlockAutoLockedSession
    }

    private enum CodingKeys: String, CodingKey {
        case isMonitoringEnabled, macDeviceID, companionPeerName, companionCustomName, hasCompanionSecret
        case distancePreset, calibratedNearRSSI, calibratedFarRSSI
        case unlockThresholdRSSI, lockThresholdRSSI
        case unlockConfirmSeconds, leaveConfirmSeconds, signalLostTimeoutSeconds, hidActiveSuppressionSeconds
        case unlockMode, sleepDisplayOnLock, batteryStandbyMinutes
        case enableMeetingProtection, clearPasswordOnCircuitBreak, onlyUnlockAutoLockedSession
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            isMonitoringEnabled: try c.decodeIfPresent(Bool.self, forKey: .isMonitoringEnabled) ?? true,
            macDeviceID: try c.decodeIfPresent(UUID.self, forKey: .macDeviceID) ?? UUID(),
            companionPeerName: try c.decodeIfPresent(String.self, forKey: .companionPeerName) ?? "",
            companionCustomName: try c.decodeIfPresent(String.self, forKey: .companionCustomName) ?? "",
            hasCompanionSecret: try c.decodeIfPresent(Bool.self, forKey: .hasCompanionSecret) ?? false,
            distancePreset: try c.decodeIfPresent(DistancePreset.self, forKey: .distancePreset) ?? .medium,
            calibratedNearRSSI: try c.decodeIfPresent(Double.self, forKey: .calibratedNearRSSI) ?? -50.0,
            calibratedFarRSSI: try c.decodeIfPresent(Double.self, forKey: .calibratedFarRSSI) ?? -68.0,
            unlockThresholdRSSI: try c.decodeIfPresent(Double.self, forKey: .unlockThresholdRSSI) ?? -59.0,
            lockThresholdRSSI: try c.decodeIfPresent(Double.self, forKey: .lockThresholdRSSI) ?? -68.0,
            unlockConfirmSeconds: try c.decodeIfPresent(TimeInterval.self, forKey: .unlockConfirmSeconds) ?? 0.6,
            leaveConfirmSeconds: try c.decodeIfPresent(TimeInterval.self, forKey: .leaveConfirmSeconds) ?? 3.0,
            signalLostTimeoutSeconds: try c.decodeIfPresent(TimeInterval.self, forKey: .signalLostTimeoutSeconds) ?? 5.0,
            hidActiveSuppressionSeconds: try c.decodeIfPresent(TimeInterval.self, forKey: .hidActiveSuppressionSeconds) ?? 1.5,
            unlockMode: try c.decodeIfPresent(UnlockMode.self, forKey: .unlockMode) ?? .fullAutoPassword,
            sleepDisplayOnLock: try c.decodeIfPresent(Bool.self, forKey: .sleepDisplayOnLock) ?? true,
            batteryStandbyMinutes: try c.decodeIfPresent(Int.self, forKey: .batteryStandbyMinutes) ?? 20,
            enableMeetingProtection: try c.decodeIfPresent(Bool.self, forKey: .enableMeetingProtection) ?? true,
            clearPasswordOnCircuitBreak: try c.decodeIfPresent(Bool.self, forKey: .clearPasswordOnCircuitBreak) ?? true,
            onlyUnlockAutoLockedSession: try c.decodeIfPresent(Bool.self, forKey: .onlyUnlockAutoLockedSession) ?? true
        )
    }

    public var hasBoundTarget: Bool {
        hasCompanionSecret
    }

    public var activeTargetDisplayName: String {
        guard hasCompanionSecret else { return "尚未扫码认主" }
        return companionPeerName.isEmpty ? "已绑定芝麻" : companionPeerName
    }

    public mutating func applyDistancePreset(_ preset: DistancePreset) {
        distancePreset = preset
        if preset == .customCalibrated {
            let gap = max(Self.minHysteresisGap, min(11.0, (calibratedNearRSSI - calibratedFarRSSI) * 0.45))
            lockThresholdRSSI = max(-96.0, min(-48.0, calibratedFarRSSI))
            unlockThresholdRSSI = min(-38.0, max(lockThresholdRSSI + gap, calibratedNearRSSI - 6.0))
        } else {
            let lockRSSI = max(-94.0, min(-54.0, (calibratedNearRSSI - preset.dropFromDeskDB).rounded()))
            let unlockRSSI = min(-38.0, (lockRSSI + preset.returnHysteresisDB).rounded())
            lockThresholdRSSI = lockRSSI
            unlockThresholdRSSI = unlockRSSI
        }
    }

    public mutating func applyRealWorldCalibration(nearRSSI: Double, farRSSI: Double) {
        calibratedNearRSSI = nearRSSI.rounded()
        calibratedFarRSSI = min(calibratedNearRSSI - 10.0, farRSSI.rounded())
        distancePreset = .customCalibrated

        let lockRSSI = max(-95.0, min(-50.0, (calibratedFarRSSI + 1.5).rounded()))
        let desiredGap = max(Self.minHysteresisGap, min(11.0, ((calibratedNearRSSI - lockRSSI) * 0.55).rounded()))
        let unlockRSSI = min(-38.0, (lockRSSI + desiredGap).rounded())

        lockThresholdRSSI = lockRSSI
        unlockThresholdRSSI = unlockRSSI
    }

    public var needsHysteresisAdjustment: Bool {
        lockThresholdRSSI > unlockThresholdRSSI - Self.minHysteresisGap
    }

    public func withEnforcedHysteresis() -> ProximityConfig {
        var copy = self
        if copy.needsHysteresisAdjustment {
            copy.lockThresholdRSSI = copy.unlockThresholdRSSI - Self.minHysteresisGap
        }
        return copy
    }

    public mutating func enforceHysteresis() {
        if needsHysteresisAdjustment {
            lockThresholdRSSI = unlockThresholdRSSI - Self.minHysteresisGap
        }
    }
}

public enum BLEPairingState: Equatable {
    case idle
    case waitingForQRScan(qrContent: String, expiresAt: Date)
    case pairedSuccessfully(deviceName: String)
    case failed(String)
}

public struct RSSISample: Identifiable, Equatable {
    public let id = UUID()
    public let timestamp: Date
    public let rawRSSI: Int
    public let filteredRSSI: Double

    public init(timestamp: Date, rawRSSI: Int, filteredRSSI: Double) {
        self.timestamp = timestamp
        self.rawRSSI = rawRSSI
        self.filteredRSSI = filteredRSSI
    }
}

public enum BluetoothHealthReason: Equatable {
    case poweredOff
    case unauthorized
    case unavailable

    public var description: String {
        switch self {
        case .poweredOff: return "Mac 蓝牙已关闭（暂缓关门防误判）"
        case .unauthorized: return "未授予蓝牙权限"
        case .unavailable: return "蓝牙模块异常"
        }
    }
}

public enum PauseReason: Equatable {
    case disabled
    case noTargetDevice
    case temporary(until: Date)
    case clamshellClosed
    case activeMeetingOrVideo(appName: String)

    public var description: String {
        switch self {
        case .disabled:
            return "守护已关闭"
        case .noTargetDevice:
            return "等待「芝麻」扫码认主"
        case .temporary(let until):
            let mins = max(1, Int(ceil(until.timeIntervalSinceNow / 60.0)))
            return "已暂停守护（剩余约 \(mins) 分钟）"
        case .clamshellClosed:
            return "MacBook 已合盖休眠"
        case .activeMeetingOrVideo(let appName):
            return "会议/视频防误锁（\(appName)）"
        }
    }
}

public enum ProximityState: Equatable {
    case unknown(BluetoothHealthReason)
    case paused(PauseReason)
    case unlockedNear
    case debounceLeaving(remainingSeconds: TimeInterval, suppressedByHID: Bool)
    case lockedAway
    case unlocking(attempt: Int)
    case manualLockCooldown
    case circuitBroken(reason: String)

    public var isDoorOpen: Bool {
        switch self {
        case .unlockedNear, .debounceLeaving, .paused(.activeMeetingOrVideo), .paused(.temporary), .paused(.disabled), .paused(.noTargetDevice), .unknown:
            return true
        case .lockedAway, .unlocking, .manualLockCooldown, .circuitBroken, .paused(.clamshellClosed):
            return false
        }
    }

    public var statusTitle: String {
        switch self {
        case .unknown(let reason):
            return reason.description
        case .paused(let reason):
            return reason.description
        case .unlockedNear:
            return "门已开启 · 守护中"
        case .debounceLeaving(let remaining, let suppressed):
            if suppressed {
                return "正在操作键鼠 · 暂缓关门"
            }
            return String(format: "芝麻远离（%.0fs 后关门）", max(1, ceil(remaining)))
        case .lockedAway:
            return "门已落锁 · 静候芝麻"
        case .unlocking(let attempt):
            return "芝麻开门中（第 \(attempt) 次）..."
        case .manualLockCooldown:
            return "手动关门保护中"
        case .circuitBroken(let reason):
            return "安全熔断：\(reason)"
        }
    }
}

public enum ProximityAction: Equatable {
    case lockScreen
    case wakeAndUnlock
    case clearStoredPasswordDueToFailures
}
