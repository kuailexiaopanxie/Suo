using System.Runtime.InteropServices;
using SesameCore;

namespace SesameEngine;

/// <summary>
/// Full proximity auto-lock / auto-unlock coordinator engine for Windows 10/11 laptops.
/// Runs identically inside SesameService (Mode A Session-0 Service) OR embedded inside SesameApp
/// (Mode B zero-admin standalone mode).
/// </summary>
public sealed class SesameCoordinatorEngine : IDisposable
{
    private readonly bool _runningInSystemService;
    private readonly DpapiSecretStore _store;
    private readonly WindowsBluetoothGattServer _gattServer;
    private readonly WindowsLaptopPowerAndSessionMonitor _powerMonitor;
    private readonly CredentialProviderPipeBridge? _credBridge;
    private readonly ProximityStateMachine _fsm = new();
    private readonly object _lock = new();

    private ProximityConfig _config;
    private BluetoothHealthReason _bluetoothHealth = BluetoothHealthReason.None;
    private bool _isCompanionConnected;
    private DeviceMotionState _companionMotionState = DeviceMotionState.Unknown;
    private int? _currentRawRssi;
    private double? _currentFilteredRssi;
    private double? _lastMeasuredFilteredRssi;
    private DateTimeOffset? _lastPacketAt;
    private int _lastSampleIntervalMs;
    private List<RssiSample> _rssiSamples = new();
    private string? _activeMeetingApp;
    private bool _isRunningSelfTest;
    private bool _isRecoveringGuard;
    private DateTimeOffset? _recoveringStartedAt;
    private string _lastUnlockOutcomeText = "尚未触发";
    private bool? _lastUnlockSucceeded;
    private bool _unlockInFlight;

    private PairingUiPhase _pairingPhase = PairingUiPhase.Idle;
    private string _pairingQrContent = "";
    private DateTimeOffset? _pairingQrExpiresAt;
    private string _pairingMessage = "";

    private CalibrationUiPhase _calibrationPhase = CalibrationUiPhase.Idle;
    private double _calibrationProgress;
    private double _calibrationNearRssi;
    private double _calibrationFarRssi;
    private string _calibrationMessage = "";
    private readonly List<double> _calibrationSamples = new();
    private Timer? _calibrationTimer;

    private Timer? _heartbeatTimer;
    private int _heartbeatIntervalMs = 1200;
    private DateTimeOffset _lastSlowPollAt = DateTimeOffset.MinValue;
    private bool _cachedClamshellUndocked;
    private string? _cachedMeetingApp;
    private string? _reportedDesktopMeetingApp;
    private DateTimeOffset _reportedDesktopMeetingAt = DateTimeOffset.MinValue;
    private bool? _lastSentHighFreq;
    private bool? _lastSentLocked;
    private bool _started;

    public event Action<EngineStatusSnapshot>? SnapshotChanged;

    public SesameCoordinatorEngine(bool runningInSystemService)
    {
        _runningInSystemService = runningInSystemService;
        _store = new DpapiSecretStore(machineWideServiceStorage: runningInSystemService);
        _config = _store.LoadConfig();
        _powerMonitor = new WindowsLaptopPowerAndSessionMonitor();
        _gattServer = new WindowsBluetoothGattServer
        {
            IsRunningInSystemService = runningInSystemService,
            IsCredentialProviderRegistered = _powerMonitor.IsCredentialProviderRegistered()
        };
        if (runningInSystemService)
        {
            _credBridge = new CredentialProviderPipeBridge();
            _credBridge.ProviderEventReceived += OnCredProviderTelemetry;
        }
        WireCallbacks();
    }

    public async Task StartAsync()
    {
        if (_started) return;
        _started = true;
        _credBridge?.Start();
        await SyncGattServerAsync();
        RescheduleHeartbeatIfNeeded();
        EvaluateTickNow();
    }

    public void NotifyLidStateChanged(bool closed)
    {
        _powerMonitor.UpdateLidClosedState(closed);
        _lastSlowPollAt = DateTimeOffset.MinValue;
        EvaluateTickNow();
    }

    public void NotifySystemWake()
    {
        _gattServer.ResetFilter();
        _gattServer.TriggerImmediateChallenge();
        bool locked = _powerMonitor.IsActiveSessionLocked(_runningInSystemService);
        lock (_lock)
        {
            _fsm.HandleSystemDidWake(locked);
            _lastSlowPollAt = DateTimeOffset.MinValue;
        }
        EvaluateTickNow();
    }

