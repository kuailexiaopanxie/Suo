import AppKit
import CryptoKit
import Foundation
import SuoCore

public enum AppUpdatePhase: Equatable {
    case idle
    case checking
    case upToDate(Date)
    case available(AppUpdateManifest)
    case downloading(version: String, progress: Double)
    case installing(version: String)
    case failed(String)
}

/// Lightweight native macOS updater powered by GitHub Releases `update-manifest.json`
/// with strict HTTPS host allowlist, streaming SHA-256 verification, atomic rollback replacement,
/// and zero background polling overhead (delayed startup check, at most once per 12 hours).
@MainActor
public final class AppUpdateManager: ObservableObject {
    private static let autoCheckKey = "com.suo.update.autoCheckEnabled"
    private static let lastAutoCheckKey = "com.suo.update.lastAutoCheckTimestamp"
    private static let autoCheckIntervalSeconds: TimeInterval = 12 * 3600

    @Published public private(set) var phase: AppUpdatePhase = .idle
    @Published public var autoCheckEnabled: Bool {
        didSet {
            UserDefaults.standard.set(autoCheckEnabled, forKey: Self.autoCheckKey)
        }
    }

    public let currentVersion: String
    private var activeTask: Task<Void, Never>?

    public init() {
        let infoVer = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
        self.currentVersion = (infoVer?.isEmpty == false ? infoVer! : "1.0.0")
        if UserDefaults.standard.object(forKey: Self.autoCheckKey) == nil {
            self.autoCheckEnabled = true
        } else {
            self.autoCheckEnabled = UserDefaults.standard.bool(forKey: Self.autoCheckKey)
        }
    }

    public var availableManifest: AppUpdateManifest? {
        if case .available(let manifest) = phase { return manifest }
        return nil
    }

    public var isBusy: Bool {
        switch phase {
        case .checking, .downloading, .installing: return true
        default: return false
        }
    }

