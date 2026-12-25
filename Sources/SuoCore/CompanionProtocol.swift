import CryptoKit
import Foundation
import Security

/// Shared BLE GATT UUIDs and HMAC-SHA256 Challenge-Response protocol used by both macOS (`Suo`) and iOS (`SuoCompanion`).
public enum SuoGATTConstants {
    public static let serviceUUIDString = "53554F4B-0001-4000-8000-00805F9B34FB"
    public static let challengeCharUUIDString = "53554F4B-0002-4000-8000-00805F9B34FB"
    public static let responseCharUUIDString = "53554F4B-0003-4000-8000-00805F9B34FB"
    public static let statusCharUUIDString = "53554F4B-0004-4000-8000-00805F9B34FB"
    public static let protocolVersion: UInt8 = 1
}

/// Ephemeral QR code payload displayed on MacBook and scanned by iPhone Companion App to establish a 32-byte shared secret.
/// The secret transfers optically (Mac screen -> iPhone camera) and is never sent over unencrypted BLE.
public struct QRPairingPayload: Codable, Equatable {
    public let v: Int
    public let macId: String
    public let macName: String
    public let serviceUUID: String
    public let secretBase64: String
    public let expiresAt: TimeInterval

    public init(
        macId: String,
        macName: String,
        secret: Data,
        serviceUUID: String = SuoGATTConstants.serviceUUIDString,
        validForSeconds: TimeInterval = 180,
        now: Date = Date()
    ) {
        self.v = Int(SuoGATTConstants.protocolVersion)
        self.macId = macId
        self.macName = macName
        self.serviceUUID = serviceUUID
        self.secretBase64 = secret.base64EncodedString()
        self.expiresAt = now.addingTimeInterval(validForSeconds).timeIntervalSince1970
    }

    public var secretData: Data? {
        Data(base64Encoded: secretBase64)
    }

    public func isExpired(now: Date = Date()) -> Bool {
        now.timeIntervalSince1970 > expiresAt
    }

    public func encodeQRString() -> String? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(self) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    public static func decode(from qrString: String) -> QRPairingPayload? {
        guard let data = qrString.data(using: .utf8) else { return nil }
        guard let payload = try? JSONDecoder().decode(QRPairingPayload.self, from: data) else { return nil }
        guard payload.v == Int(SuoGATTConstants.protocolVersion),
              let secret = payload.secretData,
              secret.count == 32 else {
            return nil
        }
        return payload
    }
}

public struct ChallengeFlags: OptionSet, Equatable {
    public let rawValue: UInt8
    public init(rawValue: UInt8) { self.rawValue = rawValue }

    public static let macScreenLocked = ChallengeFlags(rawValue: 1 << 0)
    public static let highFrequencyMode = ChallengeFlags(rawValue: 1 << 1)
    public static let pairingHandshake = ChallengeFlags(rawValue: 1 << 2)
}

/// 22-byte binary challenge pushed by Mac (`CBPeripheralManager`) over BLE Notify (fits in a single minimum-MTU BLE packet).
public struct ChallengePacket: Equatable {
    public static let byteLength = 22

    public let version: UInt8
    public let flags: ChallengeFlags
    public let sequence: UInt32
    public let nonce: Data // 16 random bytes

    public init(
        flags: ChallengeFlags = [],
        sequence: UInt32,
        nonce: Data = SuoCryptoAuth.randomBytes(count: 16)
    ) {
        self.version = SuoGATTConstants.protocolVersion
        self.flags = flags
        self.sequence = sequence
        self.nonce = nonce.count == 16 ? nonce : SuoCryptoAuth.randomBytes(count: 16)
    }

    public func encode() -> Data {
        var out = Data(capacity: Self.byteLength)
        out.append(version)
        out.append(flags.rawValue)
        var seqBE = sequence.bigEndian
        out.append(Data(bytes: &seqBE, count: 4))
        out.append(nonce)
        return out
    }

