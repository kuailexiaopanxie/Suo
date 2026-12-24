import AppKit
import CryptoKit
import Foundation
import SuoCore

public enum AppUpdatePhase: Equatable {
    case idle
    case checking
    case upToDate(Date)
    case available(AppUpdateManifest)
    case downloading(version: String, progress: Double, bytesPerSecond: Double)
    case installing(version: String)
    case failed(String)
}

/// Native macOS updater powered by GitHub Releases `update-manifest.json`:
/// - Delayed startup check (8s after launch, 30-min dedup) + low-overhead 4h periodic check
/// - High-speed native `URLSessionDownloadDelegate` with live progress
/// - Strict HTTPS host allowlist + streaming SHA-256 verification + codesign check
/// - SIGHUP-proof detached `nohup` + `ditto` atomic swap with automatic rollback & log (`/tmp/opensesame_update.log`)
@MainActor
public final class AppUpdateManager: ObservableObject {
    private static let autoCheckKey = "com.suo.update.autoCheckEnabled"
    private static let lastAutoCheckKey = "com.suo.update.lastAutoCheckTimestamp"
    private static let cachedManifestKey = "com.suo.update.cachedManifestJSON"
    private static let startupDedupIntervalSeconds: TimeInterval = 30 * 60
    private static let periodicCheckIntervalSeconds: TimeInterval = 4 * 3600

    @Published public private(set) var phase: AppUpdatePhase = .idle
    @Published public var autoCheckEnabled: Bool {
        didSet {
            UserDefaults.standard.set(autoCheckEnabled, forKey: Self.autoCheckKey)
            if autoCheckEnabled {
                startPeriodicTimerIfNeeded()
            } else {
                periodicTimer?.invalidate()
                periodicTimer = nil
            }
        }
    }

    public let currentVersion: String
    private var activeTask: Task<Void, Never>?
    private var periodicTimer: Timer?

    public init() {
        let infoVer = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
        self.currentVersion = (infoVer?.isEmpty == false ? infoVer! : "1.0.0")
        if UserDefaults.standard.object(forKey: Self.autoCheckKey) == nil {
            self.autoCheckEnabled = true
        } else {
            self.autoCheckEnabled = UserDefaults.standard.bool(forKey: Self.autoCheckKey)
        }
        restoreCachedUpdateIfStillNewer()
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

    /// Runs a silent check ~8s after launch (skipping only if checked within the last 30 min)
    /// and schedules a low-overhead 4-hour periodic check while the menu bar app stays running.
    public func scheduleStartupCheckIfNeeded() {
        guard autoCheckEnabled else { return }
        startPeriodicTimerIfNeeded()

        let last = UserDefaults.standard.double(forKey: Self.lastAutoCheckKey)
        let recentlyChecked = last > 0 && Date().timeIntervalSince1970 - last < Self.startupDedupIntervalSeconds
        if recentlyChecked && availableManifest != nil {
            return
        }

        Task { [weak self] in
            try? await Task.sleep(nanoseconds: 8_000_000_000)
            guard let self, self.autoCheckEnabled else { return }
            self.checkForUpdates(userInitiated: false)
        }
    }

    private func startPeriodicTimerIfNeeded() {
        guard periodicTimer == nil, autoCheckEnabled else { return }
        let timer = Timer(timeInterval: Self.periodicCheckIntervalSeconds, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.autoCheckEnabled, !self.isBusy else { return }
                self.checkForUpdates(userInitiated: false)
            }
        }
        timer.tolerance = 600 // 10-min coalescing window for zero idle power overhead
        RunLoop.main.add(timer, forMode: .common)
        periodicTimer = timer
    }

