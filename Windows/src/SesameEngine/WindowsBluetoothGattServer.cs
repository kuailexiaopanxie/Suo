using System.Runtime.InteropServices.WindowsRuntime;
using SesameCore;
using Windows.Devices.Bluetooth;
using Windows.Devices.Bluetooth.GenericAttributeProfile;
using Windows.Devices.Radios;
using Windows.Storage.Streams;

namespace SesameEngine;

/// <summary>
/// Native Windows 10/11 WinRT BLE GATT Server (GattServiceProvider) implementing the exact same
/// 53554F4B-0001~0004 Challenge-Response protocol as macOS SuoCompanionGATTServer.
/// Interoperates directly with the existing iPhone「芝麻」Companion App with zero protocol changes.
/// </summary>
public sealed class WindowsBluetoothGattServer : IDisposable
{
    private readonly object _gate = new();
    private readonly RssiFilter _rssiFilter = new(
        medianWindowSize: 3,
        windowMaxAgeSeconds: 2.5,
        processNoiseQ: 0.85,
        measurementNoiseR: 2.2);

    private GattServiceProvider? _serviceProvider;
    private GattLocalCharacteristic? _challengeChar;
    private GattLocalCharacteristic? _responseChar;
    private GattLocalCharacteristic? _statusChar;
    private Radio? _bluetoothRadio;

    private string _deviceId = "";
    private byte[]? _activeSecret;
    private byte[]? _pendingPairingSecret;
    private DateTimeOffset? _pendingPairingExpiresAt;
    private bool _isEnabled;

    private uint _challengeSequence = 1;
    private readonly List<(ChallengePacket Packet, DateTimeOffset IssuedAt)> _recentChallenges = new();
    private ChallengePacket? _latestChallenge;

    private bool _isHighFrequencyMode;
    private bool _isScreenLocked;
    private Timer? _challengeTimer;
    private int _currentIntervalMs = 2200;

    private bool _bluetoothAvailable;
    private bool _bluetoothPoweredOn;
    private bool _peripheralRoleSupported;
    private bool _serviceRegistered;
    private bool _isAdvertising;
    private int _subscribedCentralCount;

    private DateTimeOffset? _lastChallengeSentAt;
    private DateTimeOffset? _lastVerifiedResponseAt;
    private bool _awaitingResponseSinceLastChallenge;
    private int _consecutiveTimeouts;
    private ResponseVerificationFailure? _lastAuthFailure;
    private DateTimeOffset? _lastAuthFailureAt;
    private string? _lastCommunicationError;
    private DateTimeOffset? _lastCommunicationErrorAt;

    public event Action<BluetoothHealthReason>? BluetoothHealthChanged;
    public event Action<PairingUiPhase, string, DateTimeOffset?, string>? PairingStateChanged;
    public event Action<string, byte[]>? PairingCompleted;
    public event Action<bool>? CompanionConnectionChanged;
    public event Action<int, double, IReadOnlyList<RssiSample>, int, string, DateTimeOffset>? AuthenticatedHeartbeat;
    public event Action<double, string>? FaceIdUnlockRequested;
    public event Action<string>? RemoteLockRequested;
    public event Action<CompanionDiagnosticSnapshot>? DiagnosticsUpdated;

    public bool IsRunningInSystemService { get; set; }
    public bool IsCredentialProviderRegistered { get; set; }

    public async Task ConfigureAsync(string deviceId, byte[]? sharedSecret, bool enabled)
    {
        lock (_gate)
        {
            _deviceId = deviceId;
            _activeSecret = sharedSecret is { Length: 32 } ? (byte[])sharedSecret.Clone() : null;
            _isEnabled = enabled;
        }

        await RefreshAdapterHealthAsync();

        if (enabled && _bluetoothAvailable && _bluetoothPoweredOn && _peripheralRoleSupported)
        {
            await EnsureServiceAndAdvertisingAsync();
            RescheduleChallengeTimer();
        }
        else if (!enabled)
        {
            StopAdvertisingAndTimers();
        }
        EmitDiagnostics();
    }

