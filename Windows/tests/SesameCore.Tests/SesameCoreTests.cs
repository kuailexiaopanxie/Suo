using SesameCore;
using Xunit;

namespace SesameCore.Tests;

public sealed class SesameCoreTests
{
    [Fact]
    public void QrPairingPayload_EncodesDecodesAndEnforcesExpiry()
    {
        var secret = SuoCryptoAuth.GenerateSharedSecret();
        var now = DateTimeOffset.FromUnixTimeSeconds(1_750_000_000);
        var payload = new QrPairingPayload(
            macId: "WIN-SESAME-001",
            macName: "ThinkPad X1",
            secret: secret,
            validForSeconds: 180,
            now: now);

        var encoded = payload.EncodeQrString();
        var decoded = QrPairingPayload.Decode(encoded);

        Assert.NotNull(decoded);
        Assert.Equal("WIN-SESAME-001", decoded!.MacId);
        Assert.Equal("ThinkPad X1", decoded.MacName);
        Assert.Equal(secret, decoded.SecretBytes);
        Assert.False(decoded.IsExpired(now.AddSeconds(60)));
        Assert.True(decoded.IsExpired(now.AddSeconds(200)));
    }

    [Fact]
    public void HmacChallengeResponse_SignsVerifiesAndClassifiesFailures()
    {
        var secret = SuoCryptoAuth.GenerateSharedSecret();
        var wrongSecret = SuoCryptoAuth.GenerateSharedSecret();
        const string deviceId = "WIN-DEVICE-1234";
        var challenge = new ChallengePacket(ChallengeFlags.HighFrequencyMode, sequence: 42);

        var encodedChallenge = challenge.Encode();
        Assert.Equal(22, encodedChallenge.Length);
        Assert.Equal(challenge, ChallengePacket.Decode(encodedChallenge));

        var signed = SuoCryptoAuth.SignResponse(
            challenge,
            rssi: -54,
            flags: ResponseFlags.Heartbeat | ResponseFlags.FaceIdUnlockApproved,
            phoneName: "小螃蟹",
            macId: deviceId,
            secret: secret);

        var ok = SuoCryptoAuth.VerifyResponseDetailed(signed, [challenge], deviceId, secret);
        Assert.True(ok.IsSuccess);
        Assert.Equal(-54, ok.Verified!.Rssi);
        Assert.Equal("小螃蟹", ok.Verified.PhoneName);
        Assert.True(ok.Verified.Flags.HasFlag(ResponseFlags.FaceIdUnlockApproved));

        // Tampered RSSI fails HMAC signature
        var tampered = (byte[])signed.Clone();
        tampered[2] = unchecked((byte)(sbyte)-35);
        var tamperedRes = SuoCryptoAuth.VerifyResponseDetailed(tampered, [challenge], deviceId, secret);
        Assert.Equal(ResponseVerificationFailure.InvalidSignature, tamperedRes.Failure);

        // Wrong secret fails HMAC signature
        var wrongSecretRes = SuoCryptoAuth.VerifyResponseDetailed(signed, [challenge], deviceId, wrongSecret);
        Assert.Equal(ResponseVerificationFailure.InvalidSignature, wrongSecretRes.Failure);

        // Replayed / expired challenge fails anti-replay
        var nextChallenge = new ChallengePacket(ChallengeFlags.None, sequence: 43);
        var replayRes = SuoCryptoAuth.VerifyResponseDetailed(signed, [nextChallenge], deviceId, secret);
        Assert.Equal(ResponseVerificationFailure.ChallengeMismatchOrReplayed, replayRes.Failure);

        // Malformed packet
        var malformedRes = SuoCryptoAuth.VerifyResponseDetailed([1, 2, 3], [challenge], deviceId, secret);
        Assert.Equal(ResponseVerificationFailure.MalformedPacket, malformedRes.Failure);
    }

