using System.Text.Json.Serialization;

namespace SesameCore;

public static class AppUpdateConstants
{
    public const string ManifestUrl = "https://github.com/kuailexiaopanxie/Suo/releases/latest/download/update-manifest.json";
    public const string ReleasesPageUrl = "https://github.com/kuailexiaopanxie/Suo/releases";

    public static bool IsTrustedDownloadUrl(string? urlString)
    {
        if (string.IsNullOrWhiteSpace(urlString)) return false;
        if (!Uri.TryCreate(urlString, UriKind.Absolute, out var uri)) return false;
        if (!string.Equals(uri.Scheme, "https", StringComparison.OrdinalIgnoreCase)) return false;
        var host = uri.Host.ToLowerInvariant();
        return host == "github.com"
            || host.EndsWith(".github.com", StringComparison.Ordinal)
            || host == "githubusercontent.com"
            || host.EndsWith(".githubusercontent.com", StringComparison.Ordinal);
    }

    public static bool IsValidSha256Hex(string? hex)
    {
        if (string.IsNullOrWhiteSpace(hex)) return false;
        var trimmed = hex.Trim();
        if (trimmed.Length != 64) return false;
        foreach (char c in trimmed)
        {
            bool isHex = (c >= '0' && c <= '9') || (c >= 'a' && c <= 'f') || (c >= 'A' && c <= 'F');
            if (!isHex) return false;
        }
        return true;
    }
}

public readonly record struct SemanticVersion(int Major, int Minor, int Patch, string? Prerelease = null)
    : IComparable<SemanticVersion>
{
    public static bool TryParse(string? raw, out SemanticVersion result)
    {
        result = default;
        if (string.IsNullOrWhiteSpace(raw)) return false;

        string cleaned = raw.Trim();
        if (cleaned.StartsWith('v') || cleaned.StartsWith('V'))
            cleaned = cleaned[1..];

        int plusIdx = cleaned.IndexOf('+');
        if (plusIdx >= 0) cleaned = cleaned[..plusIdx];

        string? prerelease = null;
        int dashIdx = cleaned.IndexOf('-');
        if (dashIdx >= 0)
        {
            prerelease = cleaned[(dashIdx + 1)..];
            if (string.IsNullOrEmpty(prerelease)) prerelease = null;
            cleaned = cleaned[..dashIdx];
        }

        var parts = cleaned.Split('.', StringSplitOptions.RemoveEmptyEntries);
        if (parts.Length < 1 || parts.Length > 3) return false;
        if (!int.TryParse(parts[0], out int maj) || maj < 0) return false;
        int min = 0, pat = 0;
        if (parts.Length >= 2 && (!int.TryParse(parts[1], out min) || min < 0)) return false;
        if (parts.Length >= 3 && (!int.TryParse(parts[2], out pat) || pat < 0)) return false;

        result = new SemanticVersion(maj, min, pat, prerelease);
        return true;
    }

    public int CompareTo(SemanticVersion other)
    {
        int c = Major.CompareTo(other.Major);
        if (c != 0) return c;
        c = Minor.CompareTo(other.Minor);
        if (c != 0) return c;
        c = Patch.CompareTo(other.Patch);
        if (c != 0) return c;

        if (Prerelease is null && other.Prerelease is null) return 0;
        if (Prerelease is null) return 1;
        if (other.Prerelease is null) return -1;
        return string.Compare(Prerelease, other.Prerelease, StringComparison.OrdinalIgnoreCase);
    }

    public static bool operator >(SemanticVersion a, SemanticVersion b) => a.CompareTo(b) > 0;
    public static bool operator <(SemanticVersion a, SemanticVersion b) => a.CompareTo(b) < 0;

    public override string ToString() =>
        Prerelease is null ? $"{Major}.{Minor}.{Patch}" : $"{Major}.{Minor}.{Patch}-{Prerelease}";
}

public sealed record UpdateAssetInfo
{
    [JsonPropertyName("url")]
    public string Url { get; init; } = "";

    [JsonPropertyName("sha256")]
    public string Sha256 { get; init; } = "";

    [JsonIgnore]
    public bool IsTrustedAndValid =>
        AppUpdateConstants.IsTrustedDownloadUrl(Url) && AppUpdateConstants.IsValidSha256Hex(Sha256);
}

public sealed record AppUpdateManifest
{
    [JsonPropertyName("version")]
    public string Version { get; init; } = "";

    [JsonPropertyName("tag")]
    public string? Tag { get; init; }

    [JsonPropertyName("publishedAt")]
    public string? PublishedAt { get; init; }

    [JsonPropertyName("notes")]
    public string? Notes { get; init; }

    [JsonPropertyName("releaseUrl")]
    public string? ReleaseUrl { get; init; }

    [JsonPropertyName("macos_arm64")]
    public UpdateAssetInfo? MacosArm64 { get; init; }

    [JsonPropertyName("windows_x64")]
    public UpdateAssetInfo? WindowsX64 { get; init; }

    [JsonPropertyName("windows_x64_installer")]
    public UpdateAssetInfo? WindowsX64Installer { get; init; }

    public bool IsNewerThan(string currentVersion)
    {
        return SemanticVersion.TryParse(Version, out var remote)
            && SemanticVersion.TryParse(currentVersion, out var local)
            && remote > local;
    }
}