    public async Task RefreshAdapterHealthAsync()
    {
        try
        {
            var adapter = await BluetoothAdapter.GetDefaultAsync();
            if (adapter is null)
            {
                _bluetoothAvailable = false;
                _bluetoothPoweredOn = false;
                _peripheralRoleSupported = false;
                BluetoothHealthChanged?.Invoke(BluetoothHealthReason.Unavailable);
                EmitDiagnostics();
                return;
            }

            _bluetoothAvailable = true;
            _peripheralRoleSupported = adapter.IsPeripheralRoleSupported;

            if (_bluetoothRadio is null)
            {
                _bluetoothRadio = await adapter.GetRadioAsync();
                if (_bluetoothRadio is not null)
                {
                    _bluetoothRadio.StateChanged += OnRadioStateChanged;
                }
            }

            _bluetoothPoweredOn = _bluetoothRadio is null || _bluetoothRadio.State == RadioState.On;

            if (!_bluetoothPoweredOn)
            {
                BluetoothHealthChanged?.Invoke(BluetoothHealthReason.PoweredOff);
            }
            else if (!_peripheralRoleSupported)
            {
                BluetoothHealthChanged?.Invoke(BluetoothHealthReason.PeripheralRoleUnsupported);
            }
            else
            {
                BluetoothHealthChanged?.Invoke(BluetoothHealthReason.None);
            }
        }
        catch (Exception ex)
        {
            _lastCommunicationError = $"蓝牙适配器检测异常：{ex.Message}";
            _lastCommunicationErrorAt = DateTimeOffset.UtcNow;
            BluetoothHealthChanged?.Invoke(BluetoothHealthReason.Unavailable);
        }

        EmitDiagnostics();
    }

    private async void OnRadioStateChanged(Radio sender, object args)
    {
        _bluetoothPoweredOn = sender.State == RadioState.On;
        if (!_bluetoothPoweredOn)
        {
            lock (_gate)
            {
                _subscribedCentralCount = 0;
                _awaitingResponseSinceLastChallenge = false;
                _consecutiveTimeouts = 0;
            }
            CompanionConnectionChanged?.Invoke(false);
            BluetoothHealthChanged?.Invoke(BluetoothHealthReason.PoweredOff);
            StopAdvertisingAndTimers();
        }
        else
        {
            BluetoothHealthChanged?.Invoke(_peripheralRoleSupported
                ? BluetoothHealthReason.None
                : BluetoothHealthReason.PeripheralRoleUnsupported);
            if (_isEnabled && _peripheralRoleSupported)
            {
                await EnsureServiceAndAdvertisingAsync();
                RescheduleChallengeTimer();
            }
        }
        EmitDiagnostics();
    }

    public void UpdateRuntimeFlags(bool highFrequency, bool isScreenLocked)
    {
        bool freqChanged;
        bool lockChanged;
        lock (_gate)
        {
            freqChanged = _isHighFrequencyMode != highFrequency;
            lockChanged = _isScreenLocked != isScreenLocked;
            _isHighFrequencyMode = highFrequency;
            _isScreenLocked = isScreenLocked;
        }

        if (freqChanged) RescheduleChallengeTimer();
        if (lockChanged) _ = PushLockStatusNotificationAsync();
    }

