import Foundation

/// Multi-signal proximity state machine featuring:
/// - Parallel HID idle checking (eliminates serial 4s+6s lag: checks HID right at lock execution moment!)
/// - Explicit `UNKNOWN` Bluetooth health guard (never false-locks when Bluetooth toggles off)
/// - Video meeting / fullscreen playback protection (`activeMeetingApp`)
/// - Auto-locked-only unlock policy (`manualLockCooldown`)
/// - Circuit breaker with optional automatic Keychain password wipe after 2 failed attempts
public final class ProximityStateMachine {
    public private(set) var state: ProximityState = .paused(.noTargetDevice)

    private var leaveConditionStartedAt: Date?
    private var approachConditionStartedAt: Date?
    private var lastAutoLockTriggeredAt: Date?
    private var unlockAttemptStartedAt: Date?
    private var unlockAttemptCount: Int = 0
    private var temporaryPauseUntil: Date?
    private var recentSystemWakeAt: Date?

    public let maxUnlockAttempts: Int
    public let unlockRetryIntervalSeconds: TimeInterval

    public init(
        maxUnlockAttempts: Int = 2,
        unlockRetryIntervalSeconds: TimeInterval = 4.0
    ) {
        self.maxUnlockAttempts = max(1, maxUnlockAttempts)
        self.unlockRetryIntervalSeconds = max(2.0, unlockRetryIntervalSeconds)
    }

    public func pauseTemporarily(minutes: Int, now: Date = Date()) {
        let until = now.addingTimeInterval(TimeInterval(minutes * 60))
        temporaryPauseUntil = until
        clearTimers()
        state = .paused(.temporary(until: until))
    }

    public func clearTemporaryPause() {
        temporaryPauseUntil = nil
    }

    public func resetCircuitBreaker(isScreenLocked: Bool) {
        unlockAttemptCount = 0
        unlockAttemptStartedAt = nil
        approachConditionStartedAt = nil
        state = isScreenLocked ? .lockedAway : .unlockedNear
    }

    public func handleSystemDidWake(now: Date = Date(), isScreenLocked: Bool) {
        recentSystemWakeAt = now
        leaveConditionStartedAt = nil
        approachConditionStartedAt = nil
        if case .circuitBroken = state { return }
        if case .manualLockCooldown = state { return }
        if isScreenLocked {
            state = .lockedAway
        }
    }

    public func handleSystemScreenLocked(now: Date = Date()) {
        approachConditionStartedAt = nil
        leaveConditionStartedAt = nil

        if let autoLockTime = lastAutoLockTriggeredAt, now.timeIntervalSince(autoLockTime) <= 3.5 {
            state = .lockedAway
            return
        }

        switch state {
        case .lockedAway, .unlocking, .circuitBroken, .paused, .unknown:
            break
        case .unlockedNear, .debounceLeaving, .manualLockCooldown:
            state = .manualLockCooldown
        }
    }

    public func handleSystemScreenUnlocked(now: Date = Date()) {
        unlockAttemptCount = 0
        unlockAttemptStartedAt = nil
        approachConditionStartedAt = nil
        leaveConditionStartedAt = nil
        lastAutoLockTriggeredAt = nil

        if case .paused = state { return }
        if case .unknown = state { return }
        state = .unlockedNear
    }