    /// Runs a single silent check ~12s after launch if auto-check is enabled and 12h have elapsed.
    public func scheduleStartupCheckIfNeeded() {
        guard autoCheckEnabled else { return }
        let last = UserDefaults.standard.double(forKey: Self.lastAutoCheckKey)
        if last > 0, Date().timeIntervalSince1970 - last < Self.autoCheckIntervalSeconds {
            return
        }
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: 12_000_000_000)
            guard let self, self.autoCheckEnabled else { return }
            self.checkForUpdates(userInitiated: false)
        }
    }

    public func checkForUpdates(userInitiated: Bool) {
        if isBusy { return }
        activeTask?.cancel()
        if userInitiated {
            phase = .checking
        }

        activeTask = Task { [weak self] in
            guard let self else { return }
            do {
                let manifest = try await Self.fetchLatestManifest()
                UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: Self.lastAutoCheckKey)

                if manifest.isNewerThan(currentVersion: self.currentVersion),
                   let asset = manifest.macosArm64,
                   asset.isTrustedAndValid {
                    self.phase = .available(manifest)
                } else if userInitiated {
                    self.phase = .upToDate(Date())
                }
            } catch {
                if userInitiated {
                    self.phase = .failed("检查更新失败：\(Self.friendlyError(error))")
                }
            }
        }
    }

    public func openReleasesPage() {
        let urlStr = availableManifest?.releaseUrl ?? AppUpdateConstants.releasesPageURLString
        if let url = URL(string: urlStr) {
            NSWorkspace.shared.open(url)
        }
    }

    public func downloadAndInstallAvailableUpdate() {
        guard let manifest = availableManifest,
              let asset = manifest.macosArm64,
              asset.isTrustedAndValid,
              let downloadURL = URL(string: asset.url) else {
            phase = .failed("更新包信息无效或来源不受信任")
            return
        }

        let currentAppURL = Bundle.main.bundleURL
        guard currentAppURL.pathExtension.lowercased() == "app" else {
            phase = .failed("当前为源码调试模式，请前往 Releases 页面下载正式安装包")
            return
        }

        activeTask?.cancel()
        let targetVersion = manifest.version
        phase = .downloading(version: targetVersion, progress: 0)

        activeTask = Task { [weak self] in
            guard let self else { return }
            let workDir = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
                .appendingPathComponent("OpenSesameUpdate_\(UUID().uuidString)", isDirectory: true)
            do {
                try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)
                let zipURL = workDir.appendingPathComponent("OpenSesame-macOS-arm64.zip")

                try await Self.downloadFileWithProgress(from: downloadURL, to: zipURL) { [weak self] progress in
                    Task { @MainActor in
                        self?.phase = .downloading(version: targetVersion, progress: progress)
                    }
                }

                self.phase = .installing(version: targetVersion)

                // 1. Verify SHA-256 on background queue
                let actualHash = try await Task.detached(priority: .userInitiated) {
                    try Self.computeFileSHA256(at: zipURL)
                }.value

                guard actualHash.lowercased() == asset.sha256.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() else {
                    try? FileManager.default.removeItem(at: workDir)
                    self.phase = .failed("更新包 SHA-256 校验失败，已拒绝安装")
                    return
                }

                // 2. Extract via ditto, strip quarantine, and verify bundle integrity
                let extractDir = workDir.appendingPathComponent("extracted", isDirectory: true)
                let extractedApp = try await Task.detached(priority: .userInitiated) {
                    try FileManager.default.createDirectory(at: extractDir, withIntermediateDirectories: true)
                    try Self.runTool("/usr/bin/ditto", arguments: ["-x", "-k", zipURL.path, extractDir.path])

                    let candidate = extractDir.appendingPathComponent("Suo.app", isDirectory: true)
                    let executable = candidate.appendingPathComponent("Contents/MacOS/Suo")
                    guard FileManager.default.fileExists(atPath: executable.path) else {
                        throw NSError(domain: "AppUpdate", code: 2, userInfo: [NSLocalizedDescriptionKey: "更新包内缺少 Suo.app"])
                    }
                    _ = try? Self.runTool("/usr/bin/xattr", arguments: ["-cr", candidate.path])
                    try Self.runTool("/usr/bin/codesign", arguments: ["--verify", "--deep", "--strict", candidate.path])

                    // If this Mac has installed a local fixed signing identity, re-sign seamlessly so
                    // Login Keychain ACL and Accessibility TCC permissions survive the upgrade!
                    if let localFingerprint = LocalSigningManager.findValidIdentityFingerprint() {
                        try LocalSigningManager.resignAppBundle(at: candidate, withFingerprint: localFingerprint)
                    }
                    return candidate
                }.value

                // 3. Stage atomic swap helper script and hand off before terminating
                let scriptURL = workDir.appendingPathComponent("apply_update.sh")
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
                let parentDir = currentAppURL.deletingLastPathComponent().path
                if FileManager.default.isWritableFile(atPath: parentDir) {
                    let proc = Process()
                    proc.executableURL = URL(fileURLWithPath: "/bin/sh")
                    proc.arguments = [scriptURL.path, pidStr, extractedApp.path, currentAppURL.path, workDir.path]
                    proc.standardOutput = FileHandle.nullDevice
                    proc.standardError = FileHandle.nullDevice
                    try proc.run()
                } else {
                    let quotedCmd = [scriptURL.path, pidStr, extractedApp.path, currentAppURL.path, workDir.path]
                        .map { Self.shellQuote($0) }
                        .joined(separator: " ")
                    let appleScript = "do shell script \"/bin/sh \" & \(Self.appleScriptQuote(quotedCmd)) & \" >/dev/null 2>&1 &\" with administrator privileges"
                    let proc = Process()
                    proc.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
                    proc.arguments = ["-e", appleScript]
                    try proc.run()
                    proc.waitUntilExit()
                    guard proc.terminationStatus == 0 else {
                        try? FileManager.default.removeItem(at: workDir)
                        self.phase = .failed("未获得管理员授权，更新已取消")
                        return
                    }
                }

                NSApplication.shared.terminate(nil)
            } catch {
                try? FileManager.default.removeItem(at: workDir)
                self.phase = .failed("更新失败：\(Self.friendlyError(error))")
            }
        }
    }

    // MARK: - Networking & Crypto Helpers

    private nonisolated static func fetchLatestManifest() async throws -> AppUpdateManifest {
        guard let url = URL(string: AppUpdateConstants.manifestURLString) else {
            throw URLError(.badURL)
        }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        request.setValue("OpenSesame-macOS", forHTTPHeaderField: "User-Agent")

        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw URLError(.badServerResponse)
        }
        guard http.statusCode == 200 else {
            throw NSError(domain: "AppUpdate", code: http.statusCode,
                          userInfo: [NSLocalizedDescriptionKey: "HTTP \(http.statusCode)"])
        }
        return try JSONDecoder().decode(AppUpdateManifest.self, from: data)
    }

    private nonisolated static func downloadFileWithProgress(
        from url: URL,
        to destination: URL,
        onProgress: @escaping @Sendable (Double) -> Void
    ) async throws {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 120)
        request.setValue("OpenSesame-macOS", forHTTPHeaderField: "User-Agent")

        let (asyncBytes, response) = try await URLSession.shared.bytes(for: request)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            let code = (response as? HTTPURLResponse)?.statusCode ?? -1
            throw NSError(domain: "AppUpdate", code: code,
                          userInfo: [NSLocalizedDescriptionKey: "下载失败（HTTP \(code)）"])
        }

        FileManager.default.createFile(atPath: destination.path, contents: nil)
        let handle = try FileHandle(forWritingTo: destination)
        defer { try? handle.close() }

        let totalExpected = http.expectedContentLength
        var received: Int64 = 0
        var buffer = Data()
        buffer.reserveCapacity(65_536)
        var lastReported: Double = -1

        for try await byte in asyncBytes {
            buffer.append(byte)
            if buffer.count >= 65_536 {
                try handle.write(contentsOf: buffer)
                received += Int64(buffer.count)
                buffer.removeAll(keepingCapacity: true)
                if totalExpected > 0 {
                    let pct = min(0.99, Double(received) / Double(totalExpected))
                    if pct - lastReported >= 0.03 {
                        lastReported = pct
                        onProgress(pct)
                    }
                }
            }
        }
        if !buffer.isEmpty {
            try handle.write(contentsOf: buffer)
        }
        onProgress(1.0)
    }

    private nonisolated static func computeFileSHA256(at url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while true {
            let chunk = try handle.read(upToCount: 65_536) ?? Data()
            if chunk.isEmpty { break }
            hasher.update(data: chunk)
        }
        let digest = hasher.finalize()
        return digest.map { String(format: "%02x", $0) }.joined()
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
            throw NSError(domain: "AppUpdate", code: Int(proc.terminationStatus),
                          userInfo: [NSLocalizedDescriptionKey: errText.isEmpty ? "命令执行失败（\(proc.terminationStatus)）" : errText])
        }
    }

    private nonisolated static func shellQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    private nonisolated static func appleScriptQuote(_ value: String) -> String {
        let escaped = value
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        return "\"\(escaped)\""
    }

    private nonisolated static func friendlyError(_ error: Error) -> String {
        if let urlErr = error as? URLError {
            switch urlErr.code {
            case .notConnectedToInternet, .networkConnectionLost: return "网络未连接"
            case .timedOut: return "连接 GitHub 超时，请稍后重试"
            default: return "网络请求失败"
            }
        }
        return error.localizedDescription
    }
}