    public async Task StartQrPairingAsync(string deviceId, string pcName)
    {
        await RefreshAdapterHealthAsync();
        if (!_bluetoothAvailable || !_bluetoothPoweredOn)
        {
            PairingStateChanged?.Invoke(PairingUiPhase.Failed, "", null, "请先开启 Windows 蓝牙后再生成配对二维码");
            return;
        }
        if (!_peripheralRoleSupported)
        {
            PairingStateChanged?.Invoke(PairingUiPhase.Failed, "", null, "当前蓝牙适配器不支持 BLE 外设模式，无法与 iPhone 伴侣配对");
            return;
        }

        var freshSecret = SuoCryptoAuth.GenerateSharedSecret();
        var now = DateTimeOffset.UtcNow;
        var expiresAt = now.AddSeconds(180);
        var payload = new QrPairingPayload(deviceId, pcName, freshSecret, validForSeconds: 180, now: now);
        var qrString = payload.EncodeQrString();

        lock (_gate)
        {
            _deviceId = deviceId;
            _isEnabled = true;
            _pendingPairingSecret = freshSecret;
            _pendingPairingExpiresAt = expiresAt;
            _isHighFrequencyMode = true;
        }

        await EnsureServiceAndAdvertisingAsync();
        RescheduleChallengeTimer();
        PairingStateChanged?.Invoke(PairingUiPhase.WaitingForQrScan, qrString, expiresAt, "等待 iPhone 扫描二维码");
        EmitDiagnostics();
    }

    public void CancelQrPairing()
    {
        lock (_gate)
        {
            _pendingPairingSecret = null;
            _pendingPairingExpiresAt = null;
        }
        PairingStateChanged?.Invoke(PairingUiPhase.Idle, "", null, "");
        RescheduleChallengeTimer();
        EmitDiagnostics();
    }

    public void ResetFilter()
    {
        lock (_gate) _rssiFilter.Reset();
    }

    public void TriggerImmediateChallenge()
    {
        _ = BroadcastFreshChallengeAsync();
    }

    public async Task RetryConnectionAsync()
    {
        lock (_gate)
        {
            _consecutiveTimeouts = 0;
            _awaitingResponseSinceLastChallenge = false;
        }
        await RefreshAdapterHealthAsync();
        if (_isEnabled && _bluetoothAvailable && _bluetoothPoweredOn && _peripheralRoleSupported)
        {
            await EnsureServiceAndAdvertisingAsync();
            await BroadcastFreshChallengeAsync();
        }
        EmitDiagnostics();
    }

    private async Task EnsureServiceAndAdvertisingAsync()
    {
        try
        {
            if (_serviceProvider is null)
            {
                var createResult = await GattServiceProvider.CreateAsync(SuoGattConstants.ServiceUuid);
                if (createResult.Error != BluetoothError.Success)
                {
                    _serviceRegistered = false;
                    _lastCommunicationError = $"GATT 服务创建失败：{createResult.Error}";
                    _lastCommunicationErrorAt = DateTimeOffset.UtcNow;
                    EmitDiagnostics();
                    return;
                }

                var provider = createResult.ServiceProvider;
                var service = provider.Service;

                var challengeParams = new GattLocalCharacteristicParameters
                {
                    CharacteristicProperties = GattCharacteristicProperties.Read | GattCharacteristicProperties.Notify,
                    ReadProtectionLevel = GattProtectionLevel.Plain
                };
                var chRes = await service.CreateCharacteristicAsync(SuoGattConstants.ChallengeCharUuid, challengeParams);
                if (chRes.Error != BluetoothError.Success)
                {
                    _lastCommunicationError = $"Challenge 特征注册失败：{chRes.Error}";
                    _lastCommunicationErrorAt = DateTimeOffset.UtcNow;
                    return;
                }
                _challengeChar = chRes.Characteristic;
                _challengeChar.ReadRequested += OnChallengeReadRequested;
                _challengeChar.SubscribedClientsChanged += OnChallengeSubscribedClientsChanged;

                var responseParams = new GattLocalCharacteristicParameters
                {
                    CharacteristicProperties = GattCharacteristicProperties.Write | GattCharacteristicProperties.WriteWithoutResponse,
                    WriteProtectionLevel = GattProtectionLevel.Plain
                };
                var respRes = await service.CreateCharacteristicAsync(SuoGattConstants.ResponseCharUuid, responseParams);
                if (respRes.Error != BluetoothError.Success)
                {
                    _lastCommunicationError = $"Response 特征注册失败：{respRes.Error}";
                    _lastCommunicationErrorAt = DateTimeOffset.UtcNow;
                    return;
                }
                _responseChar = respRes.Characteristic;
                _responseChar.WriteRequested += OnResponseWriteRequested;

                var statusParams = new GattLocalCharacteristicParameters
                {
                    CharacteristicProperties = GattCharacteristicProperties.Read | GattCharacteristicProperties.Notify,
                    ReadProtectionLevel = GattProtectionLevel.Plain
                };
                var stRes = await service.CreateCharacteristicAsync(SuoGattConstants.StatusCharUuid, statusParams);
                if (stRes.Error != BluetoothError.Success)
                {
                    _lastCommunicationError = $"Status 特征注册失败：{stRes.Error}";
                    _lastCommunicationErrorAt = DateTimeOffset.UtcNow;
                    return;
                }
                _statusChar = stRes.Characteristic;
                _statusChar.ReadRequested += OnStatusReadRequested;

                provider.AdvertisementStatusChanged += OnAdvertisementStatusChanged;
                _serviceProvider = provider;
                _serviceRegistered = true;
                _lastCommunicationError = null;
            }

            if (_serviceProvider.AdvertisementStatus != GattServiceProviderAdvertisementStatus.Started)
            {
                var advParams = new GattServiceProviderAdvertisingParameters
                {
                    IsDiscoverable = true,
                    IsConnectable = true
                };
                _serviceProvider.StartAdvertising(advParams);
                _isAdvertising = true;
            }
        }
        catch (Exception ex)
        {
            _lastCommunicationError = $"启动 BLE 服务异常：{ex.Message}";
            _lastCommunicationErrorAt = DateTimeOffset.UtcNow;
        }
    }