    [Fact]
    public void RssiFilter_RejectsSentinelsSmoothsSpikesAndTracksMeters()
    {
        var filter = new RssiFilter(medianWindowSize: 3, windowMaxAgeSeconds: 2.5);
        var t0 = DateTimeOffset.FromUnixTimeSeconds(10_000);

        Assert.Null(filter.Process(127, timestamp: t0));
        Assert.Null(filter.Process(0, timestamp: t0));
        Assert.Null(filter.Process(-130, timestamp: t0));

        filter.Process(-56, timestamp: t0);
        filter.Process(-55, timestamp: t0.AddSeconds(0.25));
        var afterSpike = filter.Process(-92, timestamp: t0.AddSeconds(0.50));
        Assert.NotNull(afterSpike);
        Assert.True(afterSpike > -60.0);

        filter.Process(-75, timestamp: t0.AddSeconds(0.75));
        var afterWalk = filter.Process(-78, timestamp: t0.AddSeconds(1.00));
        Assert.NotNull(afterWalk);
        Assert.True(afterWalk <= -71.0);

        Assert.InRange(RssiFilter.ReferenceMeters(-50.0, -50.0), 0.35, 0.45);
        Assert.InRange(RssiFilter.ReferenceMeters(-61.0, -50.0), 0.95, 1.05);
        Assert.InRange(RssiFilter.ReferenceMeters(-68.0, -50.0), 2.95, 3.05);
        Assert.InRange(RssiFilter.ReferenceMeters(-76.0, -50.0), 4.95, 5.05);
    }

    [Fact]
    public void PresetsAndRealWorldCalibration_PreserveHysteresis()
    {
        var config = new ProximityConfig { CalibratedNearRssi = -48.0 };
        config.ApplyDistancePreset(DistancePreset.Near);
        Assert.Equal(-59.0, config.LockThresholdRssi);
        Assert.Equal(-51.0, config.UnlockThresholdRssi);

        config.ApplyDistancePreset(DistancePreset.Medium);
        Assert.Equal(-66.0, config.LockThresholdRssi);
        Assert.Equal(-57.0, config.UnlockThresholdRssi);

        config.ApplyDistancePreset(DistancePreset.Far);
        Assert.Equal(-74.0, config.LockThresholdRssi);
        Assert.Equal(-64.0, config.UnlockThresholdRssi);

        config.ApplyRealWorldCalibration(-46.0, -72.0);
        Assert.Equal(DistancePreset.CustomCalibrated, config.DistancePreset);
        Assert.True(config.UnlockThresholdRssi - config.LockThresholdRssi >= 8.0);
    }

    [Fact]
    public void StateMachine_ParallelHidUnknownBluetoothMeetingGuardAndCircuitBreaker()
    {
        var fsm = new ProximityStateMachine(maxUnlockAttempts: 2, unlockRetryIntervalSeconds: 3.0);
        var t0 = DateTimeOffset.FromUnixTimeSeconds(20_000);
        var cfg = new ProximityConfig
        {
            IsMonitoringEnabled = true,
            HasCompanionSecret = true,
            UnlockThresholdRssi = -59,
            LockThresholdRssi = -68,
            LeaveConfirmSeconds = 3.0,
            HidActiveSuppressionSeconds = 1.5,
            UnlockConfirmSeconds = 0.4,
            EnableMeetingProtection = true,
            ClearPasswordOnCircuitBreak = true,
            OnlyUnlockAutoLockedSession = false
        };

        // Unknown BT prevents false lock
        var btAct = fsm.EvaluateTick(t0, -90, t0.AddSeconds(-20), false, 30, false,
            BluetoothHealthReason.PoweredOff, null, true, cfg);
        Assert.Equal(ProximityAction.None, btAct);
        Assert.Equal(ProximityStateKind.UnknownBluetooth, fsm.State.Kind);

        // Meeting protection pauses auto-lock
        var meetAct = fsm.EvaluateTick(t0.AddSeconds(2), -90, t0.AddSeconds(-20), false, 30, false,
            BluetoothHealthReason.None, "TencentMeeting", true, cfg);
        Assert.Equal(ProximityAction.None, meetAct);
        Assert.Equal(ProximityStateKind.PausedActiveMeetingOrFullscreen, fsm.State.Kind);

        // Normal seated -> walking away while typing -> locks immediately once typing stops
        fsm.EvaluateTick(t0.AddSeconds(5), -48, t0.AddSeconds(5), false, 0.2, false,
            BluetoothHealthReason.None, null, false, cfg);
        Assert.Equal(ProximityStateKind.UnlockedNear, fsm.State.Kind);

        for (int s = 6; s <= 9; s++)
        {
            var a = fsm.EvaluateTick(t0.AddSeconds(s), -76, t0.AddSeconds(s), false, 0.2, false,
                BluetoothHealthReason.None, null, false, cfg);
            Assert.Equal(ProximityAction.None, a);
        }

        var lockAct = fsm.EvaluateTick(t0.AddSeconds(10), -76, t0.AddSeconds(10), false, 2.0, false,
            BluetoothHealthReason.None, null, false, cfg);
        Assert.Equal(ProximityAction.LockScreen, lockAct);
        Assert.Equal(ProximityStateKind.LockedAway, fsm.State.Kind);

        // Return to desk -> 2 failed unlock attempts -> triggers password wipe
        fsm.EvaluateTick(t0.AddSeconds(11), -48, t0.AddSeconds(11), true, 10, false,
            BluetoothHealthReason.None, null, false, cfg);
        Assert.Equal(ProximityAction.WakeAndUnlock,
            fsm.EvaluateTick(t0.AddSeconds(11.6), -48, t0.AddSeconds(11.6), true, 10, false,
                BluetoothHealthReason.None, null, false, cfg));
        Assert.Equal(ProximityAction.WakeAndUnlock,
            fsm.EvaluateTick(t0.AddSeconds(15.0), -48, t0.AddSeconds(15.0), true, 10, false,
                BluetoothHealthReason.None, null, false, cfg));
        Assert.Equal(ProximityAction.ClearStoredPasswordDueToFailures,
            fsm.EvaluateTick(t0.AddSeconds(18.5), -48, t0.AddSeconds(18.5), true, 10, false,
                BluetoothHealthReason.None, null, false, cfg));
        Assert.Equal(ProximityStateKind.CircuitBroken, fsm.State.Kind);
    }

