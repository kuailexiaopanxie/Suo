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
    private readonly SemaphoreSlim _serviceGate = new(1, 1);
    private readonly RssiFilter _rssiFilter = new(
        medianWindowSize: 3,
        windowMaxAgeSeconds: 6.5,
        processNoiseQ: 0.55,
        measurementNoiseR: 2.8);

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
    private readonly Dictionary<string, HashSet<uint>> _consumedSequencesByCentral = new(StringComparer.OrdinalIgnoreCase);
    private readonly CentralAuthorizationTracker _authTracker = new();
    private readonly HashSet<string> _knownSubscribedIds = new(StringComparer.OrdinalIgnoreCase);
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
    private int _rejectedCentralCount;
    private bool _reportedCompanionConnected;

    private DateTimeOffset? _lastChallengeSentAt;
    private DateTimeOffset? _lastVerifiedResponseAt;
    private bool _awaitingResponseSinceLastChallenge;
    private int _consecutiveTimeouts;
    private ResponseVerificationFailure? _lastAuthFailure;
    private DateTimeOffset? _lastAuthFailureAt;
    private string? _lastCommunicationError;
    private DateTimeOffset? _lastCommunicationErrorAt;
    private DeviceMotionState _lastPhoneMotionState = DeviceMotionState.Unknown;

    public event Action<BluetoothHealthReason>? BluetoothHealthChanged;
    public event Action<PairingUiPhase, string, DateTimeOffset?, string>? PairingStateChanged;
    public event Action<string, byte[]>? PairingCompleted;
    public event Action<bool>? CompanionConnectionChanged;
    public event Action<int, double, IReadOnlyList<RssiSample>, int, string, DeviceMotionState, DateTimeOffset>? AuthenticatedHeartbeat;
    public event Action<double, string>? FaceIdUnlockRequested;
    public event Action<string>? RemoteLockRequested;
    public event Action<CompanionDiagnosticSnapshot>? DiagnosticsUpdated;

    public bool IsRunningInSystemService { get; set; }
    public bool IsCredentialProviderRegistered { get; set; }

    public async Task ConfigureAsync(string deviceId, byte[]? sharedSecret, bool enabled)
    {
        bool? connectionChangedTo = null;
        lock (_gate)
        {
            var nextSecret = sharedSecret is { Length: 32 } ? (byte[])sharedSecret.Clone() : null;
            bool secretChanged = !SecretsEqual(_activeSecret, nextSecret);
            _deviceId = deviceId;
            _activeSecret = nextSecret;
            _isEnabled = enabled;
            if (secretChanged)
            {
                _authTracker.ResetForSecretChange();
                _consumedSequencesByCentral.Clear();
                _lastAuthFailure = null;
                _lastAuthFailureAt = null;
                connectionChangedTo = SyncConnectionStateLocked();
            }
        }
        if (connectionChangedTo is bool conn) CompanionConnectionChanged?.Invoke(conn);

        await RefreshAdapterHealthAsync();

        if (enabled && _bluetoothAvailable && _bluetoothPoweredOn && _peripheralRoleSupported)
        {
            await EnsureServiceAndAdvertisingAsync();
            RescheduleChallengeTimer();
        }
        else if (!enabled)
        {
            await StopAdvertisingAndTimersAsync();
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
            bool? connChange;
            lock (_gate)
            {
                _knownSubscribedIds.Clear();
                _consumedSequencesByCentral.Clear();
                connChange = SyncConnectionStateLocked();
            }
            if (connChange is bool c) CompanionConnectionChanged?.Invoke(c);
            BluetoothHealthChanged?.Invoke(BluetoothHealthReason.PoweredOff);
            await StopAdvertisingAndTimersAsync();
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
            PairingStateChanged?.Invoke(PairingUiPhase.Failed, "", null, "当前蓝牙适配器不支持 BLE 外设模式，无法与手机伴侣配对");
            return;
        }

        var freshSecret = SuoCryptoAuth.GenerateSharedSecret();
        var now = DateTimeOffset.UtcNow;
        var expiresAt = now.AddSeconds(180);
        var payload = new QrPairingPayload(deviceId, pcName, freshSecret, validForSeconds: 180, now: now);
        var qrString = payload.EncodeQrString();

        bool? connChange;
        lock (_gate)
        {
            _deviceId = deviceId;
            _isEnabled = true;
            _pendingPairingSecret = freshSecret;
            _pendingPairingExpiresAt = expiresAt;
            _authTracker.ResetForPairingOrRetry();
            _isHighFrequencyMode = true;
            connChange = SyncConnectionStateLocked();
        }
        if (connChange is bool c) CompanionConnectionChanged?.Invoke(c);

        await EnsureServiceAndAdvertisingAsync();
        RescheduleChallengeTimer();
        PairingStateChanged?.Invoke(PairingUiPhase.WaitingForQrScan, qrString, expiresAt, "等待手机扫描二维码");
        EmitDiagnostics();
    }

    public void CancelQrPairing()
    {
        bool? connChange;
        lock (_gate)
        {
            _pendingPairingSecret = null;
            _pendingPairingExpiresAt = null;
            connChange = SyncConnectionStateLocked();
        }
        if (connChange is bool c) CompanionConnectionChanged?.Invoke(c);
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
        bool? connChange;
        lock (_gate)
        {
            _consecutiveTimeouts = 0;
            _awaitingResponseSinceLastChallenge = false;
            _authTracker.ResetForPairingOrRetry();
            connChange = SyncConnectionStateLocked();
        }
        if (connChange is bool c) CompanionConnectionChanged?.Invoke(c);
        await RefreshAdapterHealthAsync();
        if (_isEnabled && _bluetoothAvailable && _bluetoothPoweredOn && _peripheralRoleSupported)
        {
            await EnsureServiceAndAdvertisingAsync();
            await BroadcastFreshChallengeAsync();
        }
        EmitDiagnostics();
    }

    private static bool SecretsEqual(byte[]? a, byte[]? b)
    {
        if (ReferenceEquals(a, b)) return true;
        if (a is null || b is null || a.Length != b.Length) return false;
        return a.AsSpan().SequenceEqual(b);
    }

    private static string GetSessionDeviceId(GattSession? session)
    {
        try
        {
            var id = session?.DeviceId?.Id;
            return string.IsNullOrWhiteSpace(id) ? "unknown-session" : id;
        }
        catch
        {
            return "unknown-session";
        }
    }

    private bool? SyncConnectionStateLocked()
    {
        bool isPairing = _pendingPairingSecret is not null;
        var targets = _authTracker.ChallengeTargetIds(_knownSubscribedIds, isPairing);
        _subscribedCentralCount = targets.Count;
        _rejectedCentralCount = _authTracker.ActiveRejectedCount(_knownSubscribedIds);

        bool nowConnected = targets.Count > 0;
        if (_reportedCompanionConnected == nowConnected) return null;

        _reportedCompanionConnected = nowConnected;
        if (!nowConnected)
        {
            _awaitingResponseSinceLastChallenge = false;
            _consecutiveTimeouts = 0;
            _lastPhoneMotionState = DeviceMotionState.Unknown;
        }
        else
        {
            _consecutiveTimeouts = 0;
        }
        return nowConnected;
    }

    private void PruneRecentChallengesLocked(DateTimeOffset now)
    {
        _recentChallenges.RemoveAll(c => (now - c.IssuedAt).TotalSeconds > 12.0);
        if (_recentChallenges.Count > 6)
        {
            _recentChallenges.RemoveRange(0, _recentChallenges.Count - 6);
        }
        var activeSeqs = new HashSet<uint>(_recentChallenges.Select(c => c.Packet.Sequence));
        foreach (var key in _consumedSequencesByCentral.Keys.ToList())
        {
            _consumedSequencesByCentral[key].IntersectWith(activeSeqs);
            if (_consumedSequencesByCentral[key].Count == 0)
            {
                _consumedSequencesByCentral.Remove(key);
            }
        }
    }

    private async Task EnsureServiceAndAdvertisingAsync()
    {
        await _serviceGate.WaitAsync();
        try
        {
            bool enabled;
            lock (_gate) enabled = _isEnabled;
            if (!enabled) return;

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

            lock (_gate) enabled = _isEnabled;
            if (!enabled)
            {
                TeardownServiceProviderLocked();
                return;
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
        finally
        {
            _serviceGate.Release();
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
        bool enabled;
        lock (_gate) enabled = _isEnabled;
        if (!enabled) return;

        var clients = sender.SubscribedClients.ToList();
        var currentIds = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
        var newlyJoined = new List<(string DeviceId, GattSubscribedClient Client)>();
        bool? connChange;
        bool shouldBroadcast = false;
        var probeClients = new List<GattSubscribedClient>();

        lock (_gate)
        {
            foreach (var client in clients)
            {
                var id = GetSessionDeviceId(client.Session);
                currentIds.Add(id);
                if (!_knownSubscribedIds.Contains(id))
                {
                    newlyJoined.Add((id, client));
                }
            }

            foreach (var stale in _knownSubscribedIds.Where(id => !currentIds.Contains(id)).ToList())
            {
                _consumedSequencesByCentral.Remove(stale);
            }
            _knownSubscribedIds.Clear();
            foreach (var id in currentIds) _knownSubscribedIds.Add(id);

            connChange = SyncConnectionStateLocked();
            bool isPairing = _pendingPairingSecret is not null;
            var activeTargets = _authTracker.ChallengeTargetIds(_knownSubscribedIds, isPairing);

            foreach (var (id, client) in newlyJoined)
            {
                if (!isPairing && _authTracker.IsRejected(id)) continue;
                if (activeTargets.Contains(id))
                {
                    shouldBroadcast = true;
                }
                else
                {
                    probeClients.Add(client);
                }
            }
        }

        if (connChange is bool c)
        {
            CompanionConnectionChanged?.Invoke(c);
        }

        if (shouldBroadcast)
        {
            _ = BroadcastFreshChallengeAsync();
            _ = PushLockStatusNotificationAsync();
        }
        foreach (var probe in probeClients)
        {
            _ = SendTargetedProbeChallengeAsync(probe);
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
            var clientId = GetSessionDeviceId(args.Session);

            byte[]? encoded = null;
            bool rejectRead;
            bool serverDisabled;
            lock (_gate)
            {
                serverDisabled = !_isEnabled;
                rejectRead = !serverDisabled && _authTracker.ShouldRejectUnauthorizedRead(clientId, _pendingPairingSecret is not null);
                if (!serverDisabled && !rejectRead)
                {
                    // Always mint a fresh unconsumed challenge on explicit GATT Read so on-demand
                    // phone commands (Remote Lock / Biometric Unlock) never collide with a consumed heartbeat sequence.
                    var now = DateTimeOffset.UtcNow;
                    _challengeSequence++;
                    var flags = ChallengeFlags.None;
                    if (_isScreenLocked) flags |= ChallengeFlags.ScreenLocked;
                    if (_isHighFrequencyMode) flags |= ChallengeFlags.HighFrequencyMode;
                    if (_pendingPairingSecret is not null) flags |= ChallengeFlags.PairingHandshake;
                    var pkt = new ChallengePacket(flags, _challengeSequence);
                    _latestChallenge = pkt;
                    _recentChallenges.Add((pkt, now));
                    PruneRecentChallengesLocked(now);
                    encoded = pkt.Encode();
                }
            }
            if (serverDisabled)
            {
                req.RespondWithProtocolError(GattProtocolError.ReadNotPermitted);
                return;
            }
            if (rejectRead)
            {
                req.RespondWithProtocolError(GattProtocolError.InsufficientAuthorization);
                return;
            }
            req.RespondWithValue(encoded!.AsBuffer());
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
            byte[]? payload = null;
            lock (_gate)
            {
                if (_isEnabled) payload = StatusPayload.Encode(_isScreenLocked, _deviceId);
            }
            if (payload is null)
            {
                req.RespondWithProtocolError(GattProtocolError.ReadNotPermitted);
                return;
            }
            req.RespondWithValue(payload.AsBuffer());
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
            bool enabled;
            lock (_gate) enabled = _isEnabled;
            if (!enabled)
            {
                if (req.Option == GattWriteOption.WriteWithResponse)
                {
                    req.RespondWithProtocolError(GattProtocolError.WriteNotPermitted);
                }
                return;
            }
            var reader = DataReader.FromBuffer(req.Value);
            var bytes = new byte[reader.UnconsumedBufferLength];
            reader.ReadBytes(bytes);

            var clientId = GetSessionDeviceId(args.Session);
            HandleIncomingSignedResponse(bytes, clientId);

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

    private async Task StopAdvertisingAndTimersAsync()
    {
        await _serviceGate.WaitAsync();
        try
        {
            StopAdvertisingAndTimersCore();
        }
        finally
        {
            _serviceGate.Release();
        }
    }

    private void StopAdvertisingAndTimersCore()
    {
        _challengeTimer?.Dispose();
        _challengeTimer = null;
        TeardownServiceProviderLocked();

        bool? connChange;
        lock (_gate)
        {
            _knownSubscribedIds.Clear();
            _consumedSequencesByCentral.Clear();
            _recentChallenges.Clear();
            _awaitingResponseSinceLastChallenge = false;
            _consecutiveTimeouts = 0;
            connChange = SyncConnectionStateLocked();
        }
        if (connChange is bool c) CompanionConnectionChanged?.Invoke(c);
        EmitDiagnostics();
    }

    private void TeardownServiceProviderLocked()
    {
        try
        {
            if (_challengeChar is not null)
            {
                _challengeChar.ReadRequested -= OnChallengeReadRequested;
                _challengeChar.SubscribedClientsChanged -= OnChallengeSubscribedClientsChanged;
            }
            if (_responseChar is not null)
            {
                _responseChar.WriteRequested -= OnResponseWriteRequested;
            }
            if (_statusChar is not null)
            {
                _statusChar.ReadRequested -= OnStatusReadRequested;
            }
            if (_serviceProvider is not null)
            {
                _serviceProvider.AdvertisementStatusChanged -= OnAdvertisementStatusChanged;
                if (_serviceProvider.AdvertisementStatus is GattServiceProviderAdvertisementStatus.Started
                    or GattServiceProviderAdvertisementStatus.StartedWithoutAllAdvertisementData)
                {
                    _serviceProvider.StopAdvertising();
                }
            }
        }
        catch { }

        _challengeChar = null;
        _responseChar = null;
        _statusChar = null;
        _serviceProvider = null;
        _serviceRegistered = false;
        _isAdvertising = false;
    }

    private async Task BroadcastFreshChallengeAsync()
    {
        GattLocalCharacteristic? chChar;
        byte[]? encoded = null;
        bool expiredPairing = false;
        bool shouldEmitDiag = false;
        bool isPairing = false;
        HashSet<string>? targetIds = null;
        bool? connChange = null;

        lock (_gate)
        {
            chChar = _challengeChar;
            var now = DateTimeOffset.UtcNow;

            if (_pendingPairingExpiresAt is DateTimeOffset exp && now > exp)
            {
                _pendingPairingSecret = null;
                _pendingPairingExpiresAt = null;
                expiredPairing = true;
                connChange = SyncConnectionStateLocked();
            }

            isPairing = _pendingPairingSecret is not null;
            targetIds = _authTracker.ChallengeTargetIds(_knownSubscribedIds, isPairing);

            if (!_isEnabled)
            {
                chChar = null;
            }
            else if (chChar is null || targetIds.Count == 0)
            {
                chChar = null;
            }
            else
            {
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
                if (isPairing) flags |= ChallengeFlags.PairingHandshake;

                var packet = new ChallengePacket(flags, _challengeSequence);
                _latestChallenge = packet;
                _lastChallengeSentAt = now;
                _awaitingResponseSinceLastChallenge = true;

                _recentChallenges.Add((packet, now));
                PruneRecentChallengesLocked(now);

                encoded = packet.Encode();
                shouldEmitDiag = _consecutiveTimeouts > 0 || _lastVerifiedResponseAt is null;
            }
        }

        if (connChange is bool c) CompanionConnectionChanged?.Invoke(c);

        if (expiredPairing)
        {
            PairingStateChanged?.Invoke(PairingUiPhase.Failed, "", null, "二维码已过期，请重新生成");
        }

        if (chChar is null || encoded is null) return;

        if (chChar is not null && encoded is not null)
        {
            try
            {
                if (isPairing)
                {
                    await chChar.NotifyValueAsync(encoded.AsBuffer());
                }
                else
                {
                    var buffer = encoded.AsBuffer();
                    foreach (var client in chChar.SubscribedClients.ToList())
                    {
                        var id = GetSessionDeviceId(client.Session);
                        if (targetIds!.Contains(id))
                        {
                            await chChar.NotifyValueAsync(buffer, client);
                        }
                    }
                }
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

    private async Task SendTargetedProbeChallengeAsync(GattSubscribedClient client)
    {
        GattLocalCharacteristic? chChar;
        byte[] encoded;
        lock (_gate)
        {
            chChar = _challengeChar;
            if (chChar is null) return;
            _challengeSequence++;
            var flags = ChallengeFlags.None;
            if (_isScreenLocked) flags |= ChallengeFlags.ScreenLocked;
            if (_isHighFrequencyMode) flags |= ChallengeFlags.HighFrequencyMode;
            if (_pendingPairingSecret is not null) flags |= ChallengeFlags.PairingHandshake;
            var packet = new ChallengePacket(flags, _challengeSequence);
            var now = DateTimeOffset.UtcNow;
            _recentChallenges.Add((packet, now));
            PruneRecentChallengesLocked(now);
            encoded = packet.Encode();
        }
        try
        {
            await chChar.NotifyValueAsync(encoded.AsBuffer(), client);
        }
        catch { }
    }

    private async Task PushLockStatusNotificationAsync()
    {
        GattLocalCharacteristic? stChar;
        byte statusByte;
        HashSet<string> targetIds;
        bool isPairing;
        lock (_gate)
        {
            stChar = _statusChar;
            statusByte = _isScreenLocked ? (byte)0x01 : (byte)0x00;
            isPairing = _pendingPairingSecret is not null;
            targetIds = _authTracker.ChallengeTargetIds(_knownSubscribedIds, isPairing);
            if (stChar is null || targetIds.Count == 0) return;
        }

        try
        {
            var buf = new[] { statusByte }.AsBuffer();
            if (isPairing)
            {
                await stChar.NotifyValueAsync(buf);
            }
            else
            {
                foreach (var client in stChar.SubscribedClients.ToList())
                {
                    if (targetIds.Contains(GetSessionDeviceId(client.Session)))
                    {
                        await stChar.NotifyValueAsync(buf, client);
                    }
                }
            }
        }
        catch { }
    }

    private void HandleIncomingSignedResponse(byte[] data, string clientId)
    {
        var now = DateTimeOffset.UtcNow;
        VerifiedResponse? verified = null;
        byte[]? newlyPairedSecret = null;
        string? newlyPairedPhoneName = null;
        bool? connChange = null;

        lock (_gate)
        {
            _consumedSequencesByCentral.TryGetValue(clientId, out var consumed);
            var validChallenges = _recentChallenges
                .Select(c => c.Packet)
                .Where(p => consumed is null || !consumed.Contains(p.Sequence))
                .ToList();
            bool isPairingActive = _pendingPairingSecret is not null;

            // 1. Check pending QR pairing secret first
            ResponseVerificationFailure? pendingFailure = null;
            if (_pendingPairingSecret is byte[] pendingSecret &&
                _pendingPairingExpiresAt is DateTimeOffset exp &&
                now <= exp)
            {
                var pairCheck = SuoCryptoAuth.VerifyResponseDetailed(data, validChallenges, _deviceId, pendingSecret);
                if (pairCheck.IsSuccess && pairCheck.Verified is VerifiedResponse v)
                {
                    ConsumeChallengeLocked(clientId, v.Sequence);
                    _activeSecret = pendingSecret;
                    _pendingPairingSecret = null;
                    _pendingPairingExpiresAt = null;
                    _authTracker.RecordVerified(clientId, now, _knownSubscribedIds, isNewPairing: true);
                    connChange = SyncConnectionStateLocked();
                    _lastAuthFailure = null;
                    _lastAuthFailureAt = null;
                    _lastCommunicationError = null;
                    _consecutiveTimeouts = 0;
                    _awaitingResponseSinceLastChallenge = false;
                    _rssiFilter.Reset();

                    verified = v;
                    newlyPairedSecret = (byte[])pendingSecret.Clone();
                    newlyPairedPhoneName = string.IsNullOrWhiteSpace(v.PhoneName) ? "手机" : v.PhoneName;
                }
                else if (pairCheck.Failure is ResponseVerificationFailure pf)
                {
                    pendingFailure = pf;
                }
            }

            // 2. Verify against established 32-byte shared secret
            if (verified is null)
            {
                if (_activeSecret is null)
                {
                    if (pendingFailure is ResponseVerificationFailure pf)
                    {
                        _lastCommunicationError = $"配对握手未通过：{pf.TechnicalDescription()}";
                        _lastCommunicationErrorAt = now;
                    }
                    else
                    {
                        return;
                    }
                }
                else
                {
                    var check = SuoCryptoAuth.VerifyResponseDetailed(data, validChallenges, _deviceId, _activeSecret);
                    if (check.IsSuccess && check.Verified is VerifiedResponse v)
                    {
                        ConsumeChallengeLocked(clientId, v.Sequence);
                        _authTracker.RecordVerified(clientId, now, _knownSubscribedIds, isNewPairing: false);
                        connChange = SyncConnectionStateLocked();
                        _lastAuthFailure = null;
                        _lastAuthFailureAt = null;
                        _lastCommunicationError = null;
                        _consecutiveTimeouts = 0;
                        _awaitingResponseSinceLastChallenge = false;
                        verified = v;
                    }
                    else if (check.Failure is ResponseVerificationFailure fail)
                    {
                        bool shouldReport = _authTracker.ShouldReportFailure(
                            fail,
                            clientId,
                            now,
                            _knownSubscribedIds,
                            isPairingActive);
                        connChange = SyncConnectionStateLocked();
                        if (shouldReport)
                        {
                            _lastAuthFailure = fail;
                            _lastAuthFailureAt = now;
                            _lastCommunicationError = fail.TechnicalDescription();
                            _lastCommunicationErrorAt = now;
                        }
                    }
                }
            }
        }

        if (connChange is bool c) CompanionConnectionChanged?.Invoke(c);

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

    private void ConsumeChallengeLocked(string clientId, uint sequence)
    {
        if (!_consumedSequencesByCentral.TryGetValue(clientId, out var set))
        {
            set = new HashSet<uint>();
            _consumedSequencesByCentral[clientId] = set;
        }
        set.Add(sequence);
    }

    private void ProcessVerifiedHeartbeat(VerifiedResponse verified, DateTimeOffset now)
    {
        int intervalMs = 0;
        double? filtered;
        IReadOnlyList<RssiSample> history;
        string phoneLabel = string.IsNullOrWhiteSpace(verified.PhoneName) ? "手机" : verified.PhoneName;
        var motionState = verified.Flags.GetDeviceMotionState();

        lock (_gate)
        {
            if (_lastVerifiedResponseAt is DateTimeOffset prev)
            {
                intervalMs = Math.Clamp((int)(now - prev).TotalMilliseconds, 50, 10_000);
            }
            _lastVerifiedResponseAt = now;
            _lastPhoneMotionState = motionState;

            if (verified.Flags.HasFlag(ResponseFlags.RemoteLockRequested))
            {
                RemoteLockRequested?.Invoke(phoneLabel);
                EmitDiagnostics();
                return;
            }

            filtered = _rssiFilter.Process(verified.Rssi, allowPositiveCloseRange: true, timestamp: now, motionState: motionState);
            history = _rssiFilter.Samples;
        }

        if (filtered is double f)
        {
            AuthenticatedHeartbeat?.Invoke(verified.Rssi, f, history, intervalMs, phoneLabel, motionState, now);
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
                RejectedCentralCount = _rejectedCentralCount,
                IgnoredUnauthorizedCount = _authTracker.IgnoredUnauthorizedCount,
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
                PhoneMotionState = _lastPhoneMotionState,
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
        StopAdvertisingAndTimersCore();
        _serviceGate.Dispose();
        if (_bluetoothRadio is not null)
        {
            _bluetoothRadio.StateChanged -= OnRadioStateChanged;
        }
    }
}