    public void NotifySessionLocked()
    {
        _powerMonitor.SetScmSessionLockedHint(true);
        if (_isRunningSelfTest) return;
        lock (_lock)
        {
            _fsm.HandleSystemScreenLocked();
            if (_fsm.State.Kind == ProximityStateKind.LockedAway)
            {
                _powerMonitor.UpdateStandbyAssertionForLockedState(_config.BatteryStandbyMinutes);
            }
        }
        SyncRuntimeFlags(highFrequency: true, isScreenLocked: true);
        NotifySnapshotChanged();
    }

    public void NotifySessionUnlocked()
    {
        _powerMonitor.SetScmSessionLockedHint(false);
        _powerMonitor.ReleaseStandbyAssertion();
        lock (_lock)
        {
            _fsm.HandleSystemScreenUnlocked();
            _lastSlowPollAt = DateTimeOffset.MinValue;
        }
        SyncRuntimeFlags(highFrequency: false, isScreenLocked: false);
        NotifySnapshotChanged();
    }

    public EngineStatusSnapshot GetSnapshot()
    {
        lock (_lock)
        {
            var (onAc, _) = _powerMonitor.GetPowerStatus();
            var diag = _gattServer.GetDiagnosticsSnapshot() with
            {
                IsRunningInSystemService = _runningInSystemService,
                IsCredentialProviderRegistered = _powerMonitor.IsCredentialProviderRegistered(),
                ConnectedCredProviderCount = _credBridge?.ConnectedClientCount ?? 0,
                LastCredProviderStatus = _credBridge?.LastProviderStatus
            };

            return new EngineStatusSnapshot
            {
                Config = CloneConfig(_config),
                State = _fsm.State,
                BluetoothHealth = _bluetoothHealth,
                IsCompanionConnected = _isCompanionConnected,
                CurrentRawRssi = _currentRawRssi,
                CurrentFilteredRssi = _currentFilteredRssi,
                LastPacketAt = _lastPacketAt,
                LastSampleIntervalMs = _lastSampleIntervalMs,
                RssiSamples = _rssiSamples.ToList(),
                ActiveMeetingOrFullscreenApp = _activeMeetingApp,
                HasStoredWindowsCredential = _store.HasWindowsCredential(),
                StoredWindowsAccountName = _store.ReadStoredWindowsAccountDisplay(),
                PowerStatusBadge = _powerMonitor.GetPowerStatusBadge(),
                IsOnAcPower = onAc,
                IsRunningSelfTest = _isRunningSelfTest,
                IsRecoveringGuard = _isRecoveringGuard,
                LastUnlockOutcomeText = _lastUnlockOutcomeText,
                LastUnlockSucceeded = _lastUnlockSucceeded,
                PairingPhase = _pairingPhase,
                PairingQrContent = _pairingQrContent,
                PairingQrExpiresAt = _pairingQrExpiresAt,
                PairingMessage = _pairingMessage,
                CalibrationPhase = _calibrationPhase,
                CalibrationProgress = _calibrationProgress,
                CalibrationNearRssi = _calibrationNearRssi,
                CalibrationFarRssi = _calibrationFarRssi,
                CalibrationMessage = _calibrationMessage,
                Diagnostics = diag
            };
        }
    }