    private void OnAdvertisementStatusChanged(GattServiceProvider sender, GattServiceProviderAdvertisementStatusChangedEventArgs args)
    {
        _isAdvertising = args.Status == GattServiceProviderAdvertisementStatus.Started;
        if (args.Error != BluetoothError.Success)
        {
            _lastCommunicationError = $"BLE 广播状态异常：{args.Error}";
            _lastCommunicationErrorAt = DateTimeOffset.UtcNow;
        }
        EmitDiagnostics();
    }

    private void OnChallengeSubscribedClientsChanged(GattLocalCharacteristic sender, object args)
    {
        int count = sender.SubscribedClients.Count;
        bool connectedChanged;
        bool nowConnected = count > 0;
        lock (_gate)
        {
            bool wasConnected = _subscribedCentralCount > 0;
            _subscribedCentralCount = count;
            connectedChanged = wasConnected != nowConnected;
            if (!nowConnected)
            {
                _awaitingResponseSinceLastChallenge = false;
                _consecutiveTimeouts = 0;
            }
            else if (connectedChanged)
            {
                _consecutiveTimeouts = 0;
            }
        }

        if (connectedChanged)
        {
            CompanionConnectionChanged?.Invoke(nowConnected);
        }

        if (nowConnected)
        {
            _ = BroadcastFreshChallengeAsync();
            _ = PushLockStatusNotificationAsync();
        }
        EmitDiagnostics();
    }

    private async void OnChallengeReadRequested(GattLocalCharacteristic sender, GattReadRequestedEventArgs args)
    {
        using var deferral = args.GetDeferral();
        try
        {
            var req = await args.GetRequestAsync();
            if (req is null) return;

            byte[] encoded;
            lock (_gate)
            {
                if (_latestChallenge is null)
                {
                    _challengeSequence++;
                    _latestChallenge = new ChallengePacket(ChallengeFlags.None, _challengeSequence);
                    _recentChallenges.Add((_latestChallenge, DateTimeOffset.UtcNow));
                }
                encoded = _latestChallenge.Encode();
            }
            req.RespondWithValue(encoded.AsBuffer());
        }
        catch { }
    }