    [Fact]
    public void UpdateManifest_ComparesVersionsAndValidatesTrustedHttpsAndSha256()
    {
        Assert.True(SemanticVersion.TryParse("v1.0.1", out var v101));
        Assert.True(SemanticVersion.TryParse("1.0.0+deadbeef", out var v100));
        Assert.True(SemanticVersion.TryParse("1.0.1-beta.1", out var v101Beta));
        Assert.True(v101 > v100);
        Assert.True(v101 > v101Beta);

        const string json = """
        {
          "version": "1.0.2",
          "tag": "v1.0.2",
          "notes": "支持一键自动更新",
          "windows_x64": {
            "url": "https://github.com/kuailexiaopanxie/Suo/releases/download/v1.0.2/OpenSesame-Windows-x64.zip",
            "sha256": "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
          },
          "windows_x64_installer": {
            "url": "https://github.com/kuailexiaopanxie/Suo/releases/download/v1.0.2/OpenSesame-Setup-x64.exe",
            "sha256": "fedcba9876543210fedcba9876543210fedcba9876543210fedcba9876543210"
          }
        }
        """;
        var manifest = System.Text.Json.JsonSerializer.Deserialize<AppUpdateManifest>(json);
        Assert.NotNull(manifest);
        Assert.True(manifest!.IsNewerThan("1.0.1"));
        Assert.False(manifest.IsNewerThan("1.0.2"));
        Assert.True(manifest.WindowsX64!.IsTrustedAndValid);
        Assert.True(manifest.WindowsX64Installer!.IsTrustedAndValid);
        Assert.False(AppUpdateConstants.IsTrustedDownloadUrl("http://github.com/fake.zip"));
        Assert.False(AppUpdateConstants.IsTrustedDownloadUrl("https://evil.com/fake.zip"));
    }