    public async Task<PipeCommandResponse> HandleCommandAsync(PipeCommandRequest req)
    {
        try
        {
            switch (req.Action)
            {
                case "GET_STATUS":
                    return new PipeCommandResponse { Ok = true, Status = GetSnapshot() };

                case "UPDATE_CONFIG":
                    if (req.Config is not null)
                    {
                        await UpdateConfigAsync(req.Config);
                    }
                    return new PipeCommandResponse { Ok = true, Status = GetSnapshot() };

                case "SELECT_PRESET":
                    if (Enum.TryParse<DistancePreset>(req.StringArg, out var preset))
                    {
                        lock (_lock)
                        {
                            _config.ApplyDistancePreset(preset);
                            _store.SaveConfig(_config);
                        }
                        NotifySnapshotChanged();
                    }
                    return new PipeCommandResponse { Ok = true, Status = GetSnapshot() };

                case "RENAME_PEER":
                    lock (_lock)
                    {
                        _config.CompanionCustomName = (req.StringArg ?? "").Trim();
                        _store.SaveConfig(_config);
                    }
                    NotifySnapshotChanged();
                    return new PipeCommandResponse { Ok = true, Status = GetSnapshot() };

                case "START_QR_PAIRING":
                    await StartQrPairingAsync();
                    return new PipeCommandResponse { Ok = true, Status = GetSnapshot() };

                case "CANCEL_QR_PAIRING":
                    _gattServer.CancelQrPairing();
                    return new PipeCommandResponse { Ok = true, Status = GetSnapshot() };

                case "UNBIND":
                    await UnbindAsync();
                    return new PipeCommandResponse { Ok = true, Status = GetSnapshot() };

                case "RETRY_CONNECTION":
                    await RetryConnectionAsync();
                    return new PipeCommandResponse { Ok = true, Status = GetSnapshot() };

                case "PAUSE_MINUTES":
                    PauseForMinutes(Math.Max(1, req.IntArg));
                    return new PipeCommandResponse { Ok = true, Status = GetSnapshot() };

                case "RESUME":
                    await ResumeMonitoringAsync();
                    return new PipeCommandResponse { Ok = true, Status = GetSnapshot() };

                case "RESET_CIRCUIT_BREAKER":
                    lock (_lock) _fsm.ResetCircuitBreaker(_powerMonitor.IsActiveSessionLocked(_runningInSystemService));
                    NotifySnapshotChanged();
                    return new PipeCommandResponse { Ok = true, Status = GetSnapshot() };

                case "SAVE_WIN_CREDENTIAL_EX":
                    // StringArg = "domain\username" or "username", StringArg2 = password
                    SaveWindowsCredentialEncoded(req.StringArg ?? "", req.StringArg2 ?? "");
                    return new PipeCommandResponse { Ok = true, Status = GetSnapshot() };

                case "CLEAR_WIN_CREDENTIAL":
                    _store.DeleteWindowsCredential();
                    NotifySnapshotChanged();
                    return new PipeCommandResponse { Ok = true, Status = GetSnapshot() };

                case "START_CAL_NEAR":
                    StartCalibrationStep1Near();
                    return new PipeCommandResponse { Ok = true, Status = GetSnapshot() };

                case "START_CAL_FAR":
                    StartCalibrationStep2Far(req.DoubleArg);
                    return new PipeCommandResponse { Ok = true, Status = GetSnapshot() };

                case "CANCEL_CAL":
                    CancelCalibration();
                    return new PipeCommandResponse { Ok = true, Status = GetSnapshot() };

                case "SELF_TEST":
                    _ = RunSelfTestAsync();
                    return new PipeCommandResponse { Ok = true, Status = GetSnapshot() };

                case "NOTIFY_LID":
                    NotifyLidStateChanged(req.IntArg == 0);
                    return new PipeCommandResponse { Ok = true, Status = GetSnapshot() };

                case "NOTIFY_DESKTOP_CONTEXT":
                    lock (_lock)
                    {
                        _reportedDesktopMeetingApp = string.IsNullOrWhiteSpace(req.StringArg) ? null : req.StringArg.Trim();
                        _reportedDesktopMeetingAt = DateTimeOffset.UtcNow;
                    }
                    EvaluateTickNow();
                    return new PipeCommandResponse { Ok = true, Status = GetSnapshot() };

                default:
                    return new PipeCommandResponse { Ok = false, Error = $"Unknown command: {req.Action}" };
            }
        }
        catch (Exception ex)
        {
            return new PipeCommandResponse { Ok = false, Error = ex.Message, Status = GetSnapshot() };
        }
    }

    public async Task UpdateConfigAsync(ProximityConfig updated)
    {
        updated.HasCompanionSecret = _store.HasCompanionSecret();
        updated.EnforceHysteresis();
        lock (_lock)
        {
            _config = updated;
            _store.SaveConfig(_config);
        }
        await SyncGattServerAsync();
        EvaluateTickNow();
    }

    public void SaveWindowsCredentialEncoded(string accountInput, string password)
    {
        string domain = "";
        string user = accountInput.Trim();
        int slash = user.IndexOf('\\');
        if (slash >= 0)
        {
            domain = user[..slash];
            user = user[(slash + 1)..];
        }
        if (string.IsNullOrWhiteSpace(user))
        {
            user = Environment.UserName;
        }
        _store.SaveWindowsCredential(domain, user, password);
        lock (_lock)
        {
            if (_fsm.State.Kind == ProximityStateKind.CircuitBroken)
            {
                _fsm.ResetCircuitBreaker(_powerMonitor.IsActiveSessionLocked(_runningInSystemService));
            }
        }
        NotifySnapshotChanged();
    }

    public async Task StartQrPairingAsync()
    {
        string id;
        lock (_lock) id = _config.DeviceId.ToString();
        await _gattServer.StartQrPairingAsync(id, Environment.MachineName);
    }

    public async Task UnbindAsync()
    {
        _store.DeleteCompanionSecret();
        _powerMonitor.ReleaseStandbyAssertion();
        lock (_lock)
        {
            _config.HasCompanionSecret = false;
            _config.CompanionPeerName = "";
            _config.CompanionCustomName = "";
            _store.SaveConfig(_config);
            _isCompanionConnected = false;
            _currentRawRssi = null;
            _currentFilteredRssi = null;
            _lastMeasuredFilteredRssi = null;
            _lastPacketAt = null;
            _lastSampleIntervalMs = 0;
            _rssiSamples.Clear();
            _pairingPhase = PairingUiPhase.Idle;
            _calibrationPhase = CalibrationUiPhase.Idle;
        }
        await SyncGattServerAsync();
        EvaluateTickNow();
    }