    private async void OnStatusReadRequested(GattLocalCharacteristic sender, GattReadRequestedEventArgs args)
    {
        using var deferral = args.GetDeferral();
        try
        {
            var req = await args.GetRequestAsync();
            if (req is null) return;
            byte statusByte;
            lock (_gate) statusByte = _isScreenLocked ? (byte)0x01 : (byte)0x00;
            req.RespondWithValue(new[] { statusByte }.AsBuffer());
        }
        catch { }
    }

    private async void OnResponseWriteRequested(GattLocalCharacteristic sender, GattWriteRequestedEventArgs args)
    {
        using var deferral = args.GetDeferral();
        try
        {
            var req = await args.GetRequestAsync();
            if (req is null) return;
            var reader = DataReader.FromBuffer(req.Value);
            var bytes = new byte[reader.UnconsumedBufferLength];
            reader.ReadBytes(bytes);

            HandleIncomingSignedResponse(bytes);

            if (req.Option == GattWriteOption.WriteWithResponse)
            {
                req.Respond();
            }
        }
        catch (Exception ex)
        {
            _lastCommunicationError = $"处理手机写入报文失败：{ex.Message}";
            _lastCommunicationErrorAt = DateTimeOffset.UtcNow;
            EmitDiagnostics();
        }
    }

    private void RescheduleChallengeTimer()
    {
        int desiredMs;
        bool enabled;
        lock (_gate)
        {
            enabled = _isEnabled;
            desiredMs = (_isHighFrequencyMode || _pendingPairingSecret is not null) ? 750 : 2200;
        }

        if (!enabled)
        {
            _challengeTimer?.Dispose();
            _challengeTimer = null;
            return;
        }

        if (_challengeTimer is not null && _currentIntervalMs == desiredMs) return;

        _challengeTimer?.Dispose();
        _currentIntervalMs = desiredMs;
        _challengeTimer = new Timer(state => { _ = BroadcastFreshChallengeAsync(); }, null, 300, desiredMs);
    }

    private void StopAdvertisingAndTimers()
    {
        _challengeTimer?.Dispose();
        _challengeTimer = null;
        try
        {
            if (_serviceProvider is not null &&
                _serviceProvider.AdvertisementStatus == GattServiceProviderAdvertisementStatus.Started)
            {
                _serviceProvider.StopAdvertising();
            }
            _isAdvertising = false;
        }
        catch { }
    }

    private async Task BroadcastFreshChallengeAsync()
    {
        GattLocalCharacteristic? chChar;
        byte[]? encoded = null;
        bool expiredPairing = false;
        bool shouldEmitDiag = false;

        lock (_gate)
        {
            chChar = _challengeChar;
            var now = DateTimeOffset.UtcNow;

            if (_pendingPairingExpiresAt is DateTimeOffset exp && now > exp)
            {
                _pendingPairingSecret = null;
                _pendingPairingExpiresAt = null;
                expiredPairing = true;
            }

            if (chChar is null || _subscribedCentralCount <= 0)
            {
                if (expiredPairing)
                    PairingStateChanged?.Invoke(PairingUiPhase.Failed, "", null, "二维码已过期，请重新生成");
                return;
            }

            if (_awaitingResponseSinceLastChallenge &&
                _lastChallengeSentAt is DateTimeOffset lastSent &&
                (now - lastSent).TotalSeconds >= 1.8)
            {
                _consecutiveTimeouts = Math.Min(999, _consecutiveTimeouts + 1);
            }

            _challengeSequence++;
            var flags = ChallengeFlags.None;
            if (_isScreenLocked) flags |= ChallengeFlags.ScreenLocked;
            if (_isHighFrequencyMode) flags |= ChallengeFlags.HighFrequencyMode;
            if (_pendingPairingSecret is not null) flags |= ChallengeFlags.PairingHandshake;

            var packet = new ChallengePacket(flags, _challengeSequence);
            _latestChallenge = packet;
            _lastChallengeSentAt = now;
            _awaitingResponseSinceLastChallenge = true;

            _recentChallenges.Add((packet, now));
            _recentChallenges.RemoveAll(c => (now - c.IssuedAt).TotalSeconds > 12.0);
            if (_recentChallenges.Count > 4)
            {
                _recentChallenges.RemoveRange(0, _recentChallenges.Count - 4);
            }

            encoded = packet.Encode();
            shouldEmitDiag = _consecutiveTimeouts > 0 || _lastVerifiedResponseAt is null;
        }

        if (expiredPairing)
        {
            PairingStateChanged?.Invoke(PairingUiPhase.Failed, "", null, "二维码已过期，请重新生成");
        }

        if (chChar is not null && encoded is not null)
        {
            try
            {
                await chChar.NotifyValueAsync(encoded.AsBuffer());
            }
            catch (Exception ex)
            {
                _lastCommunicationError = $"发送挑战通知失败：{ex.Message}";
                _lastCommunicationErrorAt = DateTimeOffset.UtcNow;
                shouldEmitDiag = true;
            }
        }

        if (shouldEmitDiag) EmitDiagnostics();
    }

