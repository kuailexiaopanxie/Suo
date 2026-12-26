using System.ComponentModel;
using System.Diagnostics;
using System.IO;
using System.IO.Compression;
using System.Net.Http;
using System.Reflection;
using System.Security.Cryptography;
using System.Text.Json;
using Microsoft.Win32;
using SesameCore;

namespace SesameApp;

public enum UpdatePhaseKind
{
    Idle,
    Checking,
    UpToDate,
    Available,
    Downloading,
    Installing,
    Failed
}

public sealed record AppUpdateState(
    UpdatePhaseKind Kind,
    AppUpdateManifest? Manifest = null,
    double Progress = 0.0,
    double BytesPerSecond = 0.0,
    string Message = "",
    DateTime? CheckedAtLocal = null);

/// <summary>
/// Native Windows updater powered by GitHub Releases `update-manifest.json`:
/// - Strict HTTPS GitHub host allowlist + SHA-256 verification before extraction/execution
/// - Inno Setup installations / Mode A: downloads verified `OpenSesame-Setup-x64.exe` and runs `/VERYSILENT` in-place upgrade
/// - Mode B portable zip fallback: zero-UAC atomic `SesameApp.exe` replacement + automatic relaunch
/// </summary>
public sealed class AppUpdateManager : IDisposable
{
    private const string PrefKeyPath = @"Software\OpenSesame";
    private const string AutoCheckValueName = "AutoCheckUpdates";
    private const string LastAutoCheckValueName = "LastAutoCheckUnix";
    private const string InstalledViaSetupValueName = "InstalledViaSetup";
    private const long StartupDedupSeconds = 30 * 60;
    private static readonly TimeSpan PeriodicCheckInterval = TimeSpan.FromHours(4);

    private readonly HttpClient _http;
    private readonly SemaphoreSlim _opLock = new(1, 1);
    private System.Threading.Timer? _periodicTimer;

    public string CurrentVersion { get; }
    public AppUpdateState State { get; private set; } = new(UpdatePhaseKind.Idle);

    public event Action<AppUpdateState>? StateChanged;

    public AppUpdateManager()
    {
        CurrentVersion = ReadCurrentVersion();
        _http = new HttpClient { Timeout = TimeSpan.FromMinutes(3) };
        _http.DefaultRequestHeaders.UserAgent.ParseAdd($"OpenSesame-Windows/{CurrentVersion}");
    }

    public bool AutoCheckEnabled
    {
        get
        {
            try
            {
                using var key = Registry.CurrentUser.OpenSubKey(PrefKeyPath, false);
                return key?.GetValue(AutoCheckValueName) is int i ? i != 0 : true;
            }
            catch { return true; }
        }
        set
        {
            try
            {
                using var key = Registry.CurrentUser.CreateSubKey(PrefKeyPath, true);
                key?.SetValue(AutoCheckValueName, value ? 1 : 0, RegistryValueKind.DWord);
            }
            catch { }
        }
    }

    public bool IsBusy => State.Kind is UpdatePhaseKind.Checking or UpdatePhaseKind.Downloading or UpdatePhaseKind.Installing;

    public void ScheduleStartupCheckIfNeeded()
    {
        if (!AutoCheckEnabled) return;
        _periodicTimer ??= new System.Threading.Timer(
            state => { if (AutoCheckEnabled && !IsBusy) _ = CheckForUpdatesAsync(userInitiated: false); },
            null,
            PeriodicCheckInterval,
            PeriodicCheckInterval);

        long lastUnix = ReadLastAutoCheckUnix();
        long nowUnix = DateTimeOffset.UtcNow.ToUnixTimeSeconds();
        if (lastUnix > 0 && nowUnix - lastUnix < StartupDedupSeconds) return;

        _ = Task.Run(async () =>
        {
            await Task.Delay(TimeSpan.FromSeconds(8));
            if (AutoCheckEnabled)
            {
                await CheckForUpdatesAsync(userInitiated: false);
            }
        });
    }

