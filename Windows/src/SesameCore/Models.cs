using System.Text.Json.Serialization;

namespace SesameCore;

[JsonConverter(typeof(JsonStringEnumConverter))]
public enum DistancePreset
{
    Near,
    Medium,
    Far,
    CustomCalibrated
}

public static class DistancePresetExtensions
{
    public static string Title(this DistancePreset preset) => preset switch
    {
        DistancePreset.Near => "近 · 1m",
        DistancePreset.Medium => "中 · 3m",
        DistancePreset.Far => "远 · 5m",
        DistancePreset.CustomCalibrated => "实景标定",
        _ => "中 · 3m"
    };

    public static double DropFromDeskDb(this DistancePreset preset) => preset switch
    {
        DistancePreset.Near => 11.0,
        DistancePreset.Medium => 18.0,
        DistancePreset.Far => 26.0,
        DistancePreset.CustomCalibrated => 18.0,
        _ => 18.0
    };

    public static double ReturnHysteresisDb(this DistancePreset preset) => preset switch
    {
        DistancePreset.Near => 8.0,
        DistancePreset.Medium => 9.0,
        DistancePreset.Far => 10.0,
        DistancePreset.CustomCalibrated => 9.0,
        _ => 9.0
    };
}

[JsonConverter(typeof(JsonStringEnumConverter))]
public enum UnlockMode
{
    /// <summary>Mode A: Native Credential Provider V2 hands-free auto-unlock.</summary>
    FullAutoCredentialProvider,
    /// <summary>Mode B: Lightweight wake display only (for Windows Hello face/fingerprint or PIN).</summary>
    WakeOnly
}

[JsonConverter(typeof(JsonStringEnumConverter))]
public enum ProximityZone
{
    VeryClose,
    NearDesk,
    BorderZone,
    AwayRange
}

public static class ProximityZoneHelper
{
    public static string Label(this ProximityZone zone) => zone switch
    {
        ProximityZone.VeryClose => "紧贴门边",
        ProximityZone.NearDesk => "工位附近",
        ProximityZone.BorderZone => "临界边缘",
        ProximityZone.AwayRange => "超出关门线",
        _ => "未知"
    };

    public static ProximityZone Classify(double rssi, double lockThreshold, double unlockThreshold)
    {
        if (rssi >= unlockThreshold + 8.0) return ProximityZone.VeryClose;
        if (rssi >= unlockThreshold) return ProximityZone.NearDesk;
        if (rssi > lockThreshold) return ProximityZone.BorderZone;
        return ProximityZone.AwayRange;
    }
}

public sealed record RssiSample(DateTimeOffset Timestamp, int RawRssi, double FilteredRssi);

[JsonConverter(typeof(JsonStringEnumConverter))]
public enum BluetoothHealthReason
{
    None,
    PoweredOff,
    PeripheralRoleUnsupported,
    Unavailable
}

public static class BluetoothHealthReasonExtensions
{
    public static string UserDescription(this BluetoothHealthReason reason) => reason switch
    {
        BluetoothHealthReason.PoweredOff => "Windows 蓝牙已关闭（暂缓关门防误判）",
        BluetoothHealthReason.PeripheralRoleUnsupported => "当前蓝牙网卡不支持外设广播模式",
        BluetoothHealthReason.Unavailable => "未检测到可用蓝牙适配器",
        _ => ""
    };
}

[JsonConverter(typeof(JsonStringEnumConverter))]
public enum ProximityStateKind
{
    UnknownBluetooth,
    PausedDisabled,
    PausedNoTarget,
    PausedTemporary,
    PausedClamshellClosed,
    PausedActiveMeetingOrFullscreen,
    UnlockedNear,
    DebounceLeaving,
    LockedAway,
    Unlocking,
    ManualLockCooldown,
    CircuitBroken
}

public sealed record ProximityState(
    ProximityStateKind Kind,
    BluetoothHealthReason BluetoothIssue = BluetoothHealthReason.None,
    double RemainingSeconds = 0,
    bool SuppressedByHid = false,
    int UnlockAttempt = 0,
    DateTimeOffset? PausedUntil = null,
    string DetailText = "")
{
    public bool IsDoorOpen => Kind is
        ProximityStateKind.UnlockedNear
        or ProximityStateKind.DebounceLeaving
        or ProximityStateKind.PausedActiveMeetingOrFullscreen
        or ProximityStateKind.PausedTemporary
        or ProximityStateKind.PausedDisabled
        or ProximityStateKind.PausedNoTarget
        or ProximityStateKind.UnknownBluetooth;
}

