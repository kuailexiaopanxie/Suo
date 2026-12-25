using Microsoft.Win32;
using SesameCore;
using SesameEngine;

namespace SesameApp;

public enum UiSeverity { Normal, Warning, Error, Muted }

public sealed record UiIndicator(string Label, UiSeverity Severity);

public sealed record UiAlertSpec(
    string Kind,
    string Reason,
    UiSeverity Severity,
    string PrimaryActionTitle,
    int TargetSettingsTabIndex);

/// <summary>
/// Unified backend bridge for SesameApp:
/// - Automatically attaches to Mode A Windows Service (SesameService) over Named Pipe when installed;
/// - Transparently runs embedded Mode B engine (no UAC needed!) when Service is not installed;
/// - Visibility-gated UI notifications to guarantee < 0.3% idle CPU when windows are closed.
/// </summary>
public sealed class SesameBackendClient : IDisposable
{
    private const string RunKeyPath = @"Software\Microsoft\Windows\CurrentVersion\Run";
    private const string RunValueName = "OpenSesameWindows";

    private SesameCoordinatorEngine? _embeddedEngine;
    private bool _usingSystemService;
    private System.Threading.Timer? _servicePollTimer;
    private readonly WindowsLaptopPowerAndSessionMonitor _sessionHelper = new();
    private string? _lastReportedMeetingBlocker;
    private int _visibleUiCount;
    private bool _lastDoorOpen = true;

    public EngineStatusSnapshot Latest { get; private set; } = new();
    public bool IsUsingSystemService => _usingSystemService;

    public event Action<EngineStatusSnapshot>? UiSnapshotUpdated;
    public event Action<bool>? DoorOpenStateChanged;

    public async Task InitializeAsync()
    {
        var probe = await UiNamedPipeClient.SendAsync(new PipeCommandRequest { Action = "GET_STATUS" }, timeoutMs: 600);
        if (probe is { Ok: true, Status: not null })
        {
            _usingSystemService = true;
            ApplySnapshot(probe.Status, forceUiNotify: true);
            StartServicePoller();
        }
        else
        {
            _usingSystemService = false;
            _embeddedEngine = new SesameCoordinatorEngine(runningInSystemService: false);
            _embeddedEngine.SnapshotChanged += snap => ApplySnapshot(snap, forceUiNotify: false);
            await _embeddedEngine.StartAsync();
            ApplySnapshot(_embeddedEngine.GetSnapshot(), forceUiNotify: true);
        }
    }

    public void RegisterVisibleUi(bool visible)
    {
        if (visible)
        {
            Interlocked.Increment(ref _visibleUiCount);
            _ = RefreshNowAsync();
        }
        else
        {
            Interlocked.Decrement(ref _visibleUiCount);
        }
        UpdateServicePollCadence();
    }

    public async Task RefreshNowAsync()
    {
        if (_usingSystemService)
        {
            var resp = await UiNamedPipeClient.SendAsync(new PipeCommandRequest { Action = "GET_STATUS" }, timeoutMs: 1000);
            if (resp is { Ok: true, Status: not null })
                ApplySnapshot(resp.Status, forceUiNotify: true);
        }
        else if (_embeddedEngine is not null)
        {
            ApplySnapshot(_embeddedEngine.GetSnapshot(), forceUiNotify: true);
        }
    }

    public async Task<PipeCommandResponse?> SendCommandAsync(PipeCommandRequest req)
    {
        PipeCommandResponse? resp;
        if (_usingSystemService)
        {
            resp = await UiNamedPipeClient.SendAsync(req, timeoutMs: 2000);
        }
        else if (_embeddedEngine is not null)
        {
            resp = await _embeddedEngine.HandleCommandAsync(req);
        }
        else
        {
            return null;
        }

        if (resp?.Status is not null)
            ApplySnapshot(resp.Status, forceUiNotify: true);
        return resp;
    }

    public void NotifyLidState(bool closed)
    {
        if (_usingSystemService)
            _ = UiNamedPipeClient.SendAsync(new PipeCommandRequest { Action = "NOTIFY_LID", IntArg = closed ? 0 : 1 }, 600);
        else
            _embeddedEngine?.NotifyLidStateChanged(closed);
    }

