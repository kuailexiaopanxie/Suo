namespace SesameCore;

/// <summary>
/// Multi-signal proximity state machine (1:1 port of Swift SuoCore.ProximityStateMachine):
/// - Parallel HID idle checking (checks HID only at the lock execution gate -> zero serial lag)
/// - Explicit UNKNOWN Bluetooth health guard (never false-locks when Bluetooth toggles off)
/// - Meeting / fullscreen / gaming protection
/// - Auto-locked-only unlock policy (manual Win+L enters ManualLockCooldown)
/// - Circuit breaker with automatic DPAPI password wipe after 2 failed unlock attempts
/// </summary>
public sealed class ProximityStateMachine
{
    public ProximityState State { get; private set; } = new(ProximityStateKind.PausedNoTarget);

    private DateTimeOffset? _leaveConditionStartedAt;
    private DateTimeOffset? _approachConditionStartedAt;
    private DateTimeOffset? _lastAutoLockTriggeredAt;
    private DateTimeOffset? _unlockAttemptStartedAt;
    private int _unlockAttemptCount;
    private DateTimeOffset? _temporaryPauseUntil;
    private DateTimeOffset? _recentSystemWakeAt;

    public int MaxUnlockAttempts { get; }
    public double UnlockRetryIntervalSeconds { get; }

    public ProximityStateMachine(int maxUnlockAttempts = 2, double unlockRetryIntervalSeconds = 4.0)
    {
        MaxUnlockAttempts = Math.Max(1, maxUnlockAttempts);
        UnlockRetryIntervalSeconds = Math.Max(2.0, unlockRetryIntervalSeconds);
    }

    public void PauseTemporarily(int minutes, DateTimeOffset? now = null)
    {
        var until = (now ?? DateTimeOffset.UtcNow).AddMinutes(minutes);
        _temporaryPauseUntil = until;
        ClearTimers();
        State = new ProximityState(ProximityStateKind.PausedTemporary, PausedUntil: until);
    }

    public void ClearTemporaryPause() => _temporaryPauseUntil = null;

    public void ResetCircuitBreaker(bool isScreenLocked)
    {
        _unlockAttemptCount = 0;
        _unlockAttemptStartedAt = null;
        _approachConditionStartedAt = null;
        State = new ProximityState(isScreenLocked ? ProximityStateKind.LockedAway : ProximityStateKind.UnlockedNear);
    }

    public void HandleSystemDidWake(bool isScreenLocked, DateTimeOffset? now = null)
    {
        _recentSystemWakeAt = now ?? DateTimeOffset.UtcNow;
        _leaveConditionStartedAt = null;
        _approachConditionStartedAt = null;
        if (State.Kind is ProximityStateKind.CircuitBroken or ProximityStateKind.ManualLockCooldown)
            return;
        if (isScreenLocked)
            State = new ProximityState(ProximityStateKind.LockedAway);
    }

    public void HandleSystemScreenLocked(DateTimeOffset? now = null)
    {
        var t = now ?? DateTimeOffset.UtcNow;
        _approachConditionStartedAt = null;
        _leaveConditionStartedAt = null;

        if (_lastAutoLockTriggeredAt is DateTimeOffset autoLockTime && (t - autoLockTime).TotalSeconds <= 3.5)
        {
            State = new ProximityState(ProximityStateKind.LockedAway);
            return;
        }

        if (State.Kind is ProximityStateKind.UnlockedNear or ProximityStateKind.DebounceLeaving or ProximityStateKind.ManualLockCooldown)
        {
            State = new ProximityState(ProximityStateKind.ManualLockCooldown);
        }
    }

    public void HandleSystemScreenUnlocked()
    {
        _unlockAttemptCount = 0;
        _unlockAttemptStartedAt = null;
        _approachConditionStartedAt = null;
        _leaveConditionStartedAt = null;
        _lastAutoLockTriggeredAt = null;

        if (State.Kind is ProximityStateKind.UnknownBluetooth
            or ProximityStateKind.PausedDisabled
            or ProximityStateKind.PausedNoTarget
            or ProximityStateKind.PausedTemporary
            or ProximityStateKind.PausedClamshellClosed
            or ProximityStateKind.PausedActiveMeetingOrFullscreen)
        {
            return;
        }

        State = new ProximityState(ProximityStateKind.UnlockedNear);
    }

