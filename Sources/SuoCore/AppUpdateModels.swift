import Foundation

public enum AppUpdateConstants {
    public static let manifestURLString = "https://github.com/kuailexiaopanxie/Suo/releases/latest/download/update-manifest.json"
    public static let releasesPageURLString = "https://github.com/kuailexiaopanxie/Suo/releases"
    public static let allowedDownloadHostSuffixes = ["github.com", "githubusercontent.com"]

    public static func isTrustedDownloadURL(_ urlString: String) -> Bool {
        guard let url = URL(string: urlString),
              url.scheme?.lowercased() == "https",
              let host = url.host?.lowercased() else {
            return false
        }
        return allowedDownloadHostSuffixes.contains { suffix in
            host == suffix || host.hasSuffix(".\(suffix)")
        }
    }

    public static func isValidSHA256Hex(_ hex: String) -> Bool {
        let trimmed = hex.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count == 64 else { return false }
        return trimmed.unicodeScalars.allSatisfy { scalar in
            (scalar.value >= 48 && scalar.value <= 57) ||
            (scalar.value >= 65 && scalar.value <= 70) ||
            (scalar.value >= 97 && scalar.value <= 102)
        }
    }
}

public struct SemanticVersion: Comparable, Equatable, CustomStringConvertible, Sendable {
    public let major: Int
    public let minor: Int
    public let patch: Int
    public let prerelease: String?

    public init(major: Int, minor: Int, patch: Int, prerelease: String? = nil) {
        self.major = max(0, major)
        self.minor = max(0, minor)
        self.patch = max(0, patch)
        self.prerelease = prerelease?.isEmpty == true ? nil : prerelease
    }

    public init?(parsing raw: String) {
        var cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if cleaned.hasPrefix("v") || cleaned.hasPrefix("V") {
            cleaned.removeFirst()
        }
        // Strip build metadata (+sha)
        if let plusIdx = cleaned.firstIndex(of: "+") {
            cleaned = String(cleaned[..<plusIdx])
        }
        var pre: String? = nil
        if let dashIdx = cleaned.firstIndex(of: "-") {
            pre = String(cleaned[cleaned.index(after: dashIdx)...])
            cleaned = String(cleaned[..<dashIdx])
        }
        let parts = cleaned.split(separator: ".").map(String.init)
        guard !parts.isEmpty, parts.count <= 3 else { return nil }
        guard let maj = Int(parts[0]) else { return nil }
        let min = parts.count >= 2 ? Int(parts[1]) : 0
        let pat = parts.count >= 3 ? Int(parts[2]) : 0
        guard let minVal = min, let patVal = pat else { return nil }
        self.init(major: maj, minor: minVal, patch: patVal, prerelease: pre)
    }

    public var description: String {
        if let prerelease {
            return "\(major).\(minor).\(patch)-\(prerelease)"
        }
        return "\(major).\(minor).\(patch)"
    }

    public static func < (lhs: SemanticVersion, rhs: SemanticVersion) -> Bool {
        if lhs.major != rhs.major { return lhs.major < rhs.major }
        if lhs.minor != rhs.minor { return lhs.minor < rhs.minor }
        if lhs.patch != rhs.patch { return lhs.patch < rhs.patch }
        switch (lhs.prerelease, rhs.prerelease) {
        case (nil, nil): return false
        case (nil, .some): return false
        case (.some, nil): return true
        case (.some(let l), .some(let r)): return l.localizedStandardCompare(r) == .orderedAscending
        }
    }
}

public struct UpdateAssetInfo: Codable, Equatable, Sendable {
    public let url: String
    public let sha256: String

    public init(url: String, sha256: String) {
        self.url = url
        self.sha256 = sha256
    }

    public var isTrustedAndValid: Bool {
        AppUpdateConstants.isTrustedDownloadURL(url) && AppUpdateConstants.isValidSHA256Hex(sha256)
    }
}

public struct AppUpdateManifest: Codable, Equatable, Sendable {
    public let version: String
    public let tag: String?
    public let publishedAt: String?
    public let notes: String?
    public let releaseUrl: String?
    public let macosArm64: UpdateAssetInfo?
    public let windowsX64: UpdateAssetInfo?

    enum CodingKeys: String, CodingKey {
        case version
        case tag
        case publishedAt
        case notes
        case releaseUrl
        case macosArm64 = "macos_arm64"
        case windowsX64 = "windows_x64"
    }

    public init(
        version: String,
        tag: String? = nil,
        publishedAt: String? = nil,
        notes: String? = nil,
        releaseUrl: String? = nil,
        macosArm64: UpdateAssetInfo? = nil,
        windowsX64: UpdateAssetInfo? = nil
    ) {
        self.version = version
        self.tag = tag
        self.publishedAt = publishedAt
        self.notes = notes
        self.releaseUrl = releaseUrl
        self.macosArm64 = macosArm64
        self.windowsX64 = windowsX64
    }

    public var semanticVersion: SemanticVersion? {
        SemanticVersion(parsing: version)
    }

    public func isNewerThan(currentVersion: String) -> Bool {
        guard let remote = semanticVersion,
              let local = SemanticVersion(parsing: currentVersion) else {
            return false
        }
        return remote > local
    }
}
