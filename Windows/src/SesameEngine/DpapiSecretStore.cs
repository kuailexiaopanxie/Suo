using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using SesameCore;

namespace SesameEngine;

public sealed record StoredWindowsCredential(string Domain, string Username, string Password);

/// <summary>
/// Encrypts and persists the 32-byte Companion HMAC secret, Windows login credential, and config locally
/// using Windows DPAPI (ProtectedData). Secrets NEVER leave the Windows machine and are NEVER sent to iPhone.
/// </summary>
public sealed class DpapiSecretStore
{
    private static readonly byte[] CompanionEntropy = Encoding.UTF8.GetBytes("OpenSesame.Win.CompanionSecret.v1");
    private static readonly byte[] LoginCredEntropy = Encoding.UTF8.GetBytes("OpenSesame.Win.LoginCredential.v1");

    private readonly string _baseDir;
    private readonly DataProtectionScope _scope;

    public DpapiSecretStore(bool machineWideServiceStorage)
    {
        if (machineWideServiceStorage)
        {
            _baseDir = Path.Combine(
                Environment.GetFolderPath(Environment.SpecialFolder.CommonApplicationData),
                "OpenSesame");
            _scope = DataProtectionScope.LocalMachine;
        }
        else
        {
            _baseDir = Path.Combine(
                Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData),
                "OpenSesame");
            _scope = DataProtectionScope.CurrentUser;
        }
        Directory.CreateDirectory(_baseDir);
    }

    private string ConfigPath => Path.Combine(_baseDir, "config.json");
    private string CompanionSecretPath => Path.Combine(_baseDir, "companion.dpapi");
    private string WindowsCredPath => Path.Combine(_baseDir, "winlogon.dpapi");

    public ProximityConfig LoadConfig()
    {
        try
        {
            if (File.Exists(ConfigPath))
            {
                var json = File.ReadAllText(ConfigPath, Encoding.UTF8);
                var cfg = JsonSerializer.Deserialize<ProximityConfig>(json);
                if (cfg is not null)
                {
                    cfg.HasCompanionSecret = HasCompanionSecret();
                    cfg.EnforceHysteresis();
                    return cfg;
                }
            }
        }
        catch
        {
            // Fallback to clean defaults on corrupt JSON
        }

        return new ProximityConfig
        {
            HasCompanionSecret = HasCompanionSecret()
        };
    }

    public void SaveConfig(ProximityConfig config)
    {
        config.EnforceHysteresis();
        var json = JsonSerializer.Serialize(config, new JsonSerializerOptions { WriteIndented = true });
        var tmp = ConfigPath + ".tmp";
        File.WriteAllText(tmp, json, Encoding.UTF8);
        File.Move(tmp, ConfigPath, overwrite: true);
    }

    public bool HasCompanionSecret() => File.Exists(CompanionSecretPath);

    public void SaveCompanionSecret(byte[] secret)
    {
        if (secret.Length != 32)
            throw new ArgumentException("Companion secret must be exactly 32 bytes.", nameof(secret));

        var encrypted = ProtectedData.Protect(secret, CompanionEntropy, _scope);
        File.WriteAllBytes(CompanionSecretPath, encrypted);
    }

    public byte[]? ReadCompanionSecret()
    {
        if (!File.Exists(CompanionSecretPath)) return null;
        try
        {
            var encrypted = File.ReadAllBytes(CompanionSecretPath);
            var plain = ProtectedData.Unprotect(encrypted, CompanionEntropy, _scope);
            return plain.Length == 32 ? plain : null;
        }
        catch
        {
            return null;
        }
    }

    public void DeleteCompanionSecret()
    {
        try
        {
            if (File.Exists(CompanionSecretPath)) File.Delete(CompanionSecretPath);
        }
        catch { }
    }

    public bool HasWindowsCredential() => File.Exists(WindowsCredPath);

    public void SaveWindowsCredential(string domain, string username, string password)
    {
        if (string.IsNullOrWhiteSpace(username))
            throw new ArgumentException("Username cannot be empty.", nameof(username));
        if (string.IsNullOrEmpty(password))
            throw new ArgumentException("Password cannot be empty.", nameof(password));

        var payload = new StoredWindowsCredential(domain.Trim(), username.Trim(), password);
        var raw = Encoding.UTF8.GetBytes(JsonSerializer.Serialize(payload));
        try
        {
            var encrypted = ProtectedData.Protect(raw, LoginCredEntropy, _scope);
            File.WriteAllBytes(WindowsCredPath, encrypted);
        }
        finally
        {
            CryptographicOperations.ZeroMemory(raw);
        }
    }

    public StoredWindowsCredential? ReadWindowsCredential()
    {
        if (!File.Exists(WindowsCredPath)) return null;
        byte[]? plain = null;
        try
        {
            var encrypted = File.ReadAllBytes(WindowsCredPath);
            plain = ProtectedData.Unprotect(encrypted, LoginCredEntropy, _scope);
            var json = Encoding.UTF8.GetString(plain);
            return JsonSerializer.Deserialize<StoredWindowsCredential>(json);
        }
        catch
        {
            return null;
        }
        finally
        {
            if (plain is not null) CryptographicOperations.ZeroMemory(plain);
        }
    }

    public string ReadStoredWindowsAccountDisplay()
    {
        var cred = ReadWindowsCredential();
        if (cred is null) return "";
        return string.IsNullOrEmpty(cred.Domain) ? cred.Username : $"{cred.Domain}\\{cred.Username}";
    }

    public void DeleteWindowsCredential()
    {
        try
        {
            if (File.Exists(WindowsCredPath)) File.Delete(WindowsCredPath);
        }
        catch { }
    }
}
