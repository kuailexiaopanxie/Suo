using System.Runtime.InteropServices;
using Microsoft.Win32;

namespace SesameEngine;

/// <summary>
/// Windows 10/11 laptop power, lid (clamshell), display wake/sleep, HID idle, lock state,
/// fullscreen/meeting guard, and Credential Provider registration checker.
/// </summary>
public sealed class WindowsLaptopPowerAndSessionMonitor : IDisposable
{
    public const string CredentialProviderClsid = "{7A4C2B10-5E61-4F3B-9D8E-3B2E1A9F4D01}";

    private readonly object _powerGate = new();
    private IntPtr _powerRequestHandle = IntPtr.Zero;
    private bool _hasActiveStandbyAssertion;
    private Timer? _standbyReleaseTimer;
    private bool _isLidClosed;
    private volatile int _scmSessionLockedHint = -1; // -1 unknown, 0 unlocked, 1 locked

    public bool IsLidClosed => _isLidClosed;

    public void SetScmSessionLockedHint(bool locked)
    {
        _scmSessionLockedHint = locked ? 1 : 0;
    }

    public void UpdateLidClosedState(bool closed)
    {
        _isLidClosed = closed;
        if (IsUndockedClamshellClosed())
        {
            ReleaseStandbyAssertion();
        }
    }

    /// <summary>Checks whether Mode A Credential Provider COM DLL is registered in HKLM.</summary>
    public bool IsCredentialProviderRegistered()
    {
        try
        {
            using var key = Registry.LocalMachine.OpenSubKey(
                $@"SOFTWARE\Microsoft\Windows\CurrentVersion\Authentication\Credential Providers\{CredentialProviderClsid}");
            return key is not null;
        }
        catch
        {
            return false;
        }
    }

    /// <summary>
    /// Parallel HID idle time.
    /// - Interactive user mode (Mode B): Win32 GetLastInputInfo.
    /// - Session-0 Service mode (Mode A): WTSQuerySessionInformation(WTSSessionInfoEx) LastInputTime vs CurrentTime.
    /// </summary>
    public double GetHidIdleSeconds(bool runningInSystemService = false)
    {
        if (runningInSystemService && TryQueryActiveConsoleSessionInfo(out var wtsInfo))
        {
            if (wtsInfo.CurrentTime > 0 && wtsInfo.LastInputTime > 0 && wtsInfo.CurrentTime >= wtsInfo.LastInputTime)
            {
                return (wtsInfo.CurrentTime - wtsInfo.LastInputTime) / 10_000_000.0;
            }
        }

        var info = new LASTINPUTINFO { cbSize = (uint)Marshal.SizeOf<LASTINPUTINFO>() };
        if (!GetLastInputInfo(ref info))
            return 9999.0;

        uint tickCount = unchecked((uint)Environment.TickCount);
        uint elapsedMs = unchecked(tickCount - info.dwTime);
        return elapsedMs / 1000.0;
    }

    private static bool TryQueryActiveConsoleSessionInfo(out WTSINFOEX_LEVEL1 level1)
    {
        level1 = default;
        try
        {
            uint sessionId = WTSGetActiveConsoleSessionId();
            if (sessionId == 0xFFFFFFFF) return false;

            if (WTSQuerySessionInformation(IntPtr.Zero, sessionId, WTS_INFO_CLASS.WTSSessionInfoEx, out IntPtr buffer, out uint bytesReturned)
                && buffer != IntPtr.Zero && bytesReturned >= Marshal.SizeOf<WTSINFOEX>())
            {
                try
                {
                    var ex = Marshal.PtrToStructure<WTSINFOEX>(buffer);
                    if (ex.Level == 1)
                    {
                        level1 = ex.Data.WTSInfoExLevel1;
                        return true;
                    }
                }
                finally
                {
                    WTSFreeMemory(buffer);
                }
            }
        }
        catch { }
        return false;
    }