    public static func decode(_ data: Data) -> ChallengePacket? {
        guard data.count == Self.byteLength else { return nil }
        let bytes = [UInt8](data)
        guard bytes[0] == SuoGATTConstants.protocolVersion else { return nil }
        let flags = ChallengeFlags(rawValue: bytes[1])
        let seq = (UInt32(bytes[2]) << 24)
            | (UInt32(bytes[3]) << 16)
            | (UInt32(bytes[4]) << 8)
            | UInt32(bytes[5])
        let nonce = Data(bytes[6..<22])
        return ChallengePacket(flags: flags, sequence: seq, nonce: nonce)
    }
}

public enum DeviceMotionState: Equatable, Sendable {
    case unknown
    case stationary
    case moving
}

public struct ResponseFlags: OptionSet, Equatable {
    public let rawValue: UInt8
    public init(rawValue: UInt8) { self.rawValue = rawValue }

    public static let heartbeat = ResponseFlags(rawValue: 1 << 0)
    public static let faceIDUnlockApproved = ResponseFlags(rawValue: 1 << 1)
    public static let remoteLockRequested = ResponseFlags(rawValue: 1 << 2)
    public static let pairingConfirm = ResponseFlags(rawValue: 1 << 3)
    public static let motionKnown = ResponseFlags(rawValue: 1 << 4)
    public static let deviceStationary = ResponseFlags(rawValue: 1 << 5)

    public var deviceMotionState: DeviceMotionState {
        guard contains(.motionKnown) else { return .unknown }
        return contains(.deviceStationary) ? .stationary : .moving
    }
}

public struct VerifiedResponse: Equatable {
    public let flags: ResponseFlags
    public let rssi: Int
    public let sequence: UInt32
    public let nonce: Data
    public let phoneName: String

    public init(flags: ResponseFlags, rssi: Int, sequence: UInt32, nonce: Data, phoneName: String) {
        self.flags = flags
        self.rssi = rssi
        self.sequence = sequence
        self.nonce = nonce
        self.phoneName = phoneName
    }
}

public enum ResponseVerificationFailure: Equatable, Sendable {
    case malformedPacket
    case unsupportedVersion
    case invalidSignature
    case challengeMismatchOrReplayed

    public var technicalDescription: String {
        switch self {
        case .malformedPacket:
            return "响应报文长度或密钥格式无效"
        case .unsupportedVersion:
            return "协议版本不匹配"
        case .invalidSignature:
            return "HMAC-SHA256 签名校验失败（双端密钥不一致）"
        case .challengeMismatchOrReplayed:
            return "Challenge 序号已过期或重复（防重放拦截）"
        }
    }
}

public enum ResponseVerificationResult: Equatable {
    case verified(VerifiedResponse)
    case failed(ResponseVerificationFailure)
}

/// Cryptographic HMAC-SHA256 signer and constant-time verifier for anti-replay BLE Challenge-Response packets.
public enum SuoCryptoAuth {
    public static func randomBytes(count: Int) -> Data {
        var bytes = [UInt8](repeating: 0, count: count)
        let status = SecRandomCopyBytes(kSecRandomDefault, count, &bytes)
        if status != errSecSuccess {
            for i in 0..<count {
                bytes[i] = UInt8.random(in: 0...255)
            }
        }
        return Data(bytes)
    }

    public static func generateSharedSecret() -> Data {
        randomBytes(count: 32)
    }

    public static func signResponse(
        challenge: ChallengePacket,
        rssi: Int,
        flags: ResponseFlags,
        phoneName: String,
        macID: String,
        secret: Data
    ) -> Data {
        let clampedRSSI = Int8(clamping: max(-120, min(20, rssi)))
        var nameBytes = Array(phoneName.utf8)
        if nameBytes.count > 32 {
            nameBytes = Array(nameBytes.prefix(32))
        }

        var body = Data(capacity: 24 + nameBytes.count)
        body.append(SuoGATTConstants.protocolVersion)
        body.append(flags.rawValue)
        body.append(UInt8(bitPattern: clampedRSSI))
        var seqBE = challenge.sequence.bigEndian
        body.append(Data(bytes: &seqBE, count: 4))
        body.append(challenge.nonce)
        body.append(UInt8(nameBytes.count))
        body.append(contentsOf: nameBytes)

        var macInput = body
        macInput.append(contentsOf: macID.utf8)

        let key = SymmetricKey(data: secret)
        let tag = HMAC<SHA256>.authenticationCode(for: macInput, using: key)

        var packet = body
        packet.append(contentsOf: tag)
        return packet
    }