    private func restoreCachedUpdateIfStillNewer() {
        guard let data = UserDefaults.standard.data(forKey: Self.cachedManifestKey),
              let manifest = try? JSONDecoder().decode(AppUpdateManifest.self, from: data) else {
            return
        }
        if manifest.isNewerThan(currentVersion: currentVersion),
           let asset = manifest.macosArm64,
           asset.isTrustedAndValid {
            self.phase = .available(manifest)
        } else {
            UserDefaults.standard.removeObject(forKey: Self.cachedManifestKey)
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
                    if let encoded = try? JSONEncoder().encode(manifest) {
                        UserDefaults.standard.set(encoded, forKey: Self.cachedManifestKey)
                    }
                    self.phase = .available(manifest)
                } else {
                    UserDefaults.standard.removeObject(forKey: Self.cachedManifestKey)
                    if userInitiated {
                        self.phase = .upToDate(Date())
                    } else if case .available = self.phase {
                        self.phase = .idle
                    }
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
        phase = .downloading(version: targetVersion, progress: 0, bytesPerSecond: 0)

        activeTask = Task { [weak self] in
            guard let self else { return }
            let workDir = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
                .appendingPathComponent("OpenSesameUpdate_\(UUID().uuidString)", isDirectory: true)
            do {
                try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)
                let zipURL = workDir.appendingPathComponent("OpenSesame-macOS-arm64.zip")

                try await Self.downloadFileFast(from: downloadURL, to: zipURL) { [weak self] progress, bps in
                    Task { @MainActor in
                        self?.phase = .downloading(version: targetVersion, progress: progress, bytesPerSecond: bps)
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
                    return candidate
                }.value

                // 3. Stage SIGHUP-proof atomic swap script (ditto + rollback + diagnostic log)
                let scriptURL = workDir.appendingPathComponent("apply_update.sh")
                let swapScript = """
                #!/bin/sh
                trap '' HUP INT TERM
                LOG="/tmp/opensesame_update.log"
                OLD_PID="$1"
                SRC_APP="$2"
                DST_APP="$3"
                WORK_DIR="$4"
                BACKUP_APP="${DST_APP}.suo_backup"

                echo "[$(date)] Starting OpenSesame update: pid=$OLD_PID dst=$DST_APP" >> "$LOG"

                i=0
                while kill -0 "$OLD_PID" 2>/dev/null && [ $i -lt 75 ]; do
                  sleep 0.2
                  i=$((i + 1))
                done

                rm -rf "$BACKUP_APP"
                if [ -d "$DST_APP" ]; then
                  if ! mv "$DST_APP" "$BACKUP_APP" 2>>"$LOG"; then
                    echo "[$(date)] Failed to move old app aside" >> "$LOG"
                    exit 1
                  fi
                fi

                if /usr/bin/ditto "$SRC_APP" "$DST_APP" 2>>"$LOG"; then
                  rm -rf "$BACKUP_APP"
                  /usr/bin/xattr -cr "$DST_APP" 2>/dev/null || true
                  echo "[$(date)] Replaced cleanly, relaunching $DST_APP" >> "$LOG"
                  /usr/bin/open -n "$DST_APP" >> "$LOG" 2>&1
                else
                  echo "[$(date)] Copy failed, rolling back backup" >> "$LOG"
                  if [ -d "$BACKUP_APP" ]; then
                    mv "$BACKUP_APP" "$DST_APP" 2>>"$LOG"
                  fi
                  exit 1
                fi

                rm -rf "$WORK_DIR"
                """
                try swapScript.write(to: scriptURL, atomically: true, encoding: .utf8)
                try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: scriptURL.path)

                let pidStr = String(ProcessInfo.processInfo.processIdentifier)
                let parentDir = currentAppURL.deletingLastPathComponent().path
                let quotedArgs = [scriptURL.path, pidStr, extractedApp.path, currentAppURL.path, workDir.path]
                    .map { Self.shellQuote($0) }
                    .joined(separator: " ")

                if FileManager.default.isWritableFile(atPath: parentDir) {
                    let proc = Process()
                    proc.executableURL = URL(fileURLWithPath: "/bin/sh")
                    proc.arguments = ["-c", "/usr/bin/nohup /bin/sh \(quotedArgs) >/dev/null 2>&1 &"]
                    proc.standardOutput = FileHandle.nullDevice
                    proc.standardError = FileHandle.nullDevice
                    try proc.run()
                    proc.waitUntilExit()
                } else {
                    let appleScript = "do shell script \"/usr/bin/nohup /bin/sh \" & \(Self.appleScriptQuote(quotedArgs)) & \" >/dev/null 2>&1 &\" with administrator privileges"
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

                UserDefaults.standard.removeObject(forKey: Self.cachedManifestKey)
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
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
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

    public nonisolated static func formatSpeed(_ bytesPerSecond: Double) -> String {
        if bytesPerSecond >= 1_048_576 {
            return String(format: "%.1f MB/s", bytesPerSecond / 1_048_576.0)
        } else if bytesPerSecond >= 1024 {
            return String(format: "%.0f KB/s", bytesPerSecond / 1024.0)
        } else if bytesPerSecond > 0 {
            return String(format: "%.0f B/s", bytesPerSecond)
        }
        return ""
    }

    private nonisolated static func downloadFileFast(
        from url: URL,
        to destination: URL,
        onProgress: @escaping @Sendable (Double, Double) -> Void
    ) async throws {
        final class Delegate: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
            let destination: URL
            let onProgress: @Sendable (Double, Double) -> Void
            var continuation: CheckedContinuation<Void, Error>?
            var lastReportedPct: Double = -1
            var lastReportTime: CFAbsoluteTime = CFAbsoluteTimeGetCurrent()
            var lastBytes: Int64 = 0
            var smoothedBps: Double = 0
            var finished = false

            init(destination: URL, onProgress: @escaping @Sendable (Double, Double) -> Void) {
                self.destination = destination
                self.onProgress = onProgress
            }

            func finish(_ result: Result<Void, Error>) {
                guard !finished else { return }
                finished = true
                continuation?.resume(with: result)
                continuation = nil
            }

            func urlSession(
                _ session: URLSession,
                downloadTask: URLSessionDownloadTask,
                didWriteData bytesWritten: Int64,
                totalBytesWritten: Int64,
                totalBytesExpectedToWrite: Int64
            ) {
                guard totalBytesExpectedToWrite > 0 else { return }
                let now = CFAbsoluteTimeGetCurrent()
                let dt = now - lastReportTime
                let pct = min(0.99, Double(totalBytesWritten) / Double(totalBytesExpectedToWrite))
                if pct - lastReportedPct >= 0.02 || dt >= 0.25 {
                    if dt > 0.05 {
                        let instBps = Double(totalBytesWritten - lastBytes) / dt
                        smoothedBps = smoothedBps > 0 ? (smoothedBps * 0.65 + instBps * 0.35) : instBps
                        lastReportTime = now
                        lastBytes = totalBytesWritten
                    }
                    lastReportedPct = pct
                    onProgress(pct, smoothedBps)
                }
            }

            func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
                if let http = downloadTask.response as? HTTPURLResponse, http.statusCode != 200 {
                    finish(.failure(NSError(
                        domain: "AppUpdate",
                        code: http.statusCode,
                        userInfo: [NSLocalizedDescriptionKey: "下载失败（HTTP \(http.statusCode)）"]
                    )))
                    return
                }
                do {
                    try? FileManager.default.removeItem(at: destination)
                    try FileManager.default.moveItem(at: location, to: destination)
                    onProgress(1.0, smoothedBps)
                    finish(.success(()))
                } catch {
                    finish(.failure(error))
                }
            }

            func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
                if let error {
                    finish(.failure(error))
                } else if !finished {
                    finish(.failure(URLError(.unknown)))
                }
            }
        }

        let delegate = Delegate(destination: destination, onProgress: onProgress)
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 180
        let session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }

        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 120)
        request.setValue("OpenSesame-macOS", forHTTPHeaderField: "User-Agent")

        try await withCheckedThrowingContinuation { cont in
            delegate.continuation = cont
            session.downloadTask(with: request).resume()
        }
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