    public async Task CheckForUpdatesAsync(bool userInitiated)
    {
        if (!await _opLock.WaitAsync(0)) return;
        try
        {
            if (userInitiated)
            {
                SetState(new AppUpdateState(UpdatePhaseKind.Checking, Message: "正在检查 GitHub 最新版本..."));
            }

            using var req = new HttpRequestMessage(HttpMethod.Get, AppUpdateConstants.ManifestUrl);
            using var resp = await _http.SendAsync(req, HttpCompletionOption.ResponseHeadersRead);
            if (!resp.IsSuccessStatusCode)
            {
                if (userInitiated)
                    SetState(new AppUpdateState(UpdatePhaseKind.Failed, Message: $"检查更新失败（HTTP {(int)resp.StatusCode}）"));
                return;
            }

            await using var stream = await resp.Content.ReadAsStreamAsync();
            var manifest = await JsonSerializer.DeserializeAsync<AppUpdateManifest>(stream);
            SaveLastAutoCheckUnix(DateTimeOffset.UtcNow.ToUnixTimeSeconds());

            if (manifest is not null &&
                manifest.IsNewerThan(CurrentVersion) &&
                (manifest.WindowsX64Installer is { IsTrustedAndValid: true } || manifest.WindowsX64 is { IsTrustedAndValid: true }))
            {
                SetState(new AppUpdateState(
                    UpdatePhaseKind.Available,
                    Manifest: manifest,
                    Message: BuildAvailableMessage(manifest)));
            }
            else if (userInitiated)
            {
                SetState(new AppUpdateState(
                    UpdatePhaseKind.UpToDate,
                    CheckedAtLocal: DateTime.Now,
                    Message: $"已是最新版本（{DateTime.Now:HH:mm} 已检查）"));
            }
        }
        catch (Exception ex)
        {
            if (userInitiated)
            {
                SetState(new AppUpdateState(UpdatePhaseKind.Failed, Message: $"检查更新失败：{FriendlyError(ex)}"));
            }
        }
        finally
        {
            _opLock.Release();
        }
    }

    public void OpenReleasesPage()
    {
        string url = State.Manifest?.ReleaseUrl ?? AppUpdateConstants.ReleasesPageUrl;
        try
        {
            Process.Start(new ProcessStartInfo(url) { UseShellExecute = true });
        }
        catch { }
    }