    /// Verifies binary response structure, exact challenge nonce & sequence (anti-replay), and constant-time HMAC-SHA256.
    public static func verifyResponse(
        _ packet: Data,
        validChallenges: [ChallengePacket],
        macID: String,
        secret: Data
    ) -> VerifiedResponse? {
        if case .verified(let response) = verifyResponseDetailed(
            packet,
            validChallenges: validChallenges,
            macID: macID,
            secret: secret
        ) {
            return response
        }
        return nil
    }

    /// Detailed constant-time HMAC-SHA256 & anti-replay verification returning exact failure cause for diagnostics.
    public static func verifyResponseDetailed(
        _ packet: Data,
        validChallenges: [ChallengePacket],
        macID: String,
        secret: Data
    ) -> ResponseVerificationResult {
        // Minimum packet size: 24-byte header + 0-byte name + 32-byte HMAC = 56 bytes
        guard packet.count >= 56, secret.count == 32 else { return .failed(.malformedPacket) }
        let bytes = [UInt8](packet)
        guard bytes[0] == SuoGATTConstants.protocolVersion else { return .failed(.unsupportedVersion) }

        let nameLen = Int(bytes[23])
        let bodyEnd = 24 + nameLen
        guard packet.count == bodyEnd + 32 else { return .failed(.malformedPacket) }

        let body = Data(bytes[0..<bodyEnd])
        let receivedTag = Data(bytes[bodyEnd..<(bodyEnd + 32)])

        var macInput = body
        macInput.append(contentsOf: macID.utf8)
        let key = SymmetricKey(data: secret)
        guard HMAC<SHA256>.isValidAuthenticationCode(receivedTag, authenticating: macInput, using: key) else {
            return .failed(.invalidSignature)
        }

        let seq = (UInt32(bytes[3]) << 24)
            | (UInt32(bytes[4]) << 16)
            | (UInt32(bytes[5]) << 8)
            | UInt32(bytes[6])
        let nonce = Data(bytes[7..<23])

        guard validChallenges.contains(where: { $0.sequence == seq && $0.nonce == nonce }) else {
            return .failed(.challengeMismatchOrReplayed)
        }

        let flags = ResponseFlags(rawValue: bytes[1])
        let rssi = Int(Int8(bitPattern: bytes[2]))
        let nameData = Data(bytes[24..<bodyEnd])
        let phoneName = String(data: nameData, encoding: .utf8) ?? ""

        return .verified(VerifiedResponse(
            flags: flags,
            rssi: rssi,
            sequence: seq,
            nonce: nonce,
            phoneName: phoneName
        ))
    }
}

/// Tracks the currently authorized BLE Central so stale / previously-paired phones
/// (e.g. an old iPhone still holding a revoked secret after re-pairing to a new Android phone)
/// cannot poison the active phone's HMAC status, hijack connection state, or block auto-lock.
public struct CentralAuthorizationTracker<ID: Hashable> {
    public private(set) var authorizedCentralID: ID?
    public private(set) var lastAuthorizedVerifiedAt: Date?
    public private(set) var rejectedCentralIDs: Set<ID> = []
    private var invalidSignatureCentrals: Set<ID> = []
    public private(set) var ignoredUnauthorizedCount: Int = 0

    public init() {}

    public mutating func resetForSecretChange() {
        authorizedCentralID = nil
        lastAuthorizedVerifiedAt = nil
        rejectedCentralIDs.removeAll()
        invalidSignatureCentrals.removeAll()
        ignoredUnauthorizedCount = 0
    }

    public mutating func resetForPairingOrRetry() {
        rejectedCentralIDs.removeAll()
        invalidSignatureCentrals.removeAll()
    }