    private async Task PushLockStatusNotificationAsync()
    {
        GattLocalCharacteristic? stChar;
        byte statusByte;
        lock (_gate)
        {
            stChar = _statusChar;
            statusByte = _isScreenLocked ? (byte)0x01 : (byte)0x00;
            if (stChar is null || _subscribedCentralCount <= 0) return;
        }

        try
        {
            await stChar.NotifyValueAsync(new[] { statusByte }.AsBuffer());
        }
        catch { }
    }

    private void HandleIncomingSignedResponse(byte[] data)
    {
        var now = DateTimeOffset.UtcNow;
        VerifiedResponse? verified = null;
        byte[]? newlyPairedSecret = null;
        string? newlyPairedPhoneName = null;

        lock (_gate)
        {
            var validChallenges = _recentChallenges.Select(c => c.Packet).ToList();

            // 1. Check pending QR pairing secret first
            if (_pendingPairingSecret is byte[] pendingSecret &&
                _pendingPairingExpiresAt is DateTimeOffset exp &&
                now <= exp)
            {
                var pairCheck = SuoCryptoAuth.VerifyResponseDetailed(data, validChallenges, _deviceId, pendingSecret);
                if (pairCheck.IsSuccess && pairCheck.Verified is VerifiedResponse v)
                {
                    _recentChallenges.RemoveAll(c => c.Packet.Sequence == v.Sequence);
                    _activeSecret = pendingSecret;
                    _pendingPairingSecret = null;
                    _pendingPairingExpiresAt = null;
                    _lastAuthFailure = null;
                    _lastAuthFailureAt = null;
                    _lastCommunicationError = null;
                    _consecutiveTimeouts = 0;
                    _awaitingResponseSinceLastChallenge = false;
                    _rssiFilter.Reset();

                    verified = v;
                    newlyPairedSecret = (byte[])pendingSecret.Clone();
                    newlyPairedPhoneName = string.IsNullOrWhiteSpace(v.PhoneName) ? "iPhone" : v.PhoneName;
                }
            }

            // 2. Verify against established 32-byte shared secret
            if (verified is null)
            {
                if (_activeSecret is null) return;

                var check = SuoCryptoAuth.VerifyResponseDetailed(data, validChallenges, _deviceId, _activeSecret);
                if (check.IsSuccess && check.Verified is VerifiedResponse v)
                {
                    _recentChallenges.RemoveAll(c => c.Packet.Sequence == v.Sequence);
                    _lastAuthFailure = null;
                    _lastAuthFailureAt = null;
                    _lastCommunicationError = null;
                    _consecutiveTimeouts = 0;
                    _awaitingResponseSinceLastChallenge = false;
                    verified = v;
                }
                else if (check.Failure is ResponseVerificationFailure fail)
                {
                    _lastAuthFailure = fail;
                    _lastAuthFailureAt = now;
                    _lastCommunicationError = fail.TechnicalDescription();
                    _lastCommunicationErrorAt = now;
                }
            }
        }

        if (newlyPairedSecret is not null && newlyPairedPhoneName is not null)
        {
            PairingCompleted?.Invoke(newlyPairedPhoneName, newlyPairedSecret);
            PairingStateChanged?.Invoke(PairingUiPhase.PairedSuccessfully, "", null, $"已认主 {newlyPairedPhoneName}，设备身份验证正常");
            RescheduleChallengeTimer();
        }

        if (verified is null)
        {
            EmitDiagnostics();
            return;
        }

        ProcessVerifiedHeartbeat(verified, now);
    }