    public void NotifySessionLocked() => _embeddedEngine?.NotifySessionLocked();
    public void NotifySessionUnlocked() => _embeddedEngine?.NotifySessionUnlocked();
    public void NotifySystemWake() => _embeddedEngine?.NotifySystemWake();

    public bool IsLaunchAtLoginEnabled()
    {
        try
        {
            using var key = Registry.CurrentUser.OpenSubKey(RunKeyPath, false);
            return key?.GetValue(RunValueName) is string s && !string.IsNullOrWhiteSpace(s);
        }
        catch { return false; }
    }

    public void SetLaunchAtLogin(bool enabled)
    {
        try
        {
            using var key = Registry.CurrentUser.OpenSubKey(RunKeyPath, true);
            if (key is null) return;
            if (enabled)
            {
                var exe = Environment.ProcessPath ?? "";
                if (!string.IsNullOrEmpty(exe))
                    key.SetValue(RunValueName, $"\"{exe}\"");
            }
            else
            {
                key.DeleteValue(RunValueName, false);
            }
        }
        catch { }
    }

    private void StartServicePoller()
    {
        _servicePollTimer = new System.Threading.Timer(state => { _ = PollServiceTickAsync(); }, null, 1000, 2000);
    }

    private void UpdateServicePollCadence()
    {
        if (_servicePollTimer is null) return;
        int intervalMs = Volatile.Read(ref _visibleUiCount) > 0 ? 750 : 2500;
        _servicePollTimer.Change(intervalMs, intervalMs);
    }

    private async Task PollServiceTickAsync()
    {
        // Forward interactive desktop fullscreen/meeting state to Session-0 Service when it changes
        var meeting = _sessionHelper.GetActiveMeetingOrFullscreenBlocker();
        if (!string.Equals(meeting, _lastReportedMeetingBlocker, StringComparison.Ordinal))
        {
            _lastReportedMeetingBlocker = meeting;
            _ = UiNamedPipeClient.SendAsync(new PipeCommandRequest
            {
                Action = "NOTIFY_DESKTOP_CONTEXT",
                StringArg = meeting ?? ""
            }, 600);
        }

        var resp = await UiNamedPipeClient.SendAsync(new PipeCommandRequest { Action = "GET_STATUS" }, 800);
        if (resp is { Ok: true, Status: not null })
        {
            ApplySnapshot(resp.Status, forceUiNotify: false);
        }
    }

    private void ApplySnapshot(EngineStatusSnapshot snap, bool forceUiNotify)
    {
        Latest = snap;
        bool open = snap.State.IsDoorOpen;
        if (open != _lastDoorOpen)
        {
            _lastDoorOpen = open;
            DoorOpenStateChanged?.Invoke(open);
        }

        // Visibility gate: skip expensive WPF UI bindings while both flyout and settings window are closed!
        if (forceUiNotify || Volatile.Read(ref _visibleUiCount) > 0)
        {
            UiSnapshotUpdated?.Invoke(snap);
        }
    }

    // MARK: - Unified Plain-Language Projections (1:1 Parity with macOS v4 + v3)

    public static bool HasFreshVerifiedResponse(EngineStatusSnapshot s)
    {
        if (!s.Config.HasCompanionSecret || s.LastPacketAt is null) return false;
        return (DateTimeOffset.UtcNow - s.LastPacketAt.Value).TotalSeconds < Math.Max(12.0, s.Config.SignalLostTimeoutSeconds * 2.0);
    }

    public static bool HasActiveCredentialMismatch(EngineStatusSnapshot s)
    {
        if (!s.Config.HasCompanionSecret || s.Diagnostics.LastAuthFailure != ResponseVerificationFailure.InvalidSignature || s.Diagnostics.LastAuthFailureAt is null)
            return false;
        if (s.LastPacketAt is DateTimeOffset seen && seen > s.Diagnostics.LastAuthFailureAt.Value)
            return false;
        return true;
    }