    public async Task RetryConnectionAsync()
    {
        lock (_lock)
        {
            _isRecoveringGuard = true;
            _recoveringStartedAt = DateTimeOffset.UtcNow;
        }
        await SyncGattServerAsync();
        await _gattServer.RetryConnectionAsync();
        RescheduleHeartbeatIfNeeded();
        NotifySnapshotChanged();
    }

    public void PauseForMinutes(int minutes)
    {
        _powerMonitor.ReleaseStandbyAssertion();
        lock (_lock) _fsm.PauseTemporarily(minutes);
        NotifySnapshotChanged();
    }

    public async Task ResumeMonitoringAsync()
    {
        bool needsRetry;
        lock (_lock)
        {
            _fsm.ClearTemporaryPause();
            _config.IsMonitoringEnabled = true;
            _store.SaveConfig(_config);
            needsRetry = _config.HasCompanionSecret && !_isCompanionConnected;
            if (needsRetry)
            {
                _isRecoveringGuard = true;
                _recoveringStartedAt = DateTimeOffset.UtcNow;
            }
        }
        await SyncGattServerAsync();
        if (needsRetry) await _gattServer.RetryConnectionAsync();
        EvaluateTickNow();
    }

    public async Task RunSelfTestAsync()
    {
        lock (_lock)
        {
            if (_isRunningSelfTest) return;
            _isRunningSelfTest = true;
        }
        NotifySnapshotChanged();
        try
        {
            await Task.Delay(1200);
            ExecuteLockWorkstation(sleepDisplay: false);
            await Task.Delay(2600);
            await ExecuteWakeAndUnlockAsync();
        }
        finally
        {
            lock (_lock) _isRunningSelfTest = false;
            NotifySnapshotChanged();
        }
    }

    public void StartCalibrationStep1Near()
    {
        lock (_lock)
        {
            if (!_config.HasCompanionSecret)
            {
                _calibrationPhase = CalibrationUiPhase.Failed;
                _calibrationMessage = "请先用手机「芝麻」完成扫码认主";
                NotifySnapshotChanged();
                return;
            }
            _calibrationTimer?.Dispose();
            _calibrationSamples.Clear();
            _calibrationPhase = CalibrationUiPhase.SamplingNear;
            _calibrationProgress = 0;
            _calibrationMessage = "第 1 步：请保持日常工位坐姿，把手机放在平时位置...";
        }

        SyncRuntimeFlags(highFrequency: true, isScreenLocked: false);
        _gattServer.TriggerImmediateChallenge();
        NotifySnapshotChanged();

        var start = DateTimeOffset.UtcNow;
        const double duration = 3.2;
        _calibrationTimer = new Timer(_ =>
        {
            bool done = false;
            lock (_lock)
            {
                if (_lastMeasuredFilteredRssi is double r &&
                    _lastPacketAt is DateTimeOffset seen &&
                    (DateTimeOffset.UtcNow - seen).TotalSeconds < 3.0)
                {
                    _calibrationSamples.Add(r);
                }
                double elapsed = (DateTimeOffset.UtcNow - start).TotalSeconds;
                _calibrationProgress = Math.Min(1.0, elapsed / duration);
                if (elapsed >= duration)
                {
                    done = true;
                    if (_calibrationSamples.Count == 0)
                    {
                        _calibrationPhase = CalibrationUiPhase.Failed;
                        _calibrationMessage = "未收到有效手机信号，请确保手机「芝麻」处于连接状态";
                    }
                    else
                    {
                        _calibrationSamples.Sort();
                        _calibrationNearRssi = _calibrationSamples[_calibrationSamples.Count / 2];
                        _calibrationPhase = CalibrationUiPhase.ReadyForFar;
                        _calibrationMessage = "第 1 步完成！请携带手机走到期望关门的位置站定后点击采集。";
                    }
                }
            }
            if (done)
            {
                _calibrationTimer?.Dispose();
                _calibrationTimer = null;
            }
            NotifySnapshotChanged();
        }, null, 250, 250);
    }