    [Fact]
    public void CentralAuthorizationTracker_IsolatesRevokedPhoneAndPreservesDisconnectLock()
    {
        var tracker = new CentralAuthorizationTracker();
        var t0 = DateTimeOffset.FromUnixTimeSeconds(50_000);
        const string oldPhone = "BLE-OLD-IPHONE";
        const string newPhone = "BLE-NEW-XIAOMI";
        var both = new HashSet<string>(StringComparer.OrdinalIgnoreCase) { oldPhone, newPhone };

        tracker.RecordVerified(newPhone, t0, both, isNewPairing: true);
        Assert.Equal([newPhone], tracker.ChallengeTargetIds(both, isPairingActive: false).ToArray());
        Assert.True(tracker.ShouldRejectUnauthorizedRead(oldPhone, isPairingActive: false));
        Assert.False(tracker.ShouldReportFailure(
            ResponseVerificationFailure.InvalidSignature, oldPhone, t0.AddSeconds(1), both, isPairingActive: false));
        Assert.Equal(1, tracker.IgnoredUnauthorizedCount);

        var onlyOld = new HashSet<string>(StringComparer.OrdinalIgnoreCase) { oldPhone };
        Assert.False(tracker.IsEffectivelyConnected(onlyOld, isPairingActive: false));
        Assert.False(tracker.ShouldReportFailure(
            ResponseVerificationFailure.InvalidSignature, oldPhone, t0.AddSeconds(30), onlyOld, isPairingActive: false));

        tracker.ResetForPairingOrRetry();
        Assert.True(tracker.IsEffectivelyConnected(onlyOld, isPairingActive: true));

        tracker.ResetForSecretChange();
        Assert.True(tracker.ShouldReportFailure(
            ResponseVerificationFailure.InvalidSignature, newPhone, t0.AddSeconds(40),
            new HashSet<string>(StringComparer.OrdinalIgnoreCase) { newPhone }, isPairingActive: false));

        var encodedStatus = StatusPayload.Encode(isScreenLocked: true, deviceId: "WIN-UUID-7788");
        var parsedFull = StatusPayload.Decode(encodedStatus);
        Assert.NotNull(parsedFull);
        Assert.True(parsedFull!.Value.IsScreenLocked);
        Assert.Equal("WIN-UUID-7788", parsedFull.Value.DeviceId);

        var parsedLegacy = StatusPayload.Decode([0x00]);
        Assert.NotNull(parsedLegacy);
        Assert.False(parsedLegacy!.Value.IsScreenLocked);
        Assert.Null(parsedLegacy.Value.DeviceId);
    }

    [Fact]
    public void RssiFilter_SeatedCadenceRejectsSingleDipAndStillTracksWalkingFast()
    {
        var filter = new RssiFilter();
        var t0 = DateTimeOffset.FromUnixTimeSeconds(80_000);

        filter.Process(-46, timestamp: t0);
        filter.Process(-47, timestamp: t0.AddSeconds(2.3));
        var duringDip = filter.Process(-64, timestamp: t0.AddSeconds(4.7));
        Assert.Equal(3, filter.ActiveWindowCount);
        Assert.NotNull(duringDip);
        Assert.True(duringDip > -49.0);
        Assert.True(RssiFilter.ReferenceMeters(duringDip!.Value, -46.0) < 0.6);

        var recovered = filter.Process(-45, timestamp: t0.AddSeconds(7.0));
        Assert.True(recovered > -49.0);

        filter.Process(-65, timestamp: t0.AddSeconds(7.75));
        filter.Process(-72, timestamp: t0.AddSeconds(8.50));
        var walked = filter.Process(-76, timestamp: t0.AddSeconds(9.25));
        Assert.True(walked <= -68.0);
    }

    [Fact]
    public void ImuMotionFusionAndTwoPointDistanceFit_DampStationaryShadowAndRespondFastWhenMoving()
    {
        Assert.Equal(DeviceMotionState.Unknown, ResponseFlags.Heartbeat.GetDeviceMotionState());
        Assert.Equal(DeviceMotionState.Stationary, (ResponseFlags.Heartbeat | ResponseFlags.MotionKnown | ResponseFlags.DeviceStationary).GetDeviceMotionState());
        Assert.Equal(DeviceMotionState.Moving, (ResponseFlags.Heartbeat | ResponseFlags.MotionKnown).GetDeviceMotionState());

        var filter = new RssiFilter();
        var t0 = DateTimeOffset.FromUnixTimeSeconds(90_000);
        filter.Process(-46, timestamp: t0, motionState: DeviceMotionState.Stationary);
        filter.Process(-46, timestamp: t0.AddSeconds(2.2), motionState: DeviceMotionState.Stationary);
        filter.Process(-62, timestamp: t0.AddSeconds(4.4), motionState: DeviceMotionState.Stationary);
        var stillAfterShadow = filter.Process(-64, timestamp: t0.AddSeconds(6.6), motionState: DeviceMotionState.Stationary);
        Assert.True(stillAfterShadow > -49.0);

        filter.Process(-64, timestamp: t0.AddSeconds(7.35), motionState: DeviceMotionState.Moving);
        filter.Process(-72, timestamp: t0.AddSeconds(8.10), motionState: DeviceMotionState.Moving);
        var walkedMoving = filter.Process(-76, timestamp: t0.AddSeconds(8.85), motionState: DeviceMotionState.Moving);
        Assert.True(walkedMoving <= -70.0);

        Assert.InRange(RssiFilter.ReferenceMeters(-74.0, -44.0, -74.0), 2.95, 3.05);
        Assert.InRange(RssiFilter.ReferenceMeters(-64.0, -52.0, -64.0), 2.95, 3.05);
    }
}
