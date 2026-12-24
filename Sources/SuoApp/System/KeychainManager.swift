import CryptoKit
import Foundation
import IOKit
import Security

public enum KeychainError: LocalizedError {
    case unexpectedStatus(OSStatus)
    case invalidPasswordEncoding
    case vaultEncryptionFailed

    public var errorDescription: String? {
        switch self {
        case .unexpectedStatus(let status):
            if let msg = SecCopyErrorMessageString(status, nil) as String? {
                return "钥匙串错误 (\(status)): \(msg)"
            }
            return "钥匙串错误 (OSStatus: \(status))"
        case .invalidPasswordEncoding:
            return "密码编码格式无效"
        case .vaultEncryptionFailed:
            return "本机加密存储写入失败"
        }
    }
}

/// Dual-tier local credential store (Option A+):
/// 1. 32-byte Companion BLE HMAC session secret -> Hardware-bound AES-256-GCM local vault (`0600` in Application Support)
///    so app launch, restart, and auto-updates NEVER trigger Keychain popups for BLE pairing state.
/// 2. Mac Login Unlock Password -> macOS Login Keychain (`SecItemAdd`) for maximum OS-level protection of the user's password.
public final class KeychainManager {
    public static let shared = KeychainManager()

    private let service = "com.suo.proximitylock.unlock-credential"
    private let legacyCompanionSecretService = "com.suo.proximitylock.companion-hmac-secret"
    private var account: String { NSUserName() }

    private let vaultDirectoryURL: URL
    private let companionVaultURL: URL
    private let vaultSaltURL: URL

    private init() {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory() + "/Library/Application Support", isDirectory: true)
        self.vaultDirectoryURL = appSupport.appendingPathComponent("com.suo.proximitylock", isDirectory: true)
        self.companionVaultURL = vaultDirectoryURL.appendingPathComponent("companion.vault")
        self.vaultSaltURL = vaultDirectoryURL.appendingPathComponent("vault.salt")
    }

    // MARK: - Companion 32-byte BLE HMAC Secret (Hardware-Bound AES-256-GCM Local Vault, Zero Keychain Popups)

    public func hasCompanionSecret() -> Bool {
        if FileManager.default.fileExists(atPath: companionVaultURL.path) {
            return true
        }
        return hasLegacyKeychainCompanionSecret()
    }

    public func saveCompanionSecret(_ secret: Data) throws {
        guard secret.count == 32 else { throw KeychainError.vaultEncryptionFailed }
        try ensureVaultDirectory()
        let key = try deriveHardwareVaultKey()
        guard let sealed = try? AES.GCM.seal(secret, using: key).combined else {
            throw KeychainError.vaultEncryptionFailed
        }
        try writeOwnerOnlyFile(sealed, to: companionVaultURL)
        // Clean up any legacy Login Keychain BLE secret item so it never prompts again
        deleteLegacyKeychainCompanionSecret()
    }

    public func readCompanionSecret() -> Data? {
        if FileManager.default.fileExists(atPath: companionVaultURL.path) {
            if let raw = try? Data(contentsOf: companionVaultURL),
               let key = try? deriveHardwareVaultKey(),
               let box = try? AES.GCM.SealedBox(combined: raw),
               let plain = try? AES.GCM.open(box, using: key),
               plain.count == 32 {
                return plain
            }
        }

        // One-time seamless migration from legacy Login Keychain item (if present)
        if let legacy = readLegacyKeychainCompanionSecret() {
            try? saveCompanionSecret(legacy)
            return legacy
        }
        return nil
    }

    public func deleteCompanionSecret() {
        try? FileManager.default.removeItem(at: companionVaultURL)
        deleteLegacyKeychainCompanionSecret()
    }

    private func ensureVaultDirectory() throws {
        let fm = FileManager.default
        if !fm.fileExists(atPath: vaultDirectoryURL.path) {
            try fm.createDirectory(at: vaultDirectoryURL, withIntermediateDirectories: true)
        }
        try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: vaultDirectoryURL.path)
    }

    private func writeOwnerOnlyFile(_ data: Data, to url: URL) throws {
        try data.write(to: url, options: [.atomic])
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    private func loadOrCreateVaultSalt() throws -> Data {
        if let existing = try? Data(contentsOf: vaultSaltURL), existing.count == 32 {
            return existing
        }
        try ensureVaultDirectory()
        var bytes = [UInt8](repeating: 0, count: 32)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        let salt = Data(bytes)
        try writeOwnerOnlyFile(salt, to: vaultSaltURL)
        return salt
    }

    private func deriveHardwareVaultKey() throws -> SymmetricKey {
        let salt = try loadOrCreateVaultSalt()
        let hwUUID = Self.readHardwarePlatformUUID() ?? "local-mac-fallback"
        let ikm = SymmetricKey(data: Data("\(hwUUID):\(account)".utf8))
        return HKDF<SHA256>.deriveKey(
            inputKeyMaterial: ikm,
            salt: salt,
            info: Data("com.suo.proximitylock.ble-vault.v1".utf8),
            outputByteCount: 32
        )
    }

    private static func readHardwarePlatformUUID() -> String? {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPlatformExpertDevice"))
        guard service != 0 else { return nil }
        defer { IOObjectRelease(service) }
        guard let raw = IORegistryEntryCreateCFProperty(service, kIOPlatformUUIDKey as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? String else {
            return nil
        }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private func hasLegacyKeychainCompanionSecret() -> Bool {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: legacyCompanionSecretService,
            kSecAttrAccount as String: account,
            kSecReturnAttributes as String: true,
            kSecReturnData as String: false,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        return SecItemCopyMatching(query as CFDictionary, nil) == errSecSuccess
    }

    private func readLegacyKeychainCompanionSecret() -> Data? {
        guard hasLegacyKeychainCompanionSecret() else { return nil }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: legacyCompanionSecretService,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        guard status == errSecSuccess, let data = item as? Data, data.count == 32 else {
            return nil
        }
        return data
    }

    private func deleteLegacyKeychainCompanionSecret() {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: legacyCompanionSecretService,
            kSecAttrAccount as String: account
        ]
        SecItemDelete(query as CFDictionary)
    }

    // MARK: - Mac Login Unlock Credential (Strictly Protected in macOS Login Keychain)

    /// Checks whether a credential item exists in local Keychain WITHOUT requesting secret data (no popup on launch).
    public func hasStoredPassword() -> Bool {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnAttributes as String: true,
            kSecReturnData as String: false,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        let status = SecItemCopyMatching(query as CFDictionary, nil)
        return status == errSecSuccess
    }

    public func savePassword(_ password: String) throws {
        guard let data = password.data(using: .utf8) else {
            throw KeychainError.invalidPasswordEncoding
        }

        // Remove any previous entry first so attributes and ACL stay clean.
        deletePassword()

        let addQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrLabel as String: "Suo MacBook Auto-Unlock (\(account))",
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
            kSecValueData as String: data
        ]

        let status = SecItemAdd(addQuery as CFDictionary, nil)
        guard status == errSecSuccess else {
            throw KeychainError.unexpectedStatus(status)
        }
    }

    public func readPassword() throws -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]

        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecItemNotFound {
            return nil
        }
        guard status == errSecSuccess else {
            throw KeychainError.unexpectedStatus(status)
        }
        guard var data = item as? Data else {
            return nil
        }
        defer {
            // Zero out raw buffer bytes on scope exit
            data.resetBytes(in: 0..<data.count)
        }
        return String(data: data, encoding: .utf8)
    }

    public func deletePassword() {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        SecItemDelete(query as CFDictionary)
    }
}