    public void StartCalibrationStep2Far(double nearRssi)
    {
        lock (_lock)
        {
            _calibrationTimer?.Dispose();
            _calibrationSamples.Clear();
            _calibrationNearRssi = nearRssi;
            _calibrationPhase = CalibrationUiPhase.SamplingFar;
            _calibrationProgress = 0;
            _calibrationMessage = "正在采集离开位置真实信号，请保持站定...";
        }
        NotifySnapshotChanged();

        var start = DateTimeOffset.UtcNow;
        const double duration = 4.5;
        _calibrationTimer = new Timer(_ =>
        {
            bool done = false;
            lock (_lock)
            {
                if (_lastMeasuredFilteredRssi is double r &&
                    _lastPacketAt is DateTimeOffset seen &&
                    seen >= start)
                {
                    _calibrationSamples.Add(r);
                }
                double elapsed = (DateTimeOffset.UtcNow - start).TotalSeconds;
                _calibrationProgress = Math.Min(1.0, elapsed / duration);
                if (elapsed >= duration)
                {
                    done = true;
                    double farMedian;
                    if (_calibrationSamples.Count == 0)
                    {
                        farMedian = nearRssi - 18.0;
                    }
                    else
                    {
                        _calibrationSamples.Sort();
                        farMedian = _calibrationSamples[_calibrationSamples.Count / 2];
                    }
                    _calibrationFarRssi = farMedian;
                    _config.ApplyRealWorldCalibration(nearRssi, farMedian);
                    _store.SaveConfig(_config);
                    _calibrationPhase = CalibrationUiPhase.Completed;
                    _calibrationMessage = "实景标定已完成并自动生效。";
                }
            }
            if (done)
            {
                _calibrationTimer?.Dispose();
                _calibrationTimer = null;
            }
            NotifySnapshotChanged();
        }, null, 250, 250);
    }

    public void CancelCalibration()
    {
        _calibrationTimer?.Dispose();
        _calibrationTimer = null;
        lock (_lock)
        {
            _calibrationPhase = CalibrationUiPhase.Idle;
            _calibrationMessage = "";
        }
        NotifySnapshotChanged();
    }

    // MARK: - Internal Engine Wiring

    private void WireCallbacks()
    {
        _gattServer.BluetoothHealthChanged += reason =>
        {
            lock (_lock) _bluetoothHealth = reason;
            EvaluateTickNow();
        };

        _gattServer.PairingStateChanged += (phase, qr, exp, msg) =>
        {
            lock (_lock)
            {
                _pairingPhase = phase;
                _pairingQrContent = qr;
                _pairingQrExpiresAt = exp;
                _pairingMessage = msg;
            }
            RescheduleHeartbeatIfNeeded();
            NotifySnapshotChanged();
        };

        _gattServer.PairingCompleted += (phoneName, secret) =>
        {
            _store.SaveCompanionSecret(secret);
            lock (_lock)
            {
                _config.HasCompanionSecret = true;
                _config.CompanionPeerName = phoneName;
                _store.SaveConfig(_config);
                _isRecoveringGuard = false;
            }
            EvaluateTickNow();
        };

        _gattServer.CompanionConnectionChanged += connected =>
        {
            lock (_lock)
            {
                _isCompanionConnected = connected;
                if (!connected) _companionMotionState = DeviceMotionState.Unknown;
            }
            EvaluateTickNow();
        };

        _gattServer.AuthenticatedHeartbeat += (raw, filtered, history, intervalMs, phoneName, motionState, seenAt) =>
        {
            lock (_lock)
            {
                _lastSampleIntervalMs = intervalMs;
                _companionMotionState = motionState;
                var trimmed = phoneName.Trim();
                bool isGeneric = string.IsNullOrEmpty(trimmed) || trimmed == "iPhone" || trimmed == "iPhone 伴侣" || trimmed == "手机" || trimmed == "手机伴侣";
                if (!string.IsNullOrEmpty(trimmed))
                {
                    if (!isGeneric && _config.CompanionPeerName != trimmed)
                    {
                        _config.CompanionPeerName = trimmed;
                        _store.SaveConfig(_config);
                    }
                    else if (string.IsNullOrEmpty(_config.CompanionPeerName))
                    {
                        _config.CompanionPeerName = trimmed;
                        _store.SaveConfig(_config);
                    }
                }
                _currentRawRssi = raw;
                _lastMeasuredFilteredRssi = filtered;
                _currentFilteredRssi = filtered;
                _lastPacketAt = seenAt;
                _rssiSamples = history.ToList();
                _isRecoveringGuard = false;
                _recoveringStartedAt = null;
            }
            EvaluateTickNow();
        };

        _gattServer.FaceIdUnlockRequested += (filteredRssi, _phoneName) =>
        {
            if (!_powerMonitor.IsActiveSessionLocked(_runningInSystemService)) return;
            double minThreshold;
            lock (_lock) minThreshold = _config.LockThresholdRssi - 6.0;
            if (filteredRssi < minThreshold) return;
            _ = ExecuteWakeAndUnlockAsync();
        };

        _gattServer.RemoteLockRequested += _ =>
        {
            bool sleepDisp;
            lock (_lock) sleepDisp = _config.SleepDisplayOnLock;
            ExecuteLockWorkstation(sleepDisp);
        };

        _gattServer.DiagnosticsUpdated += _ => NotifySnapshotChanged();
    }