    public async Task DownloadAndInstallAsync(bool isModeAInstalled, Action requestAppExit)
    {
        var manifest = State.Manifest;
        bool installedViaSetup = IsInstalledViaSetup();
        bool useInstallerExe = (installedViaSetup || isModeAInstalled)
            && manifest?.WindowsX64Installer is { IsTrustedAndValid: true };
        var asset = useInstallerExe ? manifest?.WindowsX64Installer : manifest?.WindowsX64;
        if (manifest is null || asset is null || !asset.IsTrustedAndValid)
        {
            SetState(new AppUpdateState(UpdatePhaseKind.Failed, Message: "更新包信息无效或来源不受信任"));
            return;
        }

        if (!await _opLock.WaitAsync(0)) return;
        string workDir = Path.Combine(Path.GetTempPath(), $"OpenSesameUpdate_{Guid.NewGuid():N}");
        try
        {
            Directory.CreateDirectory(workDir);
            string downloadName = useInstallerExe ? "OpenSesame-Setup-x64.exe" : "OpenSesame-Windows-x64.zip";
            string downloadPath = Path.Combine(workDir, downloadName);

            SetState(new AppUpdateState(UpdatePhaseKind.Downloading, manifest, 0.0, 0.0, $"正在下载 v{manifest.Version}（0%）..."));
            await DownloadWithProgressAsync(asset.Url, downloadPath, (pct, bps) =>
            {
                string sp = FormatSpeed(bps);
                string tail = string.IsNullOrEmpty(sp) ? "" : $" · {sp}";
                SetState(new AppUpdateState(
                    UpdatePhaseKind.Downloading,
                    manifest,
                    pct,
                    bps,
                    $"正在下载 v{manifest.Version}（{(int)(pct * 100)}%{tail}）..."));
            });

            SetState(new AppUpdateState(UpdatePhaseKind.Installing, manifest, 1.0, 0.0, $"正在校验 SHA-256 并准备升级 v{manifest.Version}..."));

            string actualHash;
            await using (var fs = File.OpenRead(downloadPath))
            {
                byte[] hashBytes = await SHA256.HashDataAsync(fs);
                actualHash = Convert.ToHexString(hashBytes).ToLowerInvariant();
            }

            if (!string.Equals(actualHash, asset.Sha256.Trim(), StringComparison.OrdinalIgnoreCase))
            {
                TryDeleteDirectory(workDir);
                SetState(new AppUpdateState(UpdatePhaseKind.Failed, manifest, Message: "更新包 SHA-256 校验失败，已拒绝安装"));
                return;
            }

            if (useInstallerExe)
            {
                string typeArg = isModeAInstalled ? " /TYPE=mode_a" : "";
                try
                {
                    var psi = new ProcessStartInfo
                    {
                        FileName = downloadPath,
                        Arguments = $"/VERYSILENT /SUPPRESSMSGBOXES /NORESTART /CLOSEAPPLICATIONS /SP-{typeArg}",
                        UseShellExecute = true,
                        Verb = "runas"
                    };
                    Process.Start(psi);
                }
                catch (Win32Exception)
                {
                    TryDeleteDirectory(workDir);
                    SetState(new AppUpdateState(UpdatePhaseKind.Available, manifest, Message: "未获得管理员授权，安装升级已取消"));
                    return;
                }

                requestAppExit();
                return;
            }

            string extractDir = Path.Combine(workDir, "extracted");
            ZipFile.ExtractToDirectory(downloadPath, extractDir, overwriteFiles: true);

            if (isModeAInstalled)
            {
                string installScript = Path.Combine(extractDir, "scripts", "install_mode_a.ps1");
                if (!File.Exists(installScript))
                {
                    TryDeleteDirectory(workDir);
                    SetState(new AppUpdateState(UpdatePhaseKind.Failed, manifest, Message: "更新包缺少模式 A 升级脚本"));
                    return;
                }

                try
                {
                    var psi = new ProcessStartInfo
                    {
                        FileName = "powershell.exe",
                        Arguments = $"-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File \"{installScript}\" -Silent",
                        UseShellExecute = true,
                        Verb = "runas"
                    };
                    Process.Start(psi);
                }
                catch (Win32Exception)
                {
                    TryDeleteDirectory(workDir);
                    SetState(new AppUpdateState(UpdatePhaseKind.Available, manifest, Message: "未获得管理员授权，模式 A 升级已取消"));
                    return;
                }

                requestAppExit();
                return;
            }

            // Mode B portable zero-UAC in-place replacement
            string newExe = Path.Combine(extractDir, "SesameApp.exe");
            string currentExe = Environment.ProcessPath ?? "";
            if (!File.Exists(newExe) || string.IsNullOrWhiteSpace(currentExe))
            {
                TryDeleteDirectory(workDir);
                SetState(new AppUpdateState(UpdatePhaseKind.Failed, manifest, Message: "更新包内缺少 SesameApp.exe"));
                return;
            }

            string swapScript = Path.Combine(workDir, "apply_mode_b.cmd");
            string batContent = """
                @echo off
                setlocal
                set "OLD_PID=%~1"
                set "SRC_EXE=%~2"
                set "DST_EXE=%~3"
                set "WORK_DIR=%~4"
                set /a TRIES=0
                :wait_exit
                tasklist /FI "PID eq %OLD_PID%" 2>NUL | find /I "%OLD_PID%" >NUL
                if not errorlevel 1 (
                  set /a TRIES+=1
                  if %TRIES% LSS 30 (
                    timeout /t 1 /nobreak >NUL
                    goto wait_exit
                  )
                )
                set /a COPY_TRIES=0
                :copy_retry
                copy /Y "%SRC_EXE%" "%DST_EXE%" >NUL 2>&1
                if errorlevel 1 (
                  set /a COPY_TRIES+=1
                  if %COPY_TRIES% LSS 10 (
                    timeout /t 1 /nobreak >NUL
                    goto copy_retry
                  )
                )
                start "" "%DST_EXE%"
                rmdir /S /Q "%WORK_DIR%" >NUL 2>&1
                endlocal
                """;
            await File.WriteAllTextAsync(swapScript, batContent.Replace("\n", "\r\n"));

            Process.Start(new ProcessStartInfo
            {
                FileName = "cmd.exe",
                Arguments = $"/c \"\"{swapScript}\" {Environment.ProcessId} \"{newExe}\" \"{currentExe}\" \"{workDir}\"\"",
                CreateNoWindow = true,
                UseShellExecute = false
            });

            requestAppExit();
        }
        catch (Exception ex)
        {
            TryDeleteDirectory(workDir);
            SetState(new AppUpdateState(UpdatePhaseKind.Failed, manifest, Message: $"更新失败：{FriendlyError(ex)}"));
        }
        finally
        {
            _opLock.Release();
        }
    }

