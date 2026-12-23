import Foundation
import Security

struct PairedComputerCredential: Codable, Equatable, Identifiable {
    let macId: String
    let macName: String
    let serviceUUID: String
    let secretBase64: String
    var peripheralUUIDString: String?
    var platformHint: String

    var id: String { macId }

    var secretData: Data? {
        Data(base64Encoded: secretBase64)
    }

    init(
        macId: String,
        macName: String,
        serviceUUID: String,
        secretBase64: String,
        peripheralUUIDString: String? = nil,
        platformHint: String = "Computer"
    ) {
        self.macId = macId
        self.macName = macName
        self.serviceUUID = serviceUUID
        self.secretBase64 = secretBase64
        self.peripheralUUIDString = peripheralUUIDString
        self.platformHint = platformHint
    }

    private enum CodingKeys: String, CodingKey {
        case macId, macName, serviceUUID, secretBase64, peripheralUUIDString, platformHint
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.macId = try c.decode(String.self, forKey: .macId)
        self.macName = try c.decode(String.self, forKey: .macName)
        self.serviceUUID = try c.decode(String.self, forKey: .serviceUUID)
        self.secretBase64 = try c.decode(String.self, forKey: .secretBase64)
        self.peripheralUUIDString = try c.decodeIfPresent(String.self, forKey: .peripheralUUIDString)
        self.platformHint = try c.decodeIfPresent(String.self, forKey: .platformHint) ?? "macOS"
    }
}

/// Persists all paired computers' 32-byte HMAC shared secrets in iOS Keychain using
/// `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly` so background BLE Challenge-Response works while iPhone is locked.
/// Automatically migrates legacy single-computer (`primary-mac`) credentials.
final class CompanionKeychain {
    static let shared = CompanionKeychain()

    private let service = "com.suo.companion.paired-mac"
    private let legacyAccount = "primary-mac"
    private let multiAccount = "paired-computers-v2"

    private init() {}

    func loadAll() -> [PairedComputerCredential] {
        if let data = readRawData(account: multiAccount),
           let list = try? JSONDecoder().decode([PairedComputerCredential].self, from: data) {
            return list
        }
        // Seamless one-time migration from legacy single-Mac entry
        if let legacyData = readRawData(account: legacyAccount),
           let single = try? JSONDecoder().decode(PairedComputerCredential.self, from: legacyData) {
            let migrated = [single]
            try? saveAll(migrated)
            return migrated
        }
        return []
    }

    func saveAll(_ credentials: [PairedComputerCredential]) throws {
        deleteRaw(account: multiAccount)
        let data = try JSONEncoder().encode(credentials)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: multiAccount,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
            kSecValueData as String: data
        ]
        let status = SecItemAdd(query as CFDictionary, nil)
        guard status == errSecSuccess else {
            throw NSError(domain: "CompanionKeychain", code: Int(status))
        }
    }

    func upsert(_ credential: PairedComputerCredential) throws -> [PairedComputerCredential] {
        var list = loadAll()
        if let idx = list.firstIndex(where: { $0.macId == credential.macId }) {
            list[idx] = credential
        } else {
            list.append(credential)
        }
        try saveAll(list)
        return list
    }

    func delete(macId: String) throws -> [PairedComputerCredential] {
        var list = loadAll()
        list.removeAll { $0.macId == macId }
        if list.isEmpty {
            deleteAll()
        } else {
            try saveAll(list)
        }
        return list
    }

    func deleteAll() {
        deleteRaw(account: multiAccount)
        deleteRaw(account: legacyAccount)
    }

    private func readRawData(account: String) -> Data? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        guard status == errSecSuccess else { return nil }
        return item as? Data
    }

    private func deleteRaw(account: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        SecItemDelete(query as CFDictionary)
    }
}