    /// <summary>
    /// Detects if the active console session is locked. Works cleanly in both interactive User Session
    /// and Session 0 Windows Service via WTSQuerySessionInformation(WTSSessionInfoEx) + SCM fallback.
    /// </summary>
    public bool IsActiveSessionLocked(bool runningInSystemService = false)
    {
        if (TryQueryActiveConsoleSessionInfo(out var wtsInfo))
        {
            // WTS_SESSIONSTATE_LOCK == 0, WTS_SESSIONSTATE_UNLOCK == 1, WTS_SESSIONSTATE_UNKNOWN == -1
            if (wtsInfo.SessionFlags == 0) return true;
            if (wtsInfo.SessionFlags == 1) return false;
            int hint = _scmSessionLockedHint;
            if (hint >= 0) return hint == 1;
            return false;
        }

        if (runningInSystemService)
        {
            int hint = _scmSessionLockedHint;
            if (hint >= 0) return hint == 1;
            return false;
        }

        // Fallback for interactive user session
        IntPtr hDesktop = OpenInputDesktop(0, false, DESKTOP_READOBJECTS);
        if (hDesktop == IntPtr.Zero) return true;
        try
        {
            var sb = new System.Text.StringBuilder(128);
            if (GetUserObjectInformation(hDesktop, UOI_NAME, sb, (uint)sb.Capacity * 2, out _))
            {
                return !string.Equals(sb.ToString(), "Default", StringComparison.OrdinalIgnoreCase);
            }
            return false;
        }
        finally
        {
            CloseDesktop(hDesktop);
        }
    }

    /// <summary>
    /// Detects fullscreen video, presentations, D3D games, or busy meeting notifications
    /// via SHQueryUserNotificationState so auto-lock won't interrupt meetings or movies.
    /// </summary>
    public string? GetActiveMeetingOrFullscreenBlocker()
    {
        try
        {
            if (SHQueryUserNotificationState(out QUERY_USER_NOTIFICATION_STATE state) == 0)
            {
                return state switch
                {
                    QUERY_USER_NOTIFICATION_STATE.QUNS_BUSY => "全屏播放 / 演示中",
                    QUERY_USER_NOTIFICATION_STATE.QUNS_RUNNING_D3D_FULL_SCREEN => "全屏应用 / 游戏",
                    QUERY_USER_NOTIFICATION_STATE.QUNS_PRESENTATION_MODE => "演示模式",
                    _ => null
                };
            }
        }
        catch { }
        return null;
    }

    /// <summary>AC vs Battery laptop power query via GetSystemPowerStatus.</summary>
    public (bool OnAcPower, int BatteryPercent) GetPowerStatus()
    {
        if (GetSystemPowerStatus(out SYSTEM_POWER_STATUS s))
        {
            bool ac = s.ACLineStatus == 1;
            int pct = s.BatteryLifePercent <= 100 ? s.BatteryLifePercent : 100;
            return (ac, pct);
        }
        return (true, 100);
    }

    public string GetPowerStatusBadge()
    {
        var (onAc, pct) = GetPowerStatus();
        if (onAc)
            return _hasActiveStandbyAssertion ? "电源常驻守候" : "外接电源";
        return _hasActiveStandbyAssertion ? $"电池浅休眠守候 ({pct}%)" : $"电池供电 ({pct}%)";
    }

    /// <summary>True when more than one active display (or an external display) is attached.</summary>
    public bool HasExternalDisplayConnected()
    {
        try
        {
            if (GetDisplayConfigBufferSizes(QDC_ONLY_ACTIVE_PATHS, out uint pathCount, out uint modeCount) == 0 && pathCount > 0)
            {
                // On laptops, >1 active display path or non-internal output implies docked mode
                return pathCount >= 2;
            }
        }
        catch { }
        return false;
    }

    public bool IsUndockedClamshellClosed()
    {
        if (!_isLidClosed) return false;
        var (onAc, _) = GetPowerStatus();
        if (onAc && HasExternalDisplayConnected()) return false;
        return true;
    }

    /// <summary>
    /// Holds PowerRequestSystemRequired while locked so Windows laptop keeps BLE listening for return:
    /// - AC power: held continuously until unlocked
    /// - Battery: held only for batteryStandbyMinutes (default 20m), released immediately on undocked lid close
    /// </summary>
    public void UpdateStandbyAssertionForLockedState(int batteryStandbyMinutes)
    {
        if (IsUndockedClamshellClosed())
        {
            ReleaseStandbyAssertion();
            return;
        }

        var (onAc, _) = GetPowerStatus();
        if (!onAc && batteryStandbyMinutes <= 0)
        {
            ReleaseStandbyAssertion();
            return;
        }

        AcquireStandbyAssertion(onAc
            ? "OpenSesame Proximity Unlock Standby (AC)"
            : $"OpenSesame Short Battery Standby ({batteryStandbyMinutes}m)");

        lock (_powerGate)
        {
            _standbyReleaseTimer?.Dispose();
            _standbyReleaseTimer = null;
            if (!onAc)
            {
                _standbyReleaseTimer = new Timer(_ => ReleaseStandbyAssertion(), null,
                    TimeSpan.FromMinutes(batteryStandbyMinutes), Timeout.InfiniteTimeSpan);
            }
        }
    }

