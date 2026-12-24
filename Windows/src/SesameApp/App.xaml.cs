using System.Runtime.InteropServices;
using System.Windows;
using System.Windows.Interop;
using Microsoft.Win32;
using WinForms = System.Windows.Forms;
using WpfApplication = System.Windows.Application;

namespace SesameApp;

public partial class App : WpfApplication
{
    private Mutex? _singleInstanceMutex;
    private WinForms.NotifyIcon? _trayIcon;
    private System.Drawing.Icon? _openIcon;
    private System.Drawing.Icon? _closedIcon;

    private SesameBackendClient? _backend;
    private AppUpdateManager? _updater;
    private TrayFlyoutWindow? _flyout;
    private SettingsWindow? _settingsWindow;
    private HwndSource? _messageWindow;
    private IntPtr _lidPowerNotifyHandle = IntPtr.Zero;

    protected override async void OnStartup(StartupEventArgs e)
    {
        base.OnStartup(e);

        _singleInstanceMutex = new Mutex(true, "OpenSesame.Windows.TrayApp.SingleInstance", out bool createdNew);
        if (!createdNew)
        {
            Shutdown();
            return;
        }

        ThemeAndIconHelper.ApplyAdaptiveAppTheme(Resources);
        SystemEvents.UserPreferenceChanged += OnSystemPreferenceChanged;

        _backend = new SesameBackendClient();
        _updater = new AppUpdateManager();
        _backend.DoorOpenStateChanged += open =>
        {
            if (!Dispatcher.HasShutdownStarted)
                Dispatcher.BeginInvoke(() => UpdateTrayIconVisual(open));
        };

        InitTrayIcon();
        InitPowerAndSessionHook();

        await _backend.InitializeAsync();
        UpdateTrayIconVisual(_backend.Latest.State.IsDoorOpen);
        _updater.ScheduleStartupCheckIfNeeded();

        // Open Settings automatically on first launch if no device is paired yet
        if (!_backend.Latest.Config.HasCompanionSecret)
        {
            OpenSettingsWindow(0);
        }
    }

    private void InitTrayIcon()
    {
        bool lightTaskbar = ThemeAndIconHelper.IsTaskbarLightTheme();
        _openIcon = ThemeAndIconHelper.CreateTrayDoorIcon(isOpen: true, lightTaskbar: lightTaskbar);
        _closedIcon = ThemeAndIconHelper.CreateTrayDoorIcon(isOpen: false, lightTaskbar: lightTaskbar);

        var menu = new WinForms.ContextMenuStrip();
        menu.Items.Add("打开设置与认主...", null, (_, _) => Dispatcher.Invoke(() => OpenSettingsWindow(0)));
        menu.Items.Add(new WinForms.ToolStripSeparator());
        menu.Items.Add("退出芝麻开门", null, (_, _) => Dispatcher.Invoke(ExitApplication));

        _trayIcon = new WinForms.NotifyIcon
        {
            Icon = _openIcon,
            Text = "芝麻开门",
            Visible = true,
            ContextMenuStrip = menu
        };

        _trayIcon.MouseClick += (_, args) =>
        {
            if (args.Button == WinForms.MouseButtons.Left)
            {
                Dispatcher.Invoke(ToggleTrayFlyout);
            }
        };
    }

    private void UpdateTrayIconVisual(bool isDoorOpen)
    {
        if (_trayIcon is null) return;
        _trayIcon.Icon = isDoorOpen ? _openIcon : _closedIcon;
        _trayIcon.Text = isDoorOpen ? "芝麻开门 · 门已开启" : "芝麻开门 · 门已关闭";
    }

    private void OnSystemPreferenceChanged(object sender, UserPreferenceChangedEventArgs e)
    {
        if (e.Category is UserPreferenceCategory.General or UserPreferenceCategory.Color)
        {
            Dispatcher.Invoke(() =>
            {
                ThemeAndIconHelper.ApplyAdaptiveAppTheme(Resources);
                bool lightTaskbar = ThemeAndIconHelper.IsTaskbarLightTheme();
                _openIcon?.Dispose();
                _closedIcon?.Dispose();
                _openIcon = ThemeAndIconHelper.CreateTrayDoorIcon(true, lightTaskbar);
                _closedIcon = ThemeAndIconHelper.CreateTrayDoorIcon(false, lightTaskbar);
                if (_backend is not null)
                    UpdateTrayIconVisual(_backend.Latest.State.IsDoorOpen);
            });
        }
    }

    public void ToggleTrayFlyout()
    {
        if (_backend is null || _updater is null) return;
        if (_flyout is not null && _flyout.IsVisible)
        {
            _flyout.Hide();
            return;
        }
        _flyout ??= new TrayFlyoutWindow(_backend, _updater, OpenSettingsWindow, ExitApplication);
        _flyout.ShowNearTray();
    }