    private void ProcessVerifiedHeartbeat(VerifiedResponse verified, DateTimeOffset now)
    {
        int intervalMs = 0;
        double? filtered;
        IReadOnlyList<RssiSample> history;
        string phoneLabel = string.IsNullOrWhiteSpace(verified.PhoneName) ? "iPhone" : verified.PhoneName;

        lock (_gate)
        {
            if (_lastVerifiedResponseAt is DateTimeOffset prev)
            {
                intervalMs = Math.Clamp((int)(now - prev).TotalMilliseconds, 50, 10_000);
            }
            _lastVerifiedResponseAt = now;

            if (verified.Flags.HasFlag(ResponseFlags.RemoteLockRequested))
            {
                RemoteLockRequested?.Invoke(phoneLabel);
                EmitDiagnostics();
                return;
            }

            filtered = _rssiFilter.Process(verified.Rssi, allowPositiveCloseRange: true, timestamp: now);
            history = _rssiFilter.Samples;
        }

        if (filtered is double f)
        {
            AuthenticatedHeartbeat?.Invoke(verified.Rssi, f, history, intervalMs, phoneLabel, now);
            if (verified.Flags.HasFlag(ResponseFlags.FaceIdUnlockApproved))
            {
                FaceIdUnlockRequested?.Invoke(f, phoneLabel);
            }
        }

        EmitDiagnostics();
    }

    public CompanionDiagnosticSnapshot GetDiagnosticsSnapshot()
    {
        lock (_gate)
        {
            return new CompanionDiagnosticSnapshot
            {
                BluetoothAvailable = _bluetoothAvailable,
                BluetoothPoweredOn = _bluetoothPoweredOn,
                PeripheralRoleSupported = _peripheralRoleSupported,
                ServiceRegistered = _serviceRegistered,
                IsAdvertising = _isAdvertising,
                SubscribedCentralCount = _subscribedCentralCount,
                IsHighFrequencyMode = _isHighFrequencyMode,
                ChallengeIntervalMs = _currentIntervalMs,
                LastChallengeSentAt = _lastChallengeSentAt,
                LastVerifiedResponseAt = _lastVerifiedResponseAt,
                ConsecutiveChallengeTimeouts = _consecutiveTimeouts,
                LastAuthFailure = _lastAuthFailure,
                LastAuthFailureAt = _lastAuthFailureAt,
                LastCommunicationError = _lastCommunicationError,
                LastCommunicationErrorAt = _lastCommunicationErrorAt,
                RssiWindowCapacity = _rssiFilter.WindowCapacity,
                RssiWindowMaxAge = _rssiFilter.WindowMaxAgeSeconds,
                RssiActiveWindowCount = _rssiFilter.ActiveWindowCount,
                RecentSpreadDb = _rssiFilter.RecentSpreadDb,
                IsRunningInSystemService = IsRunningInSystemService,
                IsCredentialProviderRegistered = IsCredentialProviderRegistered
            };
        }
    }

    private void EmitDiagnostics()
    {
        DiagnosticsUpdated?.Invoke(GetDiagnosticsSnapshot());
    }

    public void Dispose()
    {
        StopAdvertisingAndTimers();
        if (_bluetoothRadio is not null)
        {
            _bluetoothRadio.StateChanged -= OnRadioStateChanged;
        }
    }
}
