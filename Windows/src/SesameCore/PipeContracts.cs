using System.Text.Json.Serialization;

namespace SesameCore;

/// <summary>
/// Shared Named Pipe IPC contracts connecting SesameService (Session 0), SesameApp (WPF UI),
/// and SesameCredProvider (C++ Winlogon COM DLL).
/// </summary>
public static class SesamePipeNames
{
    public const string UiControlPipe = "SesameOpenGate.UiPipe.v1";
    public const string CredProviderUnlockPipe = "SesameOpenGate.CredUnlockPipe.v1";
}

[JsonConverter(typeof(JsonStringEnumConverter))]
public enum PairingUiPhase
{
    Idle,
    WaitingForQrScan,
    PairedSuccessfully,
    Failed
}

[JsonConverter(typeof(JsonStringEnumConverter))]
public enum CalibrationUiPhase
{
    Idle,
    SamplingNear,
    ReadyForFar,
    SamplingFar,
    Completed,
    Failed
}

public sealed record CompanionDiagnosticSnapshot
{
    public bool BluetoothAvailable { get; init; }
    public bool BluetoothPoweredOn { get; init; }
    public bool PeripheralRoleSupported { get; init; }
    public bool ServiceRegistered { get; init; }
    public bool IsAdvertising { get; init; }
    public int SubscribedCentralCount { get; init; }
    public int RejectedCentralCount { get; init; }
    public int IgnoredUnauthorizedCount { get; init; }
    public bool IsHighFrequencyMode { get; init; }
    public int ChallengeIntervalMs { get; init; } = 2200;
    public DateTimeOffset? LastChallengeSentAt { get; init; }
    public DateTimeOffset? LastVerifiedResponseAt { get; init; }
    public int ConsecutiveChallengeTimeouts { get; init; }
    public ResponseVerificationFailure? LastAuthFailure { get; init; }
    public DateTimeOffset? LastAuthFailureAt { get; init; }
    public string? LastCommunicationError { get; init; }
    public DateTimeOffset? LastCommunicationErrorAt { get; init; }
    public int RssiWindowCapacity { get; init; } = 3;
    public double RssiWindowMaxAge { get; init; } = 6.5;
    public int RssiActiveWindowCount { get; init; }
    public double? RecentSpreadDb { get; init; }
    public DeviceMotionState PhoneMotionState { get; init; } = DeviceMotionState.Unknown;
    public bool IsRunningInSystemService { get; init; }
    public bool IsCredentialProviderRegistered { get; init; }
    public int ConnectedCredProviderCount { get; init; }
    public string? LastCredProviderStatus { get; init; }
}

public sealed record EngineStatusSnapshot
{
    public ProximityConfig Config { get; init; } = new();
    public ProximityState State { get; init; } = new(ProximityStateKind.PausedNoTarget);
    public BluetoothHealthReason BluetoothHealth { get; init; } = BluetoothHealthReason.None;
    public bool IsCompanionConnected { get; init; }
    public int? CurrentRawRssi { get; init; }
    public double? CurrentFilteredRssi { get; init; }
    public DateTimeOffset? LastPacketAt { get; init; }
    public int LastSampleIntervalMs { get; init; }
    public List<RssiSample> RssiSamples { get; init; } = new();
    public string? ActiveMeetingOrFullscreenApp { get; init; }
    public bool HasStoredWindowsCredential { get; init; }
    public string StoredWindowsAccountName { get; init; } = "";
    public string PowerStatusBadge { get; init; } = "检测中";
    public bool IsOnAcPower { get; init; } = true;
    public bool IsRunningSelfTest { get; init; }
    public bool IsRecoveringGuard { get; init; }
    public string LastUnlockOutcomeText { get; init; } = "尚未触发";
    public bool? LastUnlockSucceeded { get; init; }

    public PairingUiPhase PairingPhase { get; init; } = PairingUiPhase.Idle;
    public string PairingQrContent { get; init; } = "";
    public DateTimeOffset? PairingQrExpiresAt { get; init; }
    public string PairingMessage { get; init; } = "";

    public CalibrationUiPhase CalibrationPhase { get; init; } = CalibrationUiPhase.Idle;
    public double CalibrationProgress { get; init; }
    public double CalibrationNearRssi { get; init; }
    public double CalibrationFarRssi { get; init; }
    public string CalibrationMessage { get; init; } = "";

    public CompanionDiagnosticSnapshot Diagnostics { get; init; } = new();
}

public sealed record PipeCommandRequest
{
    public string Action { get; init; } = "";
    public ProximityConfig? Config { get; init; }
    public string? StringArg { get; init; }
    public string? StringArg2 { get; init; }
    public int IntArg { get; init; }
    public double DoubleArg { get; init; }
}

public sealed record PipeCommandResponse
{
    public bool Ok { get; init; }
    public string? Error { get; init; }
    public EngineStatusSnapshot? Status { get; init; }
}