    public mutating func recordVerified(
        centralID: ID,
        now: Date,
        subscribedIDs: Set<ID>,
        isNewPairing: Bool
    ) {
        authorizedCentralID = centralID
        lastAuthorizedVerifiedAt = now
        rejectedCentralIDs.remove(centralID)
        invalidSignatureCentrals.remove(centralID)

        if isNewPairing {
            for other in subscribedIDs where other != centralID {
                rejectedCentralIDs.insert(other)
            }
        }
        for bad in invalidSignatureCentrals where bad != centralID {
            rejectedCentralIDs.insert(bad)
        }
        invalidSignatureCentrals.removeAll()
    }

    /// Returns `true` if this verification failure should be surfaced as the active auth failure;
    /// returns `false` if it came from a revoked / non-authorized bystander central and was isolated.
    public mutating func shouldReportFailure(
        _ failure: ResponseVerificationFailure,
        from centralID: ID,
        now: Date,
        subscribedIDs: Set<ID>,
        isPairingActive: Bool
    ) -> Bool {
        if failure == .invalidSignature {
            invalidSignatureCentrals.insert(centralID)
        }

        let authorizedIsDifferent = (authorizedCentralID != nil && authorizedCentralID != centralID)
        let authorizedIsLive: Bool = {
            guard let authID = authorizedCentralID else { return false }
            if subscribedIDs.contains(authID) { return true }
            if let last = lastAuthorizedVerifiedAt, now.timeIntervalSince(last) < 15.0 {
                return true
            }
            return false
        }()

        if !isPairingActive && rejectedCentralIDs.contains(centralID) {
            ignoredUnauthorizedCount += 1
            return false
        }

        if authorizedIsDifferent && authorizedIsLive {
            if failure == .invalidSignature && !isPairingActive {
                rejectedCentralIDs.insert(centralID)
            }
            ignoredUnauthorizedCount += 1
            return false
        }

        return true
    }

    /// Returns the subset of currently subscribed centrals that should receive periodic challenges.
    public func challengeTargetIDs(subscribedIDs: Set<ID>, isPairingActive: Bool) -> Set<ID> {
        if isPairingActive {
            return subscribedIDs
        }
        if let authID = authorizedCentralID, subscribedIDs.contains(authID) {
            return [authID]
        }
        return subscribedIDs.subtracting(rejectedCentralIDs)
    }

    public func isEffectivelyConnected(subscribedIDs: Set<ID>, isPairingActive: Bool) -> Bool {
        !challengeTargetIDs(subscribedIDs: subscribedIDs, isPairingActive: isPairingActive).isEmpty
    }

    public func shouldRejectUnauthorizedRead(from centralID: ID, isPairingActive: Bool) -> Bool {
        !isPairingActive && rejectedCentralIDs.contains(centralID)
    }

    public func activeRejectedCount(in subscribedIDs: Set<ID>) -> Int {
        subscribedIDs.intersection(rejectedCentralIDs).count
    }
}

/// Wire-compatible StatusChar (`53554F4B-0004`) payload carrying screen lock state plus the computer's unique `macID`.
/// Legacy 1-byte clients only inspect byte 0 (`0x00`/`0x01`), while updated mobile clients read bytes `1...` to verify
/// they connected to the exact paired computer when multiple Macs/Windows PCs share the same desk.
public enum StatusPayload {
    public static func encode(isScreenLocked: Bool, macID: String) -> Data {
        var out = Data(capacity: 1 + macID.utf8.count)
        out.append(isScreenLocked ? 0x01 : 0x00)
        out.append(contentsOf: macID.utf8)
        return out
    }

    public static func decode(_ data: Data) -> (isScreenLocked: Bool, macID: String?)? {
        guard let first = data.first else { return nil }
        let locked = (first == 0x01)
        guard data.count > 1 else { return (locked, nil) }
        let idStr = String(data: data.dropFirst(), encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return (locked, (idStr?.isEmpty == false) ? idStr : nil)
    }
}
