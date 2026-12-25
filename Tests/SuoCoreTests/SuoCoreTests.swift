import Foundation
import Testing
@testable import SuoCore

@Suite("Open Sesame (SuoCore) Dual-End Protocol & FSM Tests")
struct SuoCoreTests {

    @Test("QR Pairing Payload encodes, decodes, and enforces expiration")
    func qrPairingPayloadCodecAndExpiry() {
        let secret = SuoCryptoAuth.generateSharedSecret()
        let now = Date(timeIntervalSince1970: 1_750_000_000)
        let payload = QRPairingPayload(
            macId: "MAC-SESAME-001",
            macName: "Test MacBook Pro",
            secret: secret,
            validForSeconds: 180,
            now: now
        )
        let encoded = payload.encodeQRString()
        #expect(encoded != nil)

        let decoded = QRPairingPayload.decode(from: encoded!)
        #expect(decoded == payload)
        #expect(decoded?.secretData == secret)
        #expect(decoded?.isExpired(now: now.addingTimeInterval(60)) == false)
        #expect(decoded?.isExpired(now: now.addingTimeInterval(200)) == true)
    }

    @Test("HMAC-SHA256 Challenge-Response signs, verifies, and rejects replay/tampering")
    func hmacChallengeResponseAntiReplayAndTamperProtection() {
        let secret = SuoCryptoAuth.generateSharedSecret()
        let macID = "MAC-1234"
        let challenge = ChallengePacket(flags: [.highFrequencyMode], sequence: 42)
        let encodedChallenge = challenge.encode()
        #expect(encodedChallenge.count == 22)
        #expect(ChallengePacket.decode(encodedChallenge) == challenge)

        let signedPacket = SuoCryptoAuth.signResponse(
            challenge: challenge,
            rssi: -54,
            flags: [.heartbeat, .faceIDUnlockApproved],
            phoneName: "小螃蟹",
            macID: macID,
            secret: secret
        )

        let verified = SuoCryptoAuth.verifyResponse(
            signedPacket,
            validChallenges: [challenge],
            macID: macID,
            secret: secret
        )
        #expect(verified?.rssi == -54)
        #expect(verified?.phoneName == "小螃蟹")
        #expect(verified?.flags.contains(.faceIDUnlockApproved) == true)

        var tampered = signedPacket
        tampered[2] = UInt8(bitPattern: Int8(-35))
        #expect(SuoCryptoAuth.verifyResponse(tampered, validChallenges: [challenge], macID: macID, secret: secret) == nil)

        let nextChallenge = ChallengePacket(flags: [], sequence: 43)
        #expect(SuoCryptoAuth.verifyResponse(signedPacket, validChallenges: [nextChallenge], macID: macID, secret: secret) == nil)

        // Detailed failure diagnostics distinguish wrong secret vs replayed/expired challenge vs malformed packet
        let wrongSecret = SuoCryptoAuth.generateSharedSecret()
        #expect(SuoCryptoAuth.verifyResponseDetailed(signedPacket, validChallenges: [challenge], macID: macID, secret: wrongSecret) == .failed(.invalidSignature))
        #expect(SuoCryptoAuth.verifyResponseDetailed(signedPacket, validChallenges: [nextChallenge], macID: macID, secret: secret) == .failed(.challengeMismatchOrReplayed))
        #expect(SuoCryptoAuth.verifyResponseDetailed(Data([1, 2, 3]), validChallenges: [challenge], macID: macID, secret: secret) == .failed(.malformedPacket))
    }

    @Test("RSSI filter rejects invalid sentinels, blocks single spikes, and responds rapidly to walking")
    func rssiFilterRejectsSentinelsAndSmoothsSpikes() {
        let filter = RSSIFilter()
        let t0 = Date(timeIntervalSince1970: 10_000)

        #expect(filter.process(rawRSSI: 127, timestamp: t0) == nil)
        #expect(filter.process(rawRSSI: 0, timestamp: t0) == nil)
        #expect(filter.process(rawRSSI: -130, timestamp: t0) == nil)

        _ = filter.process(rawRSSI: -56, timestamp: t0)
        _ = filter.process(rawRSSI: -55, timestamp: t0.addingTimeInterval(0.25))
        let afterSpike = filter.process(rawRSSI: -92, timestamp: t0.addingTimeInterval(0.50))!
        #expect(afterSpike > -60.0)

        _ = filter.process(rawRSSI: -75, timestamp: t0.addingTimeInterval(0.75))
        let afterWalk = filter.process(rawRSSI: -78, timestamp: t0.addingTimeInterval(1.00))!
        #expect(afterWalk <= -71.0)
    }