    private async Task SyncGattServerAsync()
    {
        string id;
        bool enabled;
        lock (_lock)
        {
            id = _config.DeviceId.ToString();
            enabled = _config.IsMonitoringEnabled;
        }
        var secret = _store.ReadCompanionSecret();
        await _gattServer.ConfigureAsync(id, secret, enabled);
    }

    private void RescheduleHeartbeatIfNeeded()
    {
        int desiredMs;
        lock (_lock)
        {
            bool fast = _calibrationPhase != CalibrationUiPhase.Idle
                || _isRecoveringGuard
                || _pairingPhase == PairingUiPhase.WaitingForQrScan
                || _fsm.State.Kind is ProximityStateKind.DebounceLeaving or ProximityStateKind.Unlocking;
            desiredMs = fast ? 400 : 1200;
        }

        if (_heartbeatTimer is not null && _heartbeatIntervalMs == desiredMs) return;
        _heartbeatTimer?.Dispose();
        _heartbeatIntervalMs = desiredMs;
        _heartbeatTimer = new Timer(_ => EvaluateTickNow(), null, desiredMs, desiredMs);
    }

    private void SyncRuntimeFlags(bool highFrequency, bool isScreenLocked)
    {
        if (_lastSentHighFreq == highFrequency && _lastSentLocked == isScreenLocked) return;
        _lastSentHighFreq = highFrequency;
        _lastSentLocked = isScreenLocked;
        _gattServer.UpdateRuntimeFlags(highFrequency, isScreenLocked);
    }

    private void EvaluateTickNow()
    {
        if (_isRunningSelfTest) return;

        var now = DateTimeOffset.UtcNow;
        bool locked = _powerMonitor.IsActiveSessionLocked(_runningInSystemService);
        double hidIdle = _powerMonitor.GetHidIdleSeconds(_runningInSystemService);

        ProximityAction action;
        bool sleepOnLock;
        int batteryStandbyMins;

        lock (_lock)
        {
            if (_isRecoveringGuard &&
                _recoveringStartedAt is DateTimeOffset recStart &&
                (now - recStart).TotalSeconds > 4.0)
            {
                _isRecoveringGuard = false;
                _recoveringStartedAt = null;
            }

            bool isLeavingActive = _fsm.State.Kind == ProximityStateKind.DebounceLeaving;
            if (isLeavingActive || (now - _lastSlowPollAt).TotalSeconds >= 3.0)
            {
                _lastSlowPollAt = now;
                _cachedClamshellUndocked = _powerMonitor.IsUndockedClamshellClosed();
                if (!locked && _config.EnableMeetingProtection)
                {
                    _cachedMeetingApp = _runningInSystemService
                        ? ((now - _reportedDesktopMeetingAt).TotalSeconds <= 15.0 ? _reportedDesktopMeetingApp : null)
                        : _powerMonitor.GetActiveMeetingOrFullscreenBlocker();
                }
                else
                {
                    _cachedMeetingApp = null;
                }
            }

            _activeMeetingApp = (!locked && _config.EnableMeetingProtection) ? _cachedMeetingApp : null;
            if (_cachedClamshellUndocked)
            {
                _powerMonitor.ReleaseStandbyAssertion();
            }

            double? effectiveRssi = _lastMeasuredFilteredRssi;
            if (_lastMeasuredFilteredRssi is double baseRssi && _lastPacketAt is DateTimeOffset seen)
            {
                double silence = (now - seen).TotalSeconds;
                bool inHighFreq = _lastSentHighFreq == true;
                double grace = !_isCompanionConnected ? 1.5 : (inHighFreq ? 2.2 : 4.5);
                if (silence > grace)
                {
                    double decayed = Math.Max(-100.0, baseRssi - (silence - grace) * 5.0);
                    effectiveRssi = decayed;
                    _currentFilteredRssi = decayed;
                }
            }

            bool companionLinkLost = _config.HasCompanionSecret && !_isCompanionConnected;
            bool isBorderlineOrWeak = effectiveRssi is null || effectiveRssi.Value <= _config.UnlockThresholdRssi + 2.0;
            bool hasFreshPacket = _lastPacketAt is DateTimeOffset lp && (now - lp).TotalSeconds < Math.Max(12.0, _config.SignalLostTimeoutSeconds * 2.0);
            bool phoneActivelyMoving = _companionMotionState == DeviceMotionState.Moving && hasFreshPacket;
            bool needsHighFreq = locked || isBorderlineOrWeak || phoneActivelyMoving || _calibrationPhase != CalibrationUiPhase.Idle;
            SyncRuntimeFlags(needsHighFreq, locked);

            action = _fsm.EvaluateTick(
                now: now,
                filteredRssi: effectiveRssi,
                lastPacketAt: _lastPacketAt,
                isScreenLocked: locked,
                hidIdleSeconds: hidIdle,
                isClamshellClosed: _cachedClamshellUndocked,
                bluetoothHealthIssue: _bluetoothHealth,
                activeMeetingOrFullscreenApp: _activeMeetingApp,
                isCompanionLinkLost: companionLinkLost,
                config: _config);

            sleepOnLock = _config.SleepDisplayOnLock;
            batteryStandbyMins = _config.BatteryStandbyMinutes;
        }

        RescheduleHeartbeatIfNeeded();
        NotifySnapshotChanged();

        switch (action)
        {
            case ProximityAction.LockScreen:
                _powerMonitor.UpdateStandbyAssertionForLockedState(batteryStandbyMins);
                ExecuteLockWorkstation(sleepOnLock);
                break;

            case ProximityAction.WakeAndUnlock:
                _ = ExecuteWakeAndUnlockAsync();
                break;

            case ProximityAction.ClearStoredPasswordDueToFailures:
                _store.DeleteWindowsCredential();
                lock (_lock)
                {
                    _lastUnlockSucceeded = false;
                    _lastUnlockOutcomeText = "连续 2 次未解锁，已自动清除本机安全存储中的密码";
                }
                NotifySnapshotChanged();
                break;
        }
    }

