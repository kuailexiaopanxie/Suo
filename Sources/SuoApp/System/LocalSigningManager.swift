import AppKit
import Foundation

public enum LocalSigningStatus: Equatable {
    case unknown
    case notInstalled
    case installedNeedsResign(fingerprint: String)
    case active(fingerprint: String)
    case working(String)
    case failed(String)
}

/// Manages a per-Mac, self-generated 10-year Code Signing certificate in the user's Login Keychain
/// (`OpenSesame Local Identity`) so future in-app auto-updates keep the exact same macOS Designated
/// Requirement — eliminating repeated Login Keychain and Accessibility permission re-prompts.
@MainActor
public final class LocalSigningManager: ObservableObject {
    public nonisolated static let certificateCommonName = "OpenSesame Local Identity"

    @Published public private(set) var status: LocalSigningStatus = .unknown

    private var activeTask: Task<Void, Never>?

    public init() {}

    public var isBusy: Bool {
        if case .working = status { return true }
        return false
    }

    public func refreshStatus() {
        if isBusy { return }
        Task { [weak self] in
            let detected = await Task.detached(priority: .utility) {
                Self.detectCurrentStatus()
            }.value
            guard let self, !self.isBusy else { return }
            self.status = detected
        }
    }

    /// Generates (if absent) a device-unique 10-year Code Signing certificate in the user's Login Keychain,
    /// marks it trusted for code signing (one native Touch ID / password prompt), safely re-signs a staged
    /// copy of the running `Suo.app` preserving entitlements, atomically swaps it, and relaunches.
    public func installCertificateAndResignCurrentApp() {
        if isBusy { return }

        let currentAppURL = Bundle.main.bundleURL
        guard currentAppURL.pathExtension.lowercased() == "app" else {
            status = .failed("当前为源码调试启动，请先打开正式的 Suo.app 再安装签名证书")
            return
        }

        activeTask?.cancel()
        status = .working("正在检查或生成本机固定签名证书...")

        activeTask = Task { [weak self] in
            guard let self else { return }
            let workDir = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
                .appendingPathComponent("OpenSesameSign_\(UUID().uuidString)", isDirectory: true)

            do {
                try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)

                // Step 1: Find existing valid certificate or generate & trust a fresh 10-year certificate
                var fingerprint = await Task.detached(priority: .userInitiated) {
                    Self.findValidIdentityFingerprint()
                }.value

                if fingerprint == nil {
                    self.status = .working("请在系统弹窗中输入密码或触控 ID，信任本机签名证书...")
                    fingerprint = try await Task.detached(priority: .userInitiated) {
                        try Self.generateImportAndTrustCertificate(in: workDir)
                    }.value
                }

                guard let validFingerprint = fingerprint else {
                    try? FileManager.default.removeItem(at: workDir)
                    self.status = .failed("未能在登录钥匙串中找到有效的本机签名证书，请重试")
                    return
                }

                // Step 2: Copy running app to staging dir, re-sign with fixed cert preserving entitlements, verify
                self.status = .working("正在使用本机固定证书重签并校验应用...")
                let stagedApp = workDir.appendingPathComponent("Suo.app", isDirectory: true)
                try await Task.detached(priority: .userInitiated) {
                    try Self.runTool("/usr/bin/ditto", arguments: [currentAppURL.path, stagedApp.path])
                    try Self.resignAppBundle(at: stagedApp, withFingerprint: validFingerprint)
                }.value

                // Step 3: Hand off atomic swap & relaunch to detached shell helper before exiting
                self.status = .working("重签完成，正在重启以生效...")
                let handedOff = try Self.launchDetachedSwapAndRelaunch(
                    stagedApp: stagedApp,
                    targetApp: currentAppURL,
                    workDir: workDir
                )
                if !handedOff {
                    try? FileManager.default.removeItem(at: workDir)
                    self.status = .failed("未获得管理员授权，未能替换当前应用")
                    return
                }

                NSApplication.shared.terminate(nil)
            } catch {
                try? FileManager.default.removeItem(at: workDir)
                self.status = .failed("安装签名证书失败：\(error.localizedDescription)")
            }
        }
    }

    // MARK: - Non-Isolated Helpers (Also Used by AppUpdateManager During Auto-Update)

    /// Returns the 40-char SHA-1 fingerprint of `OpenSesame Local Identity` if present and trusted for code signing.
    public nonisolated static func findValidIdentityFingerprint() -> String? {
        guard let output = try? runToolCapturingOutput("/usr/bin/security", arguments: ["find-identity", "-v", "-p", "codesigning"]) else {
            return nil
        }
        // Line format: `  1) 0123456789ABCDEF... "OpenSesame Local Identity"`
        for rawLine in output.split(separator: "\n") {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard line.contains("\"\(certificateCommonName)\"") else { continue }
            let parts = line.split(whereSeparator: { $0.isWhitespace })
            for token in parts {
                let s = String(token)
                if s.count == 40, s.unicodeScalars.allSatisfy({
                    ($0.value >= 48 && $0.value <= 57) || ($0.value >= 65 && $0.value <= 70) || ($0.value >= 97 && $0.value <= 102)
                }) {
                    return s
                }
            }
        }
        return nil
    }

    /// Re-signs a staged `.app` bundle with the user's local fixed certificate, preserving Bluetooth entitlements.
    public nonisolated static func resignAppBundle(at appURL: URL, withFingerprint fingerprint: String) throws {
        _ = try? runTool("/usr/bin/xattr", arguments: ["-cr", appURL.path])
        try runTool("/usr/bin/codesign", arguments: [
            "--force",
            "--deep",
            "--preserve-metadata=entitlements",
            "--sign", fingerprint,
            appURL.path
        ])
        try runTool("/usr/bin/codesign", arguments: ["--verify", "--deep", "--strict", appURL.path])
    }

    /// Checks whether the currently running `.app` is already signed by `OpenSesame Local Identity`.
    public nonisolated static func isCurrentBundleSignedByLocalIdentity() -> Bool {
        let appURL = Bundle.main.bundleURL
        guard appURL.pathExtension.lowercased() == "app" else { return false }
        guard let output = try? runToolCapturingOutput("/usr/bin/codesign", arguments: ["-dvv", appURL.path]) else {
            return false
        }
        return output.contains("Authority=\(certificateCommonName)")
    }

    private nonisolated static func detectCurrentStatus() -> LocalSigningStatus {
        guard let fingerprint = findValidIdentityFingerprint() else {
            return .notInstalled
        }
        if isCurrentBundleSignedByLocalIdentity() {
            return .active(fingerprint: fingerprint)
        }
        return .installedNeedsResign(fingerprint: fingerprint)
    }

    private nonisolated static func resolveLoginKeychainPath() -> String {
        if let raw = try? runToolCapturingOutput("/usr/bin/security", arguments: ["default-keychain", "-d", "user"]) {
            let trimmed = raw
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .trimmingCharacters(in: CharacterSet(charactersIn: "\""))
            if !trimmed.isEmpty, FileManager.default.fileExists(atPath: trimmed) {
                return trimmed
            }
        }
        return NSHomeDirectory() + "/Library/Keychains/login.keychain-db"
    }

    private nonisolated static func generateImportAndTrustCertificate(in workDir: URL) throws -> String {
        let confURL = workDir.appendingPathComponent("codesign.cnf")
        let keyURL = workDir.appendingPathComponent("local.key")
        let certURL = workDir.appendingPathComponent("local.crt")
        let p12URL = workDir.appendingPathComponent("local.p12")

        defer {
            // Immediately shred temporary key material after import
            try? FileManager.default.removeItem(at: keyURL)
            try? FileManager.default.removeItem(at: p12URL)
            try? FileManager.default.removeItem(at: confURL)
            try? FileManager.default.removeItem(at: certURL)
        }

        let conf = """
        [req]
        distinguished_name = dn
        x509_extensions = v3_codesign
        prompt = no

        [dn]
        CN = \(certificateCommonName)
        O = OpenSesame Local Mac

        [v3_codesign]
        basicConstraints = critical,CA:FALSE
        keyUsage = critical,digitalSignature
        extendedKeyUsage = critical,codeSigning
        """
        try conf.write(to: confURL, atomically: true, encoding: .utf8)

        // 1. Generate 2048-bit RSA self-signed Code Signing certificate valid for 10 years
        try runTool("/usr/bin/openssl", arguments: [
            "req", "-x509", "-newkey", "rsa:2048", "-nodes",
            "-keyout", keyURL.path,
            "-out", certURL.path,
            "-days", "3650",
            "-config", confURL.path
        ])

        // 2. Pack temporary PKCS#12 protected by a one-time random passphrase
        let tmpPass = UUID().uuidString.replacingOccurrences(of: "-", with: "")
        try runTool("/usr/bin/openssl", arguments: [
            "pkcs12", "-export",
            "-out", p12URL.path,
            "-inkey", keyURL.path,
            "-in", certURL.path,
            "-passout", "pass:\(tmpPass)"
        ])

        let keychainPath = resolveLoginKeychainPath()

        // 3. Import private key + certificate into user's Login Keychain with permanent ACL for /usr/bin/codesign
        try runTool("/usr/bin/security", arguments: [
            "import", p12URL.path,
            "-k", keychainPath,
            "-P", tmpPass,
            "-f", "pkcs12",
            "-T", "/usr/bin/codesign",
            "-T", "/usr/bin/security"
        ])

        // 4. Mark certificate trusted for Code Signing in the current user's trust settings (prompts Touch ID / password once)
        try runTool("/usr/bin/security", arguments: [
            "add-trusted-cert",
            "-r", "trustRoot",
            "-p", "codeSign",
            "-k", keychainPath,
            certURL.path
        ])

        guard let fp = findValidIdentityFingerprint() else {
            throw NSError(
                domain: "LocalSigning",
                code: 3,
                userInfo: [NSLocalizedDescriptionKey: "证书已导入但尚未被系统信任，请在系统弹窗确认信任后重试"]
            )
        }
        return fp
    }

    private static func launchDetachedSwapAndRelaunch(stagedApp: URL, targetApp: URL, workDir: URL) throws -> Bool {
        let scriptURL = workDir.appendingPathComponent("apply_resign.sh")
        let swapScript = """
        #!/bin/sh
        set -e
        OLD_PID="$1"
        SRC_APP="$2"
        DST_APP="$3"
        WORK_DIR="$4"
        BACKUP_APP="${DST_APP}.suo_backup"

        i=0
        while kill -0 "$OLD_PID" 2>/dev/null && [ $i -lt 50 ]; do
          sleep 0.2
          i=$((i + 1))
        done

        rm -rf "$BACKUP_APP"
        if [ -d "$DST_APP" ]; then
          mv "$DST_APP" "$BACKUP_APP"
        fi

        if mv "$SRC_APP" "$DST_APP"; then
          rm -rf "$BACKUP_APP"
          /usr/bin/xattr -cr "$DST_APP" 2>/dev/null || true
          open -n "$DST_APP"
        else
          if [ -d "$BACKUP_APP" ]; then
            mv "$BACKUP_APP" "$DST_APP"
          fi
          exit 1
        fi

        rm -rf "$WORK_DIR"
        """
        try swapScript.write(to: scriptURL, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: scriptURL.path)

        let pidStr = String(ProcessInfo.processInfo.processIdentifier)
        let parentDir = targetApp.deletingLastPathComponent().path
        if FileManager.default.isWritableFile(atPath: parentDir) {
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/bin/sh")
            proc.arguments = [scriptURL.path, pidStr, stagedApp.path, targetApp.path, workDir.path]
            proc.standardOutput = FileHandle.nullDevice
            proc.standardError = FileHandle.nullDevice
            try proc.run()
            return true
        }

        let quotedArgs = [scriptURL.path, pidStr, stagedApp.path, targetApp.path, workDir.path]
            .map { "'" + $0.replacingOccurrences(of: "'", with: "'\\''") + "'" }
            .joined(separator: " ")
        let escapedForAS = quotedArgs
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        let appleScript = "do shell script \"/bin/sh \" & \"\(escapedForAS)\" & \" >/dev/null 2>&1 &\" with administrator privileges"
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        proc.arguments = ["-e", appleScript]
        try proc.run()
        proc.waitUntilExit()
        return proc.terminationStatus == 0
    }

    private nonisolated static func runTool(_ path: String, arguments: [String]) throws {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: path)
        proc.arguments = arguments
        let stderrPipe = Pipe()
        proc.standardError = stderrPipe
        proc.standardOutput = FileHandle.nullDevice
        try proc.run()
        proc.waitUntilExit()
        guard proc.terminationStatus == 0 else {
            let errData = stderrPipe.fileHandleForReading.readDataToEndOfFile()
            let errText = String(data: errData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            throw NSError(
                domain: "LocalSigning",
                code: Int(proc.terminationStatus),
                userInfo: [NSLocalizedDescriptionKey: errText.isEmpty ? "操作取消或执行失败（\(proc.terminationStatus)）" : errText]
            )
        }
    }

    private nonisolated static func runToolCapturingOutput(_ path: String, arguments: [String]) throws -> String {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: path)
        proc.arguments = arguments
        let outPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = outPipe
        try proc.run()
        let data = outPipe.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()
        return String(data: data, encoding: .utf8) ?? ""
    }
}