    public static bool HasActiveResponseTimeout(EngineStatusSnapshot s)
    {
        if (!s.Config.HasCompanionSecret || !s.IsCompanionConnected || HasActiveCredentialMismatch(s)) return false;
        if (s.Diagnostics.ConsecutiveChallengeTimeouts >= 2) return true;
        if (s.Diagnostics.LastChallengeSentAt is DateTimeOffset sent && (DateTimeOffset.UtcNow - sent).TotalSeconds >= 5.0)
        {
            return s.LastPacketAt is null || (DateTimeOffset.UtcNow - s.LastPacketAt.Value).TotalSeconds >= Math.Max(6.0, s.Config.SignalLostTimeoutSeconds);
        }
        return false;
    }

    public static string ReferenceDistanceText(double? rssi, double nearAnchor, double? farAnchor = null)
    {
        if (rssi is not double v) return "-- m";
        return $"约 {RssiFilter.ReferenceMeters(v, nearAnchor, farAnchor):0.0} m";
    }

    public static string FormatLastVerifiedResponse(DateTimeOffset? lastPacketAt)
    {
        if (lastPacketAt is not DateTimeOffset seen) return "未检测到";
        var age = Math.Max(0, (int)(DateTimeOffset.UtcNow - seen).TotalSeconds);
        string rel = age < 60 ? $"{age} 秒前" : $"{age / 60} 分钟前";
        return $"{seen.LocalDateTime:HH:mm:ss}（{rel}）";
    }

    public static UiIndicator GetConnectionIndicator(EngineStatusSnapshot s)
    {
        if (s.BluetoothHealth != BluetoothHealthReason.None)
            return new UiIndicator(s.BluetoothHealth == BluetoothHealthReason.PeripheralRoleUnsupported ? "网卡不支持" : "蓝牙未开", UiSeverity.Error);
        if (!s.Config.HasCompanionSecret)
            return new UiIndicator("未认主", UiSeverity.Muted);
        return s.IsCompanionConnected
            ? new UiIndicator("已连接", UiSeverity.Normal)
            : new UiIndicator("已断开", UiSeverity.Warning);
    }

    public static UiIndicator GetAuthIndicator(EngineStatusSnapshot s)
    {
        if (!s.Config.HasCompanionSecret) return new UiIndicator("未认主", UiSeverity.Muted);
        if (HasActiveCredentialMismatch(s)) return new UiIndicator("验证失败", UiSeverity.Error);
        if (HasActiveResponseTimeout(s)) return new UiIndicator("验证中", UiSeverity.Warning);
        if (HasFreshVerifiedResponse(s)) return new UiIndicator("验证通过", UiSeverity.Normal);
        return s.IsCompanionConnected
            ? new UiIndicator("验证中", UiSeverity.Warning)
            : new UiIndicator("未检测", UiSeverity.Muted);
    }

    public static UiIndicator GetGuardIndicator(EngineStatusSnapshot s)
    {
        if (!s.Config.IsMonitoringEnabled) return new UiIndicator("已暂停", UiSeverity.Muted);
        if (s.IsRecoveringGuard) return new UiIndicator("恢复中", UiSeverity.Warning);
        if (HasActiveCredentialMismatch(s)) return new UiIndicator("异常", UiSeverity.Error);
        if (HasActiveResponseTimeout(s)) return new UiIndicator("异常", UiSeverity.Warning);
        return s.State.Kind switch
        {
            ProximityStateKind.PausedActiveMeetingOrFullscreen => new UiIndicator("已暂缓", UiSeverity.Normal),
            ProximityStateKind.PausedTemporary or ProximityStateKind.PausedDisabled or ProximityStateKind.PausedClamshellClosed => new UiIndicator("已暂停", UiSeverity.Muted),
            ProximityStateKind.PausedNoTarget => new UiIndicator("未就绪", UiSeverity.Muted),
            ProximityStateKind.UnknownBluetooth or ProximityStateKind.CircuitBroken => new UiIndicator("异常", UiSeverity.Error),
            _ => (s.Config.HasCompanionSecret && !s.IsCompanionConnected && !HasFreshVerifiedResponse(s))
                ? new UiIndicator("异常", UiSeverity.Warning)
                : new UiIndicator("运行中", UiSeverity.Normal)
        };
    }