    public ProximityAction EvaluateTick(
        DateTimeOffset now,
        double? filteredRssi,
        DateTimeOffset? lastPacketAt,
        bool isScreenLocked,
        double hidIdleSeconds,
        bool isClamshellClosed,
        BluetoothHealthReason bluetoothHealthIssue,
        string? activeMeetingOrFullscreenApp,
        bool isCompanionLinkLost,
        ProximityConfig config)
    {
        // 1. Explicit UNKNOWN Bluetooth guard
        if (bluetoothHealthIssue != BluetoothHealthReason.None)
        {
            ClearTimers();
            State = new ProximityState(ProximityStateKind.UnknownBluetooth, BluetoothIssue: bluetoothHealthIssue);
            return ProximityAction.None;
        }

        // 2. Pause overrides
        if (!config.IsMonitoringEnabled)
        {
            ClearTimers();
            State = new ProximityState(ProximityStateKind.PausedDisabled);
            return ProximityAction.None;
        }

        if (!config.HasCompanionSecret)
        {
            ClearTimers();
            State = new ProximityState(ProximityStateKind.PausedNoTarget);
            return ProximityAction.None;
        }

        if (_temporaryPauseUntil is DateTimeOffset until)
        {
            if (now < until)
            {
                State = new ProximityState(ProximityStateKind.PausedTemporary, PausedUntil: until);
                return ProximityAction.None;
            }
            _temporaryPauseUntil = null;
        }

        if (isClamshellClosed)
        {
            ClearTimers();
            State = new ProximityState(ProximityStateKind.PausedClamshellClosed);
            return ProximityAction.None;
        }

        if (config.EnableMeetingProtection && !isScreenLocked && !string.IsNullOrWhiteSpace(activeMeetingOrFullscreenApp))
        {
            ClearTimers();
            State = new ProximityState(
                ProximityStateKind.PausedActiveMeetingOrFullscreen,
                DetailText: activeMeetingOrFullscreenApp);
            return ProximityAction.None;
        }

        // Recover out of paused / unknown states
        if (State.Kind is ProximityStateKind.UnknownBluetooth
            or ProximityStateKind.PausedDisabled
            or ProximityStateKind.PausedNoTarget
            or ProximityStateKind.PausedTemporary
            or ProximityStateKind.PausedClamshellClosed
            or ProximityStateKind.PausedActiveMeetingOrFullscreen)
        {
            State = new ProximityState(isScreenLocked
                ? (config.OnlyUnlockAutoLockedSession ? ProximityStateKind.ManualLockCooldown : ProximityStateKind.LockedAway)
                : ProximityStateKind.UnlockedNear);
        }

        bool isLockTransitionInFlight = _lastAutoLockTriggeredAt is DateTimeOffset tLock && (now - tLock).TotalSeconds < 3.0;
        if (!isScreenLocked && !isLockTransitionInFlight &&
            State.Kind is ProximityStateKind.LockedAway or ProximityStateKind.Unlocking or ProximityStateKind.ManualLockCooldown)
        {
            HandleSystemScreenUnlocked();
        }

        double packetAge = lastPacketAt is DateTimeOffset seen ? (now - seen).TotalSeconds : double.PositiveInfinity;
        bool isSignalLost = isCompanionLinkLost || packetAge >= config.SignalLostTimeoutSeconds;
        bool isBelowLockThreshold = (filteredRssi is double r1 && r1 <= config.LockThresholdRssi) || isSignalLost;
        bool isRecoveredFromLeaving = !isSignalLost && filteredRssi is double r2 && r2 > config.LockThresholdRssi + 2.5;
        bool isStrongForUnlock = !isCompanionLinkLost && packetAge < 4.5 && filteredRssi is double r3 && r3 >= config.UnlockThresholdRssi;

        switch (State.Kind)
        {
            case ProximityStateKind.CircuitBroken:
                return ProximityAction.None;

            case ProximityStateKind.UnlockedNear:
                if (isScreenLocked)
                {
                    State = new ProximityState(ProximityStateKind.ManualLockCooldown);
                    return ProximityAction.None;
                }
                if (isBelowLockThreshold)
                {
                    _leaveConditionStartedAt ??= now;
                    bool suppressed = hidIdleSeconds < config.HidActiveSuppressionSeconds;
                    State = new ProximityState(
                        ProximityStateKind.DebounceLeaving,
                        RemainingSeconds: config.LeaveConfirmSeconds,
                        SuppressedByHid: suppressed);
                }
                else
                {
                    _leaveConditionStartedAt = null;
                }
                return ProximityAction.None;

            case ProximityStateKind.DebounceLeaving:
                if (isRecoveredFromLeaving)
                {
                    _leaveConditionStartedAt = null;
                    State = new ProximityState(ProximityStateKind.UnlockedNear);
                    return ProximityAction.None;
                }

                var started = _leaveConditionStartedAt ?? now;
                _leaveConditionStartedAt = started;
                double remaining = Math.Max(0, config.LeaveConfirmSeconds - (now - started).TotalSeconds);
                bool typingNow = hidIdleSeconds < config.HidActiveSuppressionSeconds;

                if (remaining <= 0)
                {
                    if (typingNow)
                    {
                        State = new ProximityState(
                            ProximityStateKind.DebounceLeaving,
                            RemainingSeconds: 0,
                            SuppressedByHid: true);
                        return ProximityAction.None;
                    }
                    _leaveConditionStartedAt = null;
                    _lastAutoLockTriggeredAt = now;
                    State = new ProximityState(ProximityStateKind.LockedAway);
                    return ProximityAction.LockScreen;
                }

                State = new ProximityState(
                    ProximityStateKind.DebounceLeaving,
                    RemainingSeconds: remaining,
                    SuppressedByHid: typingNow);
                return ProximityAction.None;

            case ProximityStateKind.ManualLockCooldown:
                if (!config.OnlyUnlockAutoLockedSession)
                {
                    if (isBelowLockThreshold)
                    {
                        var s = _leaveConditionStartedAt ?? now;
                        _leaveConditionStartedAt = s;
                        if ((now - s).TotalSeconds >= config.LeaveConfirmSeconds)
                        {
                            _leaveConditionStartedAt = null;
                            State = new ProximityState(ProximityStateKind.LockedAway);
                        }
                    }
                    else
                    {
                        _leaveConditionStartedAt = null;
                    }
                }
                return ProximityAction.None;

            case ProximityStateKind.LockedAway:
                if (!isScreenLocked && !isLockTransitionInFlight)
                {
                    State = new ProximityState(ProximityStateKind.UnlockedNear);
                    return ProximityAction.None;
                }
                if (!isScreenLocked) return ProximityAction.None;

                if (isStrongForUnlock)
                {
                    var s = _approachConditionStartedAt ?? now;
                    _approachConditionStartedAt = s;

                    double requiredConfirm = (_recentSystemWakeAt is DateTimeOffset wake && (now - wake).TotalSeconds <= 10.0)
                        ? Math.Min(0.3, config.UnlockConfirmSeconds)
                        : config.UnlockConfirmSeconds;

                    if ((now - s).TotalSeconds >= requiredConfirm)
                    {
                        _approachConditionStartedAt = null;
                        _unlockAttemptCount = 1;
                        _unlockAttemptStartedAt = now;
                        State = new ProximityState(ProximityStateKind.Unlocking, UnlockAttempt: 1);
                        return ProximityAction.WakeAndUnlock;
                    }
                }
                else
                {
                    _approachConditionStartedAt = null;
                }
                return ProximityAction.None;

            case ProximityStateKind.Unlocking:
                if (!isScreenLocked)
                {
                    HandleSystemScreenUnlocked();
                    return ProximityAction.None;
                }

                var attemptStart = _unlockAttemptStartedAt ?? now;
                if ((now - attemptStart).TotalSeconds >= UnlockRetryIntervalSeconds)
                {
                    if (_unlockAttemptCount < MaxUnlockAttempts)
                    {
                        if (isStrongForUnlock)
                        {
                            _unlockAttemptCount++;
                            _unlockAttemptStartedAt = now;
                            State = new ProximityState(ProximityStateKind.Unlocking, UnlockAttempt: _unlockAttemptCount);
                            return ProximityAction.WakeAndUnlock;
                        }
                        _unlockAttemptCount = 0;
                        _unlockAttemptStartedAt = null;
                        State = new ProximityState(ProximityStateKind.LockedAway);
                        return ProximityAction.None;
                    }

                    if (config.ClearPasswordOnCircuitBreak)
                    {
                        State = new ProximityState(
                            ProximityStateKind.CircuitBroken,
                            DetailText: $"连续 {MaxUnlockAttempts} 次解锁失败，已自动清除本机安全存储中的密码");
                        return ProximityAction.ClearStoredPasswordDueToFailures;
                    }

                    State = new ProximityState(
                        ProximityStateKind.CircuitBroken,
                        DetailText: $"连续 {MaxUnlockAttempts} 次未解锁，请检查本机登录凭据或解锁服务");
                    return ProximityAction.None;
                }
                return ProximityAction.None;

            default:
                return ProximityAction.None;
        }
    }

    private void ClearTimers()
    {
        _leaveConditionStartedAt = null;
        _approachConditionStartedAt = null;
        _unlockAttemptStartedAt = null;
    }
}