    private void ExecuteLockWorkstation(bool sleepDisplay)
    {
        if (_runningInSystemService)
        {
            _powerMonitor.LockActiveConsoleWorkstationFromService();
        }
        else
        {
            _powerMonitor.LockWorkstationAndSleepDisplay(sleepDisplay);
        }
    }

    private void OnCredProviderTelemetry(CredProviderTelemetryEvent ev)
    {
        AppendUnlockLog($"CredProvider evt={ev.EventType} cpus={ev.Cpus} dom={ev.Domain} user={ev.User} sid={ev.HasSid} nt={ev.NtStatusHex} sub={ev.SubStatusHex}");
        if (ev.EventType == "RESULT")
        {
            var (ok, message) = DescribeWindowsAuthResult(ev.NtStatusHex, ev.SubStatusHex);
            lock (_lock)
            {
                _lastUnlockSucceeded = ok;
                _lastUnlockOutcomeText = message;
            }
        }
        NotifySnapshotChanged();
    }

    private static (bool Success, string Message) DescribeWindowsAuthResult(string? ntHex, string? subHex)
    {
        string nt = (ntHex ?? "").ToUpperInvariant();
        string sub = (subHex ?? "").ToUpperInvariant();
        if (nt is "0X00000000" or "0")
        {
            return (true, $"自动解锁成功（{DateTime.Now:HH:mm:ss}）");
        }
        if (nt == "0XC000006A" || sub == "0XC000006A")
        {
            return (false, "Windows 登录密码不正确，请核对本地账户密码（非 Windows Hello PIN 码）");
        }
        if (nt == "0XC000006D")
        {
            return (false, $"Windows 账户名或密码验证失败（{nt}/{sub}）");
        }
        if (nt == "0XC000006E" || sub == "0XC000006E")
        {
            return (false, "Windows 账户策略限制登录（如空密码限制），请检查本机账户密码策略");
        }
        if (nt == "0XC0000234" || sub == "0XC0000234")
        {
            return (false, "Windows 账户已被临时锁定，请先手动解锁后再试");
        }
        return (false, $"Windows 锁屏认证未通过（{nt}/{sub}）");
    }

    private void AppendUnlockLog(string message)
    {
        if (!_runningInSystemService) return;
        try
        {
            string dir = Path.Combine(
                Environment.GetFolderPath(Environment.SpecialFolder.CommonApplicationData),
                "OpenSesame");
            Directory.CreateDirectory(dir);
            string path = Path.Combine(dir, "service-unlock.log");
            if (File.Exists(path) && new FileInfo(path).Length > 256 * 1024)
            {
                File.Delete(path);
            }
            File.AppendAllText(path, $"[{DateTime.Now:yyyy-MM-dd HH:mm:ss.fff}] {message}\r\n");
        }
        catch { }
    }