    public void OpenSettingsWindow(int tabIndex)
    {
        if (_backend is null || _updater is null) return;
        _flyout?.Hide();
        if (_settingsWindow is null || !_settingsWindow.IsLoaded)
        {
            _settingsWindow = new SettingsWindow(_backend, _updater, ExitApplication);
        }
        _settingsWindow.SelectTab(tabIndex);
        if (!_settingsWindow.IsVisible)
            _settingsWindow.Show();
        if (_settingsWindow.WindowState == WindowState.Minimized)
            _settingsWindow.WindowState = WindowState.Normal;
        _settingsWindow.Activate();
    }

    public void ExitApplication()
    {
        Shutdown();
    }

    private void InitPowerAndSessionHook()
    {
        var p = new HwndSourceParameters("SesamePowerMsgWindow")
        {
            Width = 0,
            Height = 0,
            WindowStyle = 0
        };
        _messageWindow = new HwndSource(p);
        _messageWindow.AddHook(WndProc);

        Guid lidGuid = GUID_LIDSWITCH_STATE_CHANGE;
        _lidPowerNotifyHandle = RegisterPowerSettingNotification(_messageWindow.Handle, ref lidGuid, DEVICE_NOTIFY_WINDOW_HANDLE);
        WTSRegisterSessionNotification(_messageWindow.Handle, NOTIFY_FOR_THIS_SESSION);
    }

    private IntPtr WndProc(IntPtr hwnd, int msg, IntPtr wParam, IntPtr lParam, ref bool handled)
    {
        if (msg == WM_POWERBROADCAST)
        {
            int evt = wParam.ToInt32();
            if (evt == PBT_POWERSETTINGCHANGE && lParam != IntPtr.Zero)
            {
                var setting = Marshal.PtrToStructure<POWERBROADCAST_SETTING>(lParam);
                if (setting.PowerSetting == GUID_LIDSWITCH_STATE_CHANGE)
                {
                    bool closed = setting.Data == 0;
                    _backend?.NotifyLidState(closed);
                }
            }
            else if (evt is PBT_APMRESUMEAUTOMATIC or PBT_APMRESUMESUSPEND)
            {
                _backend?.NotifySystemWake();
            }
        }
        else if (msg == WM_WTSSESSION_CHANGE)
        {
            int evt = wParam.ToInt32();
            if (evt == WTS_SESSION_LOCK) _backend?.NotifySessionLocked();
            else if (evt == WTS_SESSION_UNLOCK) _backend?.NotifySessionUnlocked();
        }
        return IntPtr.Zero;
    }

    protected override void OnExit(ExitEventArgs e)
    {
        SystemEvents.UserPreferenceChanged -= OnSystemPreferenceChanged;
        if (_lidPowerNotifyHandle != IntPtr.Zero)
            UnregisterPowerSettingNotification(_lidPowerNotifyHandle);
        if (_messageWindow is not null)
        {
            WTSUnRegisterSessionNotification(_messageWindow.Handle);
            _messageWindow.Dispose();
        }
        if (_trayIcon is not null)
        {
            _trayIcon.Visible = false;
            _trayIcon.Dispose();
        }
        _openIcon?.Dispose();
        _closedIcon?.Dispose();
        _updater?.Dispose();
        _backend?.Dispose();
        _singleInstanceMutex?.Dispose();
        base.OnExit(e);
    }

    private const int WM_POWERBROADCAST = 0x0218;
    private const int PBT_APMRESUMESUSPEND = 0x0007;
    private const int PBT_APMRESUMEAUTOMATIC = 0x0012;
    private const int PBT_POWERSETTINGCHANGE = 0x8013;
    private const int WM_WTSSESSION_CHANGE = 0x02B1;
    private const int WTS_SESSION_LOCK = 0x7;
    private const int WTS_SESSION_UNLOCK = 0x8;
    private const uint DEVICE_NOTIFY_WINDOW_HANDLE = 0x00000000;
    private const uint NOTIFY_FOR_THIS_SESSION = 0;

    private static readonly Guid GUID_LIDSWITCH_STATE_CHANGE = new("BA3E0F4D-B817-4094-A2D1-D56379E6A0F3");

    [StructLayout(LayoutKind.Sequential)]
    private struct POWERBROADCAST_SETTING
    {
        public Guid PowerSetting;
        public uint DataLength;
        public byte Data;
    }

    [DllImport("user32.dll", SetLastError = true)]
    private static extern IntPtr RegisterPowerSettingNotification(IntPtr hRecipient, ref Guid powerSettingGuid, uint flags);

    [DllImport("user32.dll", SetLastError = true)]
    private static extern bool UnregisterPowerSettingNotification(IntPtr handle);

    [DllImport("wtsapi32.dll", SetLastError = true)]
    private static extern bool WTSRegisterSessionNotification(IntPtr hWnd, uint dwFlags);

    [DllImport("wtsapi32.dll", SetLastError = true)]
    private static extern bool WTSUnRegisterSessionNotification(IntPtr hWnd);
}