    public void ReleaseStandbyAssertion()
    {
        lock (_powerGate)
        {
            _standbyReleaseTimer?.Dispose();
            _standbyReleaseTimer = null;
            if (_hasActiveStandbyAssertion && _powerRequestHandle != IntPtr.Zero)
            {
                PowerClearRequest(_powerRequestHandle, POWER_REQUEST_TYPE.PowerRequestSystemRequired);
                CloseHandle(_powerRequestHandle);
                _powerRequestHandle = IntPtr.Zero;
                _hasActiveStandbyAssertion = false;
            }
        }
    }

    private void AcquireStandbyAssertion(string reason)
    {
        lock (_powerGate)
        {
            if (_hasActiveStandbyAssertion) return;
            var ctx = new REASON_CONTEXT
            {
                Version = POWER_REQUEST_CONTEXT_VERSION,
                Flags = POWER_REQUEST_CONTEXT_SIMPLE_STRING,
                SimpleReasonString = reason
            };
            IntPtr h = PowerCreateRequest(ref ctx);
            if (h != IntPtr.Zero && h != new IntPtr(-1))
            {
                if (PowerSetRequest(h, POWER_REQUEST_TYPE.PowerRequestSystemRequired))
                {
                    _powerRequestHandle = h;
                    _hasActiveStandbyAssertion = true;
                }
                else
                {
                    CloseHandle(h);
                }
            }
        }
    }

    /// <summary>Locks current Windows workstation and optionally turns off the display.</summary>
    public void LockWorkstationAndSleepDisplay(bool sleepDisplay)
    {
        LockWorkStation();
        if (sleepDisplay)
        {
            _ = Task.Run(async () =>
            {
                await Task.Delay(550);
                SendMessageTimeout(HWND_BROADCAST, WM_SYSCOMMAND, (IntPtr)SC_MONITORPOWER, (IntPtr)2,
                    SMTO_ABORTIFHUNG, 1000, out _);
            });
        }
    }

    /// <summary>
    /// Locks the active console workstation from Session 0 (LocalSystem) via CreateProcessAsUser running
    /// rundll32.exe user32.dll,LockWorkStation so LogonUI enters true CPUS_UNLOCK_WORKSTATION state
    /// (preserving apps/audio and activating Mode A SesameCredProvider.dll). Falls back to WTSDisconnectSession.
    /// </summary>
    public void LockActiveConsoleWorkstationFromService()
    {
        uint sessionId = WTSGetActiveConsoleSessionId();
        if (sessionId == 0xFFFFFFFF) return;

        IntPtr userToken = IntPtr.Zero;
        try
        {
            if (WTSQueryUserToken(sessionId, out userToken) && userToken != IntPtr.Zero)
            {
                var si = new STARTUPINFO
                {
                    cb = Marshal.SizeOf<STARTUPINFO>(),
                    lpDesktop = @"winsta0\default"
                };
                string appPath = Path.Combine(Environment.SystemDirectory, "rundll32.exe");
                var cmdLine = new System.Text.StringBuilder("rundll32.exe user32.dll,LockWorkStation");

                if (CreateProcessAsUserW(
                    userToken,
                    appPath,
                    cmdLine,
                    IntPtr.Zero,
                    IntPtr.Zero,
                    false,
                    CREATE_NO_WINDOW,
                    IntPtr.Zero,
                    Environment.SystemDirectory,
                    ref si,
                    out PROCESS_INFORMATION pi))
                {
                    if (pi.hThread != IntPtr.Zero) CloseHandle(pi.hThread);
                    if (pi.hProcess != IntPtr.Zero) CloseHandle(pi.hProcess);
                    return;
                }
            }
        }
        catch { }
        finally
        {
            if (userToken != IntPtr.Zero) CloseHandle(userToken);
        }

        WTSDisconnectSession(IntPtr.Zero, sessionId, false);
    }