public enum ProximityAction
{
    None,
    LockScreen,
    WakeAndUnlock,
    ClearStoredPasswordDueToFailures
}

public sealed class ProximityConfig
{
    public const double MinHysteresisGap = 8.0;

    public bool IsMonitoringEnabled { get; set; } = true;
    public Guid DeviceId { get; set; } = Guid.NewGuid();
    public string CompanionPeerName { get; set; } = "";
    public string CompanionCustomName { get; set; } = "";
    public bool HasCompanionSecret { get; set; }

    public DistancePreset DistancePreset { get; set; } = DistancePreset.Medium;
    public double CalibratedNearRssi { get; set; } = -50.0;
    public double CalibratedFarRssi { get; set; } = -68.0;
    public double UnlockThresholdRssi { get; set; } = -59.0;
    public double LockThresholdRssi { get; set; } = -68.0;

    public double UnlockConfirmSeconds { get; set; } = 0.6;
    public double LeaveConfirmSeconds { get; set; } = 3.0;
    public double SignalLostTimeoutSeconds { get; set; } = 5.0;
    public double HidActiveSuppressionSeconds { get; set; } = 1.5;

    public UnlockMode UnlockMode { get; set; } = UnlockMode.FullAutoCredentialProvider;
    public bool SleepDisplayOnLock { get; set; } = true;
    public int BatteryStandbyMinutes { get; set; } = 20;

    public bool EnableMeetingProtection { get; set; } = true;
    public bool ClearPasswordOnCircuitBreak { get; set; } = true;
    public bool OnlyUnlockAutoLockedSession { get; set; } = true;
    public bool LaunchAtLogin { get; set; } = false;

    [JsonIgnore]
    public string ActiveTargetDisplayName
    {
        get
        {
            if (!HasCompanionSecret) return "尚未认主";
            if (!string.IsNullOrWhiteSpace(CompanionCustomName)) return CompanionCustomName.Trim();
            if (!string.IsNullOrWhiteSpace(CompanionPeerName)) return CompanionPeerName.Trim();
            return "iPhone";
        }
    }

    public void ApplyDistancePreset(DistancePreset preset)
    {
        DistancePreset = preset;
        if (preset == DistancePreset.CustomCalibrated)
        {
            var gap = Math.Max(MinHysteresisGap, Math.Min(11.0, (CalibratedNearRssi - CalibratedFarRssi) * 0.45));
            LockThresholdRssi = Math.Clamp(CalibratedFarRssi, -96.0, -48.0);
            UnlockThresholdRssi = Math.Min(-38.0, Math.Max(LockThresholdRssi + gap, CalibratedNearRssi - 6.0));
        }
        else
        {
            var lockRssi = Math.Clamp(Math.Round(CalibratedNearRssi - preset.DropFromDeskDb()), -94.0, -54.0);
            var unlockRssi = Math.Min(-38.0, Math.Round(lockRssi + preset.ReturnHysteresisDb()));
            LockThresholdRssi = lockRssi;
            UnlockThresholdRssi = unlockRssi;
        }
    }

    public void ApplyRealWorldCalibration(double nearRssi, double farRssi)
    {
        CalibratedNearRssi = Math.Round(nearRssi);
        CalibratedFarRssi = Math.Min(CalibratedNearRssi - 10.0, Math.Round(farRssi));
        DistancePreset = DistancePreset.CustomCalibrated;

        var lockRssi = Math.Clamp(Math.Round(CalibratedFarRssi + 1.5), -95.0, -50.0);
        var desiredGap = Math.Max(MinHysteresisGap, Math.Min(11.0, Math.Round((CalibratedNearRssi - lockRssi) * 0.55)));
        var unlockRssi = Math.Min(-38.0, Math.Round(lockRssi + desiredGap));

        LockThresholdRssi = lockRssi;
        UnlockThresholdRssi = unlockRssi;
    }

    public void EnforceHysteresis()
    {
        if (LockThresholdRssi > UnlockThresholdRssi - MinHysteresisGap)
        {
            LockThresholdRssi = UnlockThresholdRssi - MinHysteresisGap;
        }
    }
}