    @Test("Three-tier distance presets and two-step real-world calibration preserve 8-10 dB hysteresis")
    func threeTierPresetsAndRealWorldCalibration() {
        var config = ProximityConfig(calibratedNearRSSI: -48.0)
        config.applyDistancePreset(.near)
        #expect(config.lockThresholdRSSI == -59.0)
        #expect(config.unlockThresholdRSSI == -51.0)

        config.applyDistancePreset(.medium)
        #expect(config.lockThresholdRSSI == -66.0)
        #expect(config.unlockThresholdRSSI == -57.0)

        config.applyDistancePreset(.far)
        #expect(config.lockThresholdRSSI == -74.0)
        #expect(config.unlockThresholdRSSI == -64.0)

        config.applyRealWorldCalibration(nearRSSI: -46.0, farRSSI: -72.0)
        #expect(config.distancePreset == .customCalibrated)
        #expect(config.unlockThresholdRSSI - config.lockThresholdRSSI >= 8.0)
    }

    @Test("Parallel HID check avoids serial delay while still blocking lock during active typing")
    func parallelHIDCheckPreventsFalseLockWithoutSerialDelay() {
        let fsm = ProximityStateMachine()
        let t0 = Date(timeIntervalSince1970: 1_000)
        let config = ProximityConfig(
            isMonitoringEnabled: true,
            hasCompanionSecret: true,
            unlockThresholdRSSI: -59,
            lockThresholdRSSI: -68,
            leaveConfirmSeconds: 3.0,
            hidActiveSuppressionSeconds: 1.5
        )

        #expect(fsm.evaluateTick(
            now: t0, filteredRSSI: -48, lastPacketAt: t0,
            isScreenLocked: false, hidIdleSeconds: 0.2, isClamshellClosed: false, config: config
        ) == nil)
        #expect(fsm.state == .unlockedNear)

        for sec in 1...4 {
            let now = t0.addingTimeInterval(TimeInterval(sec))
            let act = fsm.evaluateTick(
                now: now, filteredRSSI: -75, lastPacketAt: now,
                isScreenLocked: false, hidIdleSeconds: 0.3, isClamshellClosed: false, config: config
            )
            #expect(act == nil)
        }

        let lockAct = fsm.evaluateTick(
            now: t0.addingTimeInterval(5.0), filteredRSSI: -75, lastPacketAt: t0.addingTimeInterval(5.0),
            isScreenLocked: false, hidIdleSeconds: 2.0, isClamshellClosed: false, config: config
        )
        #expect(lockAct == .lockScreen)
        #expect(fsm.state == .lockedAway)
    }

    @Test("UNKNOWN Bluetooth state and active video meeting pause prevent false auto-locks")
    func unknownBluetoothAndMeetingProtection() {
        let fsm = ProximityStateMachine()
        let t0 = Date(timeIntervalSince1970: 2_000)
        let config = ProximityConfig(
            isMonitoringEnabled: true,
            hasCompanionSecret: true,
            enableMeetingProtection: true
        )

        let btAct = fsm.evaluateTick(
            now: t0, filteredRSSI: -90, lastPacketAt: t0.addingTimeInterval(-30),
            isScreenLocked: false, hidIdleSeconds: 60.0, isClamshellClosed: false,
            bluetoothHealthIssue: .poweredOff, config: config
        )
        #expect(btAct == nil)
        #expect(fsm.state == .unknown(.poweredOff))

        let meetAct = fsm.evaluateTick(
            now: t0.addingTimeInterval(10), filteredRSSI: -90, lastPacketAt: t0.addingTimeInterval(-30),
            isScreenLocked: false, hidIdleSeconds: 60.0, isClamshellClosed: false,
            bluetoothHealthIssue: nil, activeMeetingApp: "zoom.us", config: config
        )
        #expect(meetAct == nil)
        #expect(fsm.state == .paused(.activeMeetingOrVideo(appName: "zoom.us")))
    }

    @Test("Circuit breaker wipes password after 2 failed unlock attempts")
    func circuitBreakerWipesPasswordAfterTwoFailures() {
        let fsm = ProximityStateMachine(maxUnlockAttempts: 2, unlockRetryIntervalSeconds: 3.0)
        let t0 = Date(timeIntervalSince1970: 3_000)
        let config = ProximityConfig(
            isMonitoringEnabled: true,
            hasCompanionSecret: true,
            unlockThresholdRSSI: -59,
            lockThresholdRSSI: -68,
            unlockConfirmSeconds: 0.4,
            clearPasswordOnCircuitBreak: true,
            onlyUnlockAutoLockedSession: false
        )

        _ = fsm.evaluateTick(
            now: t0, filteredRSSI: -80, lastPacketAt: t0,
            isScreenLocked: true, hidIdleSeconds: 10.0, isClamshellClosed: false, config: config
        )
        #expect(fsm.state == .lockedAway)

        _ = fsm.evaluateTick(now: t0.addingTimeInterval(1.0), filteredRSSI: -50, lastPacketAt: t0.addingTimeInterval(1.0), isScreenLocked: true, hidIdleSeconds: 10, isClamshellClosed: false, config: config)
        #expect(fsm.evaluateTick(now: t0.addingTimeInterval(1.5), filteredRSSI: -50, lastPacketAt: t0.addingTimeInterval(1.5), isScreenLocked: true, hidIdleSeconds: 10, isClamshellClosed: false, config: config) == .wakeAndUnlock)
        #expect(fsm.evaluateTick(now: t0.addingTimeInterval(4.7), filteredRSSI: -50, lastPacketAt: t0.addingTimeInterval(4.7), isScreenLocked: true, hidIdleSeconds: 10, isClamshellClosed: false, config: config) == .wakeAndUnlock)
        #expect(fsm.evaluateTick(now: t0.addingTimeInterval(8.0), filteredRSSI: -50, lastPacketAt: t0.addingTimeInterval(8.0), isScreenLocked: true, hidIdleSeconds: 10, isClamshellClosed: false, config: config) == .clearStoredPasswordDueToFailures)
    }

    @Test("KeyCodeMapper maps complex passwords accurately")
    func keyCodeMapperCoversComplexPasswordCharacters() {
        let specs = KeyCodeMapper.mapPassword("Ab9!@_~ ")
        #expect(specs.count == 8)
        #expect(specs[0] == .virtualKey(code: 0x00, shift: true))
        #expect(specs[3] == .virtualKey(code: 0x12, shift: true))
        #expect(specs[6] == .virtualKey(code: 0x32, shift: true))
        #expect(specs[7] == .virtualKey(code: 0x31, shift: false))
    }

    @Test("Reference meter mapping and signal trend summary reflect calibrated anchor and volatility")
    func referenceMetersAndSignalTrendDiagnostics() {
        let anchor = -50.0
        #expect(abs(RSSIFilter.referenceMeters(forRSSI: -50.0, nearAnchor: anchor) - 0.4) < 0.05)
        #expect(abs(RSSIFilter.referenceMeters(forRSSI: -61.0, nearAnchor: anchor) - 1.0) < 0.05)
        #expect(abs(RSSIFilter.referenceMeters(forRSSI: -68.0, nearAnchor: anchor) - 3.0) < 0.05)
        #expect(abs(RSSIFilter.referenceMeters(forRSSI: -76.0, nearAnchor: anchor) - 5.0) < 0.05)

        let filter = RSSIFilter(medianWindowSize: 3, windowMaxAgeSeconds: 2.5)
        let t0 = Date(timeIntervalSince1970: 5_000)
        _ = filter.process(rawRSSI: -52, timestamp: t0)
        _ = filter.process(rawRSSI: -68, timestamp: t0.addingTimeInterval(0.4))
        _ = filter.process(rawRSSI: -51, timestamp: t0.addingTimeInterval(0.8))
        #expect(filter.windowCapacity == 3)
        #expect(filter.activeWindowCount == 3)
        #expect((filter.recentSpreadDB ?? 0) >= 12.0)

        let unstableText = RSSIFilter.describeSignalTrend(
            samples: filter.samples,
            currentRSSI: filter.currentFilteredRSSI,
            lockThreshold: -68,
            unlockThreshold: -59
        )
        #expect(unstableText == "信号不稳定，正在观察")
    }

    @Test("Update manifest decodes and semantic version comparison enforces trusted HTTPS + SHA-256")
    func updateManifestAndSemanticVersion() throws {
        #expect(SemanticVersion(parsing: "v1.0.1")! > SemanticVersion(parsing: "1.0.0")!)
        #expect(SemanticVersion(parsing: "1.2.0")! > SemanticVersion(parsing: "1.1.9")!)
        #expect(SemanticVersion(parsing: "1.0.1")! > SemanticVersion(parsing: "1.0.1-beta.1")!)
        #expect(SemanticVersion(parsing: "1.0.0+abc123") == SemanticVersion(parsing: "1.0.0"))

        let json = """
        {
          "version": "1.0.2",
          "tag": "v1.0.2",
          "notes": "修复若干问题",
          "macos_arm64": {
            "url": "https://github.com/kuailexiaopanxie/Suo/releases/download/v1.0.2/OpenSesame-macOS-arm64.zip",
            "sha256": "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
          }
        }
        """
        let manifest = try JSONDecoder().decode(AppUpdateManifest.self, from: Data(json.utf8))
        #expect(manifest.isNewerThan(currentVersion: "1.0.1"))
        #expect(!manifest.isNewerThan(currentVersion: "1.0.2"))
        #expect(manifest.macosArm64?.isTrustedAndValid == true)
        #expect(!AppUpdateConstants.isTrustedDownloadURL("http://github.com/evil.zip"))
        #expect(!AppUpdateConstants.isTrustedDownloadURL("https://evil.example.com/a.zip"))
    }

    @Test("CentralAuthorizationTracker isolates stale paired phone and preserves auto-lock on master disconnect")
    func centralAuthorizationTrackerIsolatesStalePhone() {
        var tracker = CentralAuthorizationTracker<String>()
        let t0 = Date(timeIntervalSince1970: 50_000)
        let oldIPhone = "CENTRAL-OLD-IPHONE"
        let newXiaomi = "CENTRAL-NEW-XIAOMI"

        // Both phones are subscribed when user finishes QR pairing on Xiaomi
        let both: Set<String> = [oldIPhone, newXiaomi]
        tracker.recordVerified(centralID: newXiaomi, now: t0, subscribedIDs: both, isNewPairing: true)

        // Only Xiaomi receives periodic challenges; old iPhone is immediately isolated
        #expect(tracker.challengeTargetIDs(subscribedIDs: both, isPairingActive: false) == [newXiaomi])
        #expect(tracker.shouldRejectUnauthorizedRead(from: oldIPhone, isPairingActive: false) == true)
        #expect(tracker.shouldRejectUnauthorizedRead(from: newXiaomi, isPairingActive: false) == false)

        // Old iPhone replies with revoked secret -> MUST NOT poison active verification status
        let shouldReportOldFail = tracker.shouldReportFailure(
            .invalidSignature,
            from: oldIPhone,
            now: t0.addingTimeInterval(1.0),
            subscribedIDs: both,
            isPairingActive: false
        )
        #expect(shouldReportOldFail == false)
        #expect(tracker.ignoredUnauthorizedCount == 1)

        // Xiaomi walks away and unsubscribes while old iPhone stays on desk -> effectively disconnected so Mac locks!
        let onlyOld: Set<String> = [oldIPhone]
        #expect(tracker.isEffectivelyConnected(subscribedIDs: onlyOld, isPairingActive: false) == false)

        // Even 30s later, old iPhone's invalid signature remains isolated
        let lateOldFail = tracker.shouldReportFailure(
            .invalidSignature,
            from: oldIPhone,
            now: t0.addingTimeInterval(30.0),
            subscribedIDs: onlyOld,
            isPairingActive: false
        )
        #expect(lateOldFail == false)

        // If user starts fresh QR pairing on Mac, old iPhone is allowed to re-pair again
        tracker.resetForPairingOrRetry()
        #expect(tracker.challengeTargetIDs(subscribedIDs: onlyOld, isPairingActive: true) == onlyOld)
        #expect(tracker.shouldRejectUnauthorizedRead(from: oldIPhone, isPairingActive: true) == false)

        // Single-phone genuine mismatch (when no authorized central exists) IS still reported truthfully
        tracker.resetForSecretChange()
        let genuineFail = tracker.shouldReportFailure(
            .invalidSignature,
            from: newXiaomi,
            now: t0.addingTimeInterval(40.0),
            subscribedIDs: [newXiaomi],
            isPairingActive: false
        )
        #expect(genuineFail == true)
    }

    @Test("StatusPayload encodes computer identity while staying backward-compatible with legacy 1-byte lock state")
    func statusPayloadRoundTripAndLegacyCompat() {
        let full = StatusPayload.encode(isScreenLocked: true, macID: "MAC-UUID-9988")
        let decodedFull = StatusPayload.decode(full)
        #expect(decodedFull?.isScreenLocked == true)
        #expect(decodedFull?.macID == "MAC-UUID-9988")

        let legacy = StatusPayload.decode(Data([0x00]))
        #expect(legacy?.isScreenLocked == false)
        #expect(legacy?.macID == nil)
    }

    @Test("Seated 2.3s cadence rejects single multipath glitch without slowing 0.75s walking detection")
    func seatedCadenceSpikeRejectionAndFastWalkingTracking() {
        let filter = RSSIFilter()
        let t0 = Date(timeIntervalSince1970: 80_000)

        // Seated at desk (~2.3s heartbeat): single -18 dB multipath dip must NOT jump displayed distance
        _ = filter.process(rawRSSI: -46, timestamp: t0)
        _ = filter.process(rawRSSI: -47, timestamp: t0.addingTimeInterval(2.3))
        let duringDip = filter.process(rawRSSI: -64, timestamp: t0.addingTimeInterval(4.7))!
        #expect(filter.activeWindowCount == 3)
        #expect(duringDip > -49.0)
        #expect(RSSIFilter.referenceMeters(forRSSI: duringDip, nearAnchor: -46.0) < 0.6)

        let recovered = filter.process(rawRSSI: -45, timestamp: t0.addingTimeInterval(7.0))!
        #expect(recovered > -49.0)

        // Walking away (0.75s high-frequency cadence): genuine sustained drop still tracks rapidly
        _ = filter.process(rawRSSI: -65, timestamp: t0.addingTimeInterval(7.75))
        _ = filter.process(rawRSSI: -72, timestamp: t0.addingTimeInterval(8.50))
        let walked = filter.process(rawRSSI: -76, timestamp: t0.addingTimeInterval(9.25))!
        #expect(walked <= -68.0)
    }

    @Test("Multi-channel upper-envelope burst rejects deep fades and IMU motion fusion separates stationary vs moving")
    func multiChannelBurstAndImuMotionFusion() {
        // 1. Asymmetric upper-envelope burst aggregation: rejects 1-2 deep multipath nulls & 1 freak high spike
        #expect(RSSIFilter.aggregateBurst([-64, -47, -46, -45]) == -46)
        #expect(RSSIFilter.aggregateBurst([-68, -62, -46, -45]) == -46)
        #expect(RSSIFilter.aggregateBurst([-75, -73, -72, -70]) == -72)
        #expect(RSSIFilter.aggregateBurst([-73, -72, -71, -35]) == -71)
        #expect(RSSIFilter.aggregateBurst([-64, -47, -46]) == -46)

        // 2. ResponseFlags IMU motion decoding (100% backward compatible when bit 4 is 0)
        #expect(ResponseFlags.heartbeat.deviceMotionState == .unknown)
        #expect(ResponseFlags([.heartbeat, .motionKnown, .deviceStationary]).deviceMotionState == .stationary)
        #expect(ResponseFlags([.heartbeat, .motionKnown]).deviceMotionState == .moving)

        // 3. IMU stationary mode heavily damps even multi-packet hand shadowing, while moving mode responds immediately
        let filter = RSSIFilter()
        let t0 = Date(timeIntervalSince1970: 90_000)
        _ = filter.process(rawRSSI: -46, motionState: .stationary, timestamp: t0)
        _ = filter.process(rawRSSI: -46, motionState: .stationary, timestamp: t0.addingTimeInterval(2.2))
        _ = filter.process(rawRSSI: -62, motionState: .stationary, timestamp: t0.addingTimeInterval(4.4))
        let stillAfterShadow = filter.process(rawRSSI: -64, motionState: .stationary, timestamp: t0.addingTimeInterval(6.6))!
        #expect(stillAfterShadow > -49.0)

        // User picks up phone and walks away (motionState == .moving) -> fast flush & tracking
        _ = filter.process(rawRSSI: -64, motionState: .moving, timestamp: t0.addingTimeInterval(7.35))
        _ = filter.process(rawRSSI: -72, motionState: .moving, timestamp: t0.addingTimeInterval(8.10))
        let walkedMoving = filter.process(rawRSSI: -76, motionState: .moving, timestamp: t0.addingTimeInterval(8.85))!
        #expect(walkedMoving <= -70.0)

        // 4. Two-point calibrated room path-loss slope scales distance accurately
        #expect(abs(RSSIFilter.referenceMeters(forRSSI: -74.0, nearAnchor: -44.0, farAnchor: -74.0) - 3.0) < 0.05)
        #expect(abs(RSSIFilter.referenceMeters(forRSSI: -64.0, nearAnchor: -52.0, farAnchor: -64.0) - 3.0) < 0.05)
    }
}