    /// <summary>Wakes sleeping laptop display cleanly from either User Session or Session-0 Service.</summary>
    public void WakeDisplay(bool runningInSystemService = false)
    {
        var ctx = new REASON_CONTEXT
        {
            Version = POWER_REQUEST_CONTEXT_VERSION,
            Flags = POWER_REQUEST_CONTEXT_SIMPLE_STRING,
            SimpleReasonString = "OpenSesame Proximity Return Display Wake"
        };
        IntPtr wakeHandle = PowerCreateRequest(ref ctx);
        if (wakeHandle != IntPtr.Zero && wakeHandle != new IntPtr(-1))
        {
            if (PowerSetRequest(wakeHandle, POWER_REQUEST_TYPE.PowerRequestDisplayRequired))
            {
                _ = Task.Run(async () =>
                {
                    await Task.Delay(3200);
                    PowerClearRequest(wakeHandle, POWER_REQUEST_TYPE.PowerRequestDisplayRequired);
                    CloseHandle(wakeHandle);
                });
            }
            else
            {
                CloseHandle(wakeHandle);
            }
        }

        SetThreadExecutionState(ES_DISPLAY_REQUIRED | ES_SYSTEM_REQUIRED);

        if (!runningInSystemService)
        {
            SendMessageTimeout(HWND_BROADCAST, WM_SYSCOMMAND, (IntPtr)SC_MONITORPOWER, (IntPtr)(-1),
                SMTO_ABORTIFHUNG, 1000, out _);

            var input = new INPUT
            {
                type = 0, // INPUT_MOUSE
                mi = new MOUSEINPUT { dx = 1, dy = 0, dwFlags = 0x0001 } // MOUSEEVENTF_MOVE
            };
            SendInput(1, [input], Marshal.SizeOf<INPUT>());
        }
    }

    public void Dispose()
    {
        ReleaseStandbyAssertion();
    }

    // MARK: - Win32 P/Invoke Definitions

    private const uint DESKTOP_READOBJECTS = 0x0001;
    private const int UOI_NAME = 2;
    private const uint QDC_ONLY_ACTIVE_PATHS = 0x00000002;
    private const uint POWER_REQUEST_CONTEXT_VERSION = 0;
    private const uint POWER_REQUEST_CONTEXT_SIMPLE_STRING = 0x00000001;
    private const uint ES_SYSTEM_REQUIRED = 0x00000001;
    private const uint ES_DISPLAY_REQUIRED = 0x00000002;
    private const uint WM_SYSCOMMAND = 0x0112;
    private const int SC_MONITORPOWER = 0xF170;
    private const uint SMTO_ABORTIFHUNG = 0x0002;
    private const uint CREATE_NO_WINDOW = 0x08000000;
    private static readonly IntPtr HWND_BROADCAST = new(0xFFFF);

    [StructLayout(LayoutKind.Sequential)]
    private struct LASTINPUTINFO
    {
        public uint cbSize;
        public uint dwTime;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct SYSTEM_POWER_STATUS
    {
        public byte ACLineStatus;
        public byte BatteryFlag;
        public byte BatteryLifePercent;
        public byte SystemStatusFlag;
        public uint BatteryLifeTime;
        public uint BatteryFullLifeTime;
    }

    private enum QUERY_USER_NOTIFICATION_STATE
    {
        QUNS_NOT_PRESENT = 1,
        QUNS_BUSY = 2,
        QUNS_RUNNING_D3D_FULL_SCREEN = 3,
        QUNS_PRESENTATION_MODE = 4,
        QUNS_ACCEPTS_NOTIFICATIONS = 5,
        QUNS_QUIET_TIME = 6,
        QUNS_APP = 7
    }