    private async Task ExecuteWakeAndUnlockAsync()
    {
        lock (_lock)
        {
            if (_unlockInFlight) return;
            _unlockInFlight = true;
            _lastUnlockOutcomeText = "正在执行解锁授权...";
        }
        NotifySnapshotChanged();

        try
        {
            _powerMonitor.WakeDisplay(_runningInSystemService);

            UnlockMode mode;
            lock (_lock) mode = _config.UnlockMode;

            if (mode == UnlockMode.WakeOnly)
            {
                lock (_lock)
                {
                    _lastUnlockSucceeded = true;
                    _lastUnlockOutcomeText = $"已点亮屏幕（{DateTime.Now:HH:mm:ss}）";
                }
                return;
            }

            // Mode A: Full Auto Unlock via Native C++ Credential Provider V2
            if (_credBridge is null)
            {
                lock (_lock)
                {
                    _lastUnlockSucceeded = false;
                    _lastUnlockOutcomeText = "当前为轻量模式 B（已点亮屏幕）；如需全自动解锁请安装模式 A 服务";
                }
                return;
            }

            var cred = _store.ReadWindowsCredential();
            if (cred is null)
            {
                lock (_lock)
                {
                    _lastUnlockSucceeded = false;
                    _lastUnlockOutcomeText = "尚未在本机安全存储保存 Windows 登录密码";
                }
                return;
            }

            long beforeSeq = _credBridge.CaptureResultSequence();
            AppendUnlockLog($"Dispatching unlock for account='{cred.Domain}\\{cred.Username}' connectedClients={_credBridge.ConnectedClientCount}");

            // Wait up to 4.0s for LogonUI's SesameCredProvider.dll to wake and connect over SYSTEM pipe
            bool sent = await _credBridge.TryDispatchUnlockAsync(cred, waitForClientTimeoutMs: 4000);
            if (!sent)
            {
                AppendUnlockLog("Unlock dispatch failed: no LogonUI CredProvider pipe connected within 4000ms");
                lock (_lock)
                {
                    _lastUnlockSucceeded = false;
                    _lastUnlockOutcomeText = "未检测到锁屏解锁插件连接，请重新运行 Install-ModeA-Admin.bat";
                }
                return;
            }

            // Briefly observe whether LogonUI reports an NTSTATUS result (or session unlocks)
            var observeDeadline = DateTimeOffset.UtcNow.AddMilliseconds(1800);
            while (DateTimeOffset.UtcNow < observeDeadline)
            {
                var res = _credBridge.TryGetResultSince(beforeSeq);
                if (res is not null)
                {
                    var (ok, message) = DescribeWindowsAuthResult(res.NtStatusHex, res.SubStatusHex);
                    lock (_lock)
                    {
                        _lastUnlockSucceeded = ok;
                        _lastUnlockOutcomeText = message;
                    }
                    return;
                }
                if (!_powerMonitor.IsActiveSessionLocked(_runningInSystemService))
                {
                    lock (_lock)
                    {
                        _lastUnlockSucceeded = true;
                        _lastUnlockOutcomeText = $"自动解锁成功（{DateTime.Now:HH:mm:ss}）";
                    }
                    return;
                }
                await Task.Delay(120);
            }

            lock (_lock)
            {
                _lastUnlockSucceeded = true;
                _lastUnlockOutcomeText = $"已向锁屏插件发送解锁请求（{DateTime.Now:HH:mm:ss}）";
            }
        }
        finally
        {
            lock (_lock) _unlockInFlight = false;
            NotifySnapshotChanged();
        }
    }

    private void NotifySnapshotChanged()
    {
        if (SnapshotChanged is null) return;
        SnapshotChanged.Invoke(GetSnapshot());
    }

    private static ProximityConfig CloneConfig(ProximityConfig c) => new()
    {
        IsMonitoringEnabled = c.IsMonitoringEnabled,
        DeviceId = c.DeviceId,
        CompanionPeerName = c.CompanionPeerName,
        CompanionCustomName = c.CompanionCustomName,
        HasCompanionSecret = c.HasCompanionSecret,
        DistancePreset = c.DistancePreset,
        CalibratedNearRssi = c.CalibratedNearRssi,
        CalibratedFarRssi = c.CalibratedFarRssi,
        UnlockThresholdRssi = c.UnlockThresholdRssi,
        LockThresholdRssi = c.LockThresholdRssi,
        UnlockConfirmSeconds = c.UnlockConfirmSeconds,
        LeaveConfirmSeconds = c.LeaveConfirmSeconds,
        SignalLostTimeoutSeconds = c.SignalLostTimeoutSeconds,
        HidActiveSuppressionSeconds = c.HidActiveSuppressionSeconds,
        UnlockMode = c.UnlockMode,
        SleepDisplayOnLock = c.SleepDisplayOnLock,
        BatteryStandbyMinutes = c.BatteryStandbyMinutes,
        EnableMeetingProtection = c.EnableMeetingProtection,
        ClearPasswordOnCircuitBreak = c.ClearPasswordOnCircuitBreak,
        OnlyUnlockAutoLockedSession = c.OnlyUnlockAutoLockedSession,
        LaunchAtLogin = c.LaunchAtLogin
    };

    public void Dispose()
    {
        _heartbeatTimer?.Dispose();
        _calibrationTimer?.Dispose();
        _credBridge?.Dispose();
        _gattServer.Dispose();
        _powerMonitor.Dispose();
    }
}