    public static UiAlertSpec? GetMenuBarAlert(EngineStatusSnapshot s)
    {
        if (s.BluetoothHealth == BluetoothHealthReason.PeripheralRoleUnsupported)
            return new UiAlertSpec("BT_UNSUPPORTED", "当前蓝牙网卡不支持外设广播", UiSeverity.Error, "查看详情", 2);
        if (s.BluetoothHealth != BluetoothHealthReason.None)
            return new UiAlertSpec("BT_OFF", "Windows 蓝牙未开启", UiSeverity.Error, "重试连接", 2);
        if (!s.Config.HasCompanionSecret)
            return new UiAlertSpec("UNPAIRED", "尚未认主手机", UiSeverity.Warning, "扫码认主", 0);
        if (s.State.Kind == ProximityStateKind.CircuitBroken)
            return new UiAlertSpec("CIRCUIT_BROKEN", "自动解锁连续失败已暂停", UiSeverity.Error, "重新保存", 2);
        if (s.Config.IsMonitoringEnabled)
        {
            if (HasActiveCredentialMismatch(s))
                return new UiAlertSpec("CRED_MISMATCH", "身份凭据不匹配", UiSeverity.Error, "重新认主", 0);
            if (HasActiveResponseTimeout(s))
                return new UiAlertSpec("TIMEOUT", "手机响应超时", UiSeverity.Warning, "重试连接", 2);
            if (!s.IsCompanionConnected && !s.IsRecoveringGuard &&
                s.State.Kind is not (ProximityStateKind.PausedTemporary or ProximityStateKind.PausedDisabled or ProximityStateKind.PausedActiveMeetingOrFullscreen or ProximityStateKind.PausedClamshellClosed))
                return new UiAlertSpec("DISCONNECTED", "蓝牙连接断开", UiSeverity.Warning, "重试连接", 2);
        }
        if (s.Config.UnlockMode == UnlockMode.FullAutoCredentialProvider)
        {
            if (!s.Diagnostics.IsRunningInSystemService || !s.Diagnostics.IsCredentialProviderRegistered)
                return new UiAlertSpec("NEED_MODE_A", "模式 A 解锁服务未安装（当前仅熄屏/唤醒）", UiSeverity.Warning, "查看安装", 2);
            if (!s.HasStoredWindowsCredential)
                return new UiAlertSpec("NO_WIN_PWD", "尚未保存 Windows 登录密码", UiSeverity.Warning, "去保存", 2);
        }
        return null;
    }

    public static string GetHeadlineTitle(EngineStatusSnapshot s)
    {
        var alert = GetMenuBarAlert(s);
        if (alert is not null)
        {
            switch (alert.Kind)
            {
                case "BT_UNSUPPORTED":
                case "BT_OFF": return "蓝牙不可用";
                case "UNPAIRED": return "尚未认主";
                case "CRED_MISMATCH": return "身份验证失败";
                case "TIMEOUT": return "手机响应超时";
                case "DISCONNECTED": return "芝麻连接断开";
                case "CIRCUIT_BROKEN": return "自动解锁已暂停";
            }
        }
        if (s.IsRecoveringGuard) return "正在恢复守护";
        return s.State.Kind switch
        {
            ProximityStateKind.UnlockedNear => "门已开启 · 守护中",
            ProximityStateKind.DebounceLeaving => s.State.SuppressedByHid ? "操作中 · 暂缓关门" : "门即将关闭",
            ProximityStateKind.LockedAway => "门已关闭 · 静候芝麻",
            ProximityStateKind.Unlocking => "正在芝麻开门",
            ProximityStateKind.ManualLockCooldown => "门已手动关闭",
            ProximityStateKind.PausedTemporary or ProximityStateKind.PausedDisabled => "守护已暂停",
            ProximityStateKind.PausedActiveMeetingOrFullscreen => "会议保护中",
            ProximityStateKind.PausedClamshellClosed => "已合盖休眠",
            _ => "尚未认主"
        };
    }

    public static string GetHeadlineSubtitle(EngineStatusSnapshot s)
    {
        if (s.IsRecoveringGuard) return "正在重新连接并验证手机";
        if (!s.Config.HasCompanionSecret) return "请扫码建立安全连接";
        return $"芝麻 · {s.Config.ActiveTargetDisplayName}";
    }

    public void Dispose()
    {
        _servicePollTimer?.Dispose();
        _sessionHelper.Dispose();
        _embeddedEngine?.Dispose();
    }
}