    private enum WTS_INFO_CLASS
    {
        WTSSessionInfoEx = 25
    }

    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    private struct WTSINFOEX
    {
        public uint Level;
        public WTSINFOEX_LEVEL Data;
    }

    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    private struct WTSINFOEX_LEVEL
    {
        public WTSINFOEX_LEVEL1 WTSInfoExLevel1;
    }

    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    private struct WTSINFOEX_LEVEL1
    {
        public uint SessionId;
        public uint SessionState;
        public int SessionFlags;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 33)] public string WinStationName;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 21)] public string UserName;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 18)] public string DomainName;
        public long LogonTime;
        public long ConnectTime;
        public long DisconnectTime;
        public long LastInputTime;
        public long CurrentTime;
        public uint IncomingBytes;
        public uint OutgoingBytes;
        public uint IncomingFrames;
        public uint OutgoingFrames;
        public uint IncomingCompressedBytes;
        public uint OutgoingCompressedBytes;
    }

    private enum POWER_REQUEST_TYPE
    {
        PowerRequestDisplayRequired = 0,
        PowerRequestSystemRequired = 1,
        PowerRequestAwayModeRequired = 2,
        PowerRequestExecutionRequired = 3
    }

    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    private struct REASON_CONTEXT
    {
        public uint Version;
        public uint Flags;
        [MarshalAs(UnmanagedType.LPWStr)] public string SimpleReasonString;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct INPUT
    {
        public uint type;
        public MOUSEINPUT mi;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct MOUSEINPUT
    {
        public int dx;
        public int dy;
        public uint mouseData;
        public uint dwFlags;
        public uint time;
        public IntPtr dwExtraInfo;
    }

    [DllImport("user32.dll")] private static extern bool GetLastInputInfo(ref LASTINPUTINFO plii);
    [DllImport("user32.dll")] private static extern bool LockWorkStation();
    [DllImport("user32.dll")] private static extern uint SendInput(uint nInputs, INPUT[] pInputs, int cbSize);
    [DllImport("user32.dll")] private static extern IntPtr OpenInputDesktop(uint dwFlags, bool fInherit, uint dwDesiredAccess);
    [DllImport("user32.dll")] private static extern bool CloseDesktop(IntPtr hDesktop);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] private static extern bool GetUserObjectInformation(IntPtr hObj, int nIndex, System.Text.StringBuilder pvInfo, uint nLength, out uint lpnLengthNeeded);
    [DllImport("user32.dll")] private static extern int GetDisplayConfigBufferSizes(uint flags, out uint numPathArrayElements, out uint numModeInfoArrayElements);
    [DllImport("user32.dll", CharSet = CharSet.Auto)] private static extern IntPtr SendMessageTimeout(IntPtr hWnd, uint msg, IntPtr wParam, IntPtr lParam, uint flags, uint timeout, out IntPtr result);
    [DllImport("shell32.dll")] private static extern int SHQueryUserNotificationState(out QUERY_USER_NOTIFICATION_STATE pquns);
    [DllImport("kernel32.dll")] private static extern bool GetSystemPowerStatus(out SYSTEM_POWER_STATUS lpSystemPowerStatus);
    [DllImport("kernel32.dll")] private static extern uint WTSGetActiveConsoleSessionId();
    [DllImport("kernel32.dll")] private static extern uint SetThreadExecutionState(uint esFlags);
    [DllImport("kernel32.dll", SetLastError = true)] private static extern IntPtr PowerCreateRequest(ref REASON_CONTEXT context);
    [DllImport("kernel32.dll", SetLastError = true)] private static extern bool PowerSetRequest(IntPtr powerRequest, POWER_REQUEST_TYPE requestType);
    [DllImport("kernel32.dll", SetLastError = true)] private static extern bool PowerClearRequest(IntPtr powerRequest, POWER_REQUEST_TYPE requestType);
    [DllImport("kernel32.dll")] private static extern bool CloseHandle(IntPtr hObject);
    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    private struct STARTUPINFO
    {
        public int cb;
        public string? lpReserved;
        public string? lpDesktop;
        public string? lpTitle;
        public uint dwX;
        public uint dwY;
        public uint dwXSize;
        public uint dwYSize;
        public uint dwXCountChars;
        public uint dwYCountChars;
        public uint dwFillAttribute;
        public uint dwFlags;
        public short wShowWindow;
        public short cbReserved2;
        public IntPtr lpReserved2;
        public IntPtr hStdInput;
        public IntPtr hStdOutput;
        public IntPtr hStdError;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct PROCESS_INFORMATION
    {
        public IntPtr hProcess;
        public IntPtr hThread;
        public uint dwProcessId;
        public uint dwThreadId;
    }

    [DllImport("wtsapi32.dll", CharSet = CharSet.Unicode, SetLastError = true)] private static extern bool WTSQuerySessionInformation(IntPtr hServer, uint sessionId, WTS_INFO_CLASS wtsInfoClass, out IntPtr ppBuffer, out uint pBytesReturned);
    [DllImport("wtsapi32.dll", SetLastError = true)] private static extern bool WTSQueryUserToken(uint sessionId, out IntPtr phToken);
    [DllImport("wtsapi32.dll", SetLastError = true)] private static extern bool WTSDisconnectSession(IntPtr hServer, uint sessionId, bool bWait);
    [DllImport("wtsapi32.dll")] private static extern void WTSFreeMemory(IntPtr pointer);
    [DllImport("advapi32.dll", CharSet = CharSet.Unicode, SetLastError = true)] private static extern bool CreateProcessAsUserW(IntPtr hToken, string? lpApplicationName, System.Text.StringBuilder lpCommandLine, IntPtr lpProcessAttributes, IntPtr lpThreadAttributes, bool bInheritHandles, uint dwCreationFlags, IntPtr lpEnvironment, string? lpCurrentDirectory, ref STARTUPINFO lpStartupInfo, out PROCESS_INFORMATION lpProcessInformation);
}