    /// Evaluates one periodic tick and returns any side-effect action to perform.
    public func evaluateTick(
        now: Date = Date(),
        filteredRSSI: Double?,
        lastPacketAt: Date?,
        isScreenLocked: Bool,
        hidIdleSeconds: TimeInterval,
        isClamshellClosed: Bool,
        bluetoothHealthIssue: BluetoothHealthReason? = nil,
        activeMeetingApp: String? = nil,
        isCompanionLinkLost: Bool = false,
        config: ProximityConfig
    ) -> ProximityAction? {
        // 1. Explicit UNKNOWN state: Bluetooth turned off / unauthorized / hardware reset -> NEVER false-lock!
        if let btIssue = bluetoothHealthIssue {
            clearTimers()
            state = .unknown(btIssue)
            return nil
        }

        // 2. Check pause overrides
        if !config.isMonitoringEnabled {
            clearTimers()
            state = .paused(.disabled)
            return nil
        }

        if !config.hasBoundTarget {
            clearTimers()
            state = .paused(.noTargetDevice)
            return nil
        }

        if let until = temporaryPauseUntil {
            if now < until {
                state = .paused(.temporary(until: until))
                return nil
            } else {
                temporaryPauseUntil = nil
            }
        }

        if isClamshellClosed {
            clearTimers()
            state = .paused(.clamshellClosed)
            return nil
        }

        // 3. Video meeting / fullscreen video protection (when unlocked)
        if config.enableMeetingProtection, !isScreenLocked, let meetingApp = activeMeetingApp, !meetingApp.isEmpty {
            clearTimers()
            state = .paused(.activeMeetingOrVideo(appName: meetingApp))
            return nil
        }

        // Recover out of paused / unknown states
        switch state {
        case .paused, .unknown:
            state = isScreenLocked ? (config.onlyUnlockAutoLockedSession ? .manualLockCooldown : .lockedAway) : .unlockedNear
        default:
            break
        }

        let isLockTransitionInFlight = lastAutoLockTriggeredAt.map { now.timeIntervalSince($0) < 3.0 } ?? false
        if !isScreenLocked && !isLockTransitionInFlight {
            switch state {
            case .lockedAway, .unlocking, .manualLockCooldown:
                handleSystemScreenUnlocked(now: now)
            default:
                break
            }
        }

        // Signal evaluation
        let packetAge: TimeInterval = lastPacketAt.map { now.timeIntervalSince($0) } ?? .infinity
        let isSignalLost = isCompanionLinkLost || (packetAge >= config.signalLostTimeoutSeconds)
        let isBelowLockThreshold = (filteredRSSI.map { $0 <= config.lockThresholdRSSI } ?? false) || isSignalLost
        let isRecoveredFromLeaving = !isSignalLost && (filteredRSSI.map { $0 > config.lockThresholdRSSI + 2.5 } ?? false)
        let isStrongForUnlock = !isCompanionLinkLost && (packetAge < 4.5) && (filteredRSSI.map { $0 >= config.unlockThresholdRSSI } ?? false)

        switch state {
        case .paused, .unknown:
            return nil

        case .circuitBroken:
            return nil

        case .unlockedNear:
            if isScreenLocked {
                state = .manualLockCooldown
                return nil
            }
            if isBelowLockThreshold {
                // PARALLEL HID DESIGN: start countdown immediately instead of waiting for HID idle first!
                leaveConditionStartedAt = leaveConditionStartedAt ?? now
                let suppressed = hidIdleSeconds < config.hidActiveSuppressionSeconds
                state = .debounceLeaving(remainingSeconds: config.leaveConfirmSeconds, suppressedByHID: suppressed)
            } else {
                leaveConditionStartedAt = nil
            }
            return nil

        case .debounceLeaving:
            if isRecoveredFromLeaving {
                leaveConditionStartedAt = nil
                state = .unlockedNear
                return nil
            }

            let started = leaveConditionStartedAt ?? now
            leaveConditionStartedAt = started
            let elapsed = now.timeIntervalSince(started)
            let remaining = max(0, config.leaveConfirmSeconds - elapsed)
            let isTypingRightNow = hidIdleSeconds < config.hidActiveSuppressionSeconds

            if remaining <= 0 {
                // Check HID only at the execution gate: if user literally touched keyboard/trackpad in last ~1.5s, hold off!
                if isTypingRightNow {
                    state = .debounceLeaving(remainingSeconds: 0, suppressedByHID: true)
                    return nil
                }
                leaveConditionStartedAt = nil
                lastAutoLockTriggeredAt = now
                state = .lockedAway
                return .lockScreen
            } else {
                state = .debounceLeaving(remainingSeconds: remaining, suppressedByHID: isTypingRightNow)
                return nil
            }

        case .manualLockCooldown:
            // When `onlyUnlockAutoLockedSession` is true, manually locked sessions stay protected until user unlocks
            // OR (when false) graduate to lockedAway after genuinely leaving.
            if !config.onlyUnlockAutoLockedSession {
                if isBelowLockThreshold {
                    let started = leaveConditionStartedAt ?? now
                    leaveConditionStartedAt = started
                    if now.timeIntervalSince(started) >= config.leaveConfirmSeconds {
                        leaveConditionStartedAt = nil
                        state = .lockedAway
                    }
                } else {
                    leaveConditionStartedAt = nil
                }
            }
            return nil

        case .lockedAway:
            if !isScreenLocked && !isLockTransitionInFlight {
                state = .unlockedNear
                return nil
            }
            guard isScreenLocked else {
                return nil
            }

            if isStrongForUnlock {
                let started = approachConditionStartedAt ?? now
                approachConditionStartedAt = started

                let requiredConfirm: TimeInterval
                if let wakeTime = recentSystemWakeAt, now.timeIntervalSince(wakeTime) <= 10.0 {
                    requiredConfirm = min(0.3, config.unlockConfirmSeconds)
                } else {
                    requiredConfirm = config.unlockConfirmSeconds
                }

                if now.timeIntervalSince(started) >= requiredConfirm {
                    approachConditionStartedAt = nil
                    unlockAttemptCount = 1
                    unlockAttemptStartedAt = now
                    state = .unlocking(attempt: 1)
                    return .wakeAndUnlock
                }
            } else {
                approachConditionStartedAt = nil
            }
            return nil

        case .unlocking:
            guard isScreenLocked else {
                handleSystemScreenUnlocked(now: now)
                return nil
            }

            let started = unlockAttemptStartedAt ?? now
            if now.timeIntervalSince(started) >= unlockRetryIntervalSeconds {
                if unlockAttemptCount < maxUnlockAttempts {
                    if isStrongForUnlock {
                        unlockAttemptCount += 1
                        unlockAttemptStartedAt = now
                        state = .unlocking(attempt: unlockAttemptCount)
                        return .wakeAndUnlock
                    } else {
                        unlockAttemptCount = 0
                        unlockAttemptStartedAt = nil
                        state = .lockedAway
                        return nil
                    }
                } else {
                    if config.clearPasswordOnCircuitBreak {
                        state = .circuitBroken(reason: "连续 \(maxUnlockAttempts) 次失败，已自动清除钥匙串密码以保安全")
                        return .clearStoredPasswordDueToFailures
                    } else {
                        state = .circuitBroken(reason: "连续 \(maxUnlockAttempts) 次未解锁，请核对钥匙串密码或辅助功能权限")
                        return nil
                    }
                }
            }
            return nil
        }
    }

    private func clearTimers() {
        leaveConditionStartedAt = nil
        approachConditionStartedAt = nil
        unlockAttemptStartedAt = nil
    }
}