    public static string FormatSpeed(double bytesPerSecond)
    {
        if (bytesPerSecond >= 1_048_576.0) return $"{bytesPerSecond / 1_048_576.0:0.0} MB/s";
        if (bytesPerSecond >= 1024.0) return $"{bytesPerSecond / 1024.0:0} KB/s";
        if (bytesPerSecond > 0) return $"{bytesPerSecond:0} B/s";
        return "";
    }

    private async Task DownloadWithProgressAsync(string url, string destination, Action<double, double> onProgress)
    {
        using var resp = await _http.GetAsync(url, HttpCompletionOption.ResponseHeadersRead);
        resp.EnsureSuccessStatusCode();

        long totalBytes = resp.Content.Headers.ContentLength ?? -1L;
        await using var input = await resp.Content.ReadAsStreamAsync();
        await using var output = File.Create(destination);

        byte[] buffer = new byte[65_536];
        long received = 0;
        long lastBytes = 0;
        double lastReported = -1.0;
        double smoothedBps = 0.0;
        var sw = Stopwatch.StartNew();
        double lastSec = 0.0;

        while (true)
        {
            int n = await input.ReadAsync(buffer);
            if (n <= 0) break;
            await output.WriteAsync(buffer.AsMemory(0, n));
            received += n;
            if (totalBytes > 0)
            {
                double nowSec = sw.Elapsed.TotalSeconds;
                double dt = nowSec - lastSec;
                double pct = Math.Min(0.99, (double)received / totalBytes);
                if (pct - lastReported >= 0.02 || dt >= 0.25)
                {
                    if (dt > 0.05)
                    {
                        double inst = (received - lastBytes) / dt;
                        smoothedBps = smoothedBps > 0 ? (smoothedBps * 0.65 + inst * 0.35) : inst;
                        lastSec = nowSec;
                        lastBytes = received;
                    }
                    lastReported = pct;
                    onProgress(pct, smoothedBps);
                }
            }
        }
        onProgress(1.0, smoothedBps);
    }

    private void SetState(AppUpdateState state)
    {
        State = state;
        StateChanged?.Invoke(state);
    }

    private static string BuildAvailableMessage(AppUpdateManifest manifest)
    {
        string note = (manifest.Notes ?? "").Trim();
        return string.IsNullOrEmpty(note)
            ? $"发现新版本 v{manifest.Version}"
            : $"发现新版本 v{manifest.Version} · {note}";
    }

    private static bool IsInstalledViaSetup()
    {
        try
        {
            using var key = Registry.LocalMachine.OpenSubKey(PrefKeyPath, false);
            return key?.GetValue(InstalledViaSetupValueName) is int flag && flag != 0;
        }
        catch { return false; }
    }

    private static string ReadCurrentVersion()
    {
        var attr = Assembly.GetExecutingAssembly().GetCustomAttribute<AssemblyInformationalVersionAttribute>();
        string raw = attr?.InformationalVersion ?? Assembly.GetExecutingAssembly().GetName().Version?.ToString(3) ?? "1.0.0";
        int plus = raw.IndexOf('+');
        if (plus >= 0) raw = raw[..plus];
        return string.IsNullOrWhiteSpace(raw) ? "1.0.0" : raw.Trim();
    }

    private static long ReadLastAutoCheckUnix()
    {
        try
        {
            using var key = Registry.CurrentUser.OpenSubKey(PrefKeyPath, false);
            var val = key?.GetValue(LastAutoCheckValueName);
            return val is long l ? l : (val is string s && long.TryParse(s, out long parsed) ? parsed : 0);
        }
        catch { return 0; }
    }

    private static void SaveLastAutoCheckUnix(long unix)
    {
        try
        {
            using var key = Registry.CurrentUser.CreateSubKey(PrefKeyPath, true);
            key?.SetValue(LastAutoCheckValueName, unix, RegistryValueKind.QWord);
        }
        catch { }
    }

    private static string FriendlyError(Exception ex) => ex switch
    {
        TaskCanceledException => "连接 GitHub 超时，请稍后重试",
        HttpRequestException => "无法连接 GitHub，请检查网络后重试",
        _ => ex.Message
    };

    private static void TryDeleteDirectory(string path)
    {
        try { if (Directory.Exists(path)) Directory.Delete(path, true); } catch { }
    }

    public void Dispose()
    {
        _periodicTimer?.Dispose();
        _http.Dispose();
        _opLock.Dispose();
    }
}
