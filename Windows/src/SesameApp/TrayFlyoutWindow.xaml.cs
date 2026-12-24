using System.Windows;
using System.Windows.Controls;
using System.Windows.Media;
using SesameCore;
using WinForms = System.Windows.Forms;
using WpfBrush = System.Windows.Media.Brush;
using WpfButton = System.Windows.Controls.Button;

namespace SesameApp;

public partial class TrayFlyoutWindow : Window
{
    private readonly SesameBackendClient _backend;
    private readonly AppUpdateManager _updater;
    private readonly Action<int> _openSettings;
    private readonly Action _exitApp;
    private UiAlertSpec? _currentAlert;
    private bool _suppressToggleEvent;

    public TrayFlyoutWindow(SesameBackendClient backend, AppUpdateManager updater, Action<int> openSettings, Action exitApp)
    {
        InitializeComponent();
        _backend = backend;
        _updater = updater;
        _openSettings = openSettings;
        _exitApp = exitApp;

        _backend.UiSnapshotUpdated += snap =>
        {
            if (!Dispatcher.HasShutdownStarted)
                Dispatcher.BeginInvoke(() => Render(snap));
        };
        _updater.StateChanged += st =>
        {
            if (!Dispatcher.HasShutdownStarted)
                Dispatcher.BeginInvoke(() => RenderUpdateStrip(st));
        };
        IsVisibleChanged += (_, _) => _backend.RegisterVisibleUi(IsVisible);
        RenderUpdateStrip(_updater.State);
    }

    public void ShowNearTray()
    {
        Render(_backend.Latest);
        Show();
        UpdateLayout();

        var workArea = SystemParameters.WorkArea;
        Left = workArea.Right - ActualWidth - 10;
        Top = workArea.Bottom - ActualHeight - 10;
        Activate();
    }

    private void Window_Deactivated(object? sender, EventArgs e)
    {
        if (IsVisible) Hide();
    }

    private void Render(EngineStatusSnapshot s)
    {
        bool open = s.State.IsDoorOpen;
        DoorRaysPath.Visibility = open ? Visibility.Visible : Visibility.Collapsed;
        DoorOpenLeafPath.Visibility = open ? Visibility.Visible : Visibility.Collapsed;
        DoorClosedLeafRect.Visibility = open ? Visibility.Collapsed : Visibility.Visible;

        HeadlineTitleText.Text = SesameBackendClient.GetHeadlineTitle(s);
        HeadlineSubtitleText.Text = SesameBackendClient.GetHeadlineSubtitle(s);

        _suppressToggleEvent = true;
        MonitorToggle.IsChecked = s.Config.IsMonitoringEnabled;
        _suppressToggleEvent = false;

        var conn = SesameBackendClient.GetConnectionIndicator(s);
        ConnLabel.Text = conn.Label;
        ConnDot.Fill = SeverityBrush(conn.Severity);

        var auth = SesameBackendClient.GetAuthIndicator(s);
        AuthLabel.Text = auth.Label;
        AuthDot.Fill = SeverityBrush(auth.Severity);

        var guard = SesameBackendClient.GetGuardIndicator(s);
        GuardLabel.Text = guard.Label;
        GuardDot.Fill = SeverityBrush(guard.Severity);

        _currentAlert = SesameBackendClient.GetMenuBarAlert(s);
        if (_currentAlert is not null)
        {
            AlertContainer.Visibility = Visibility.Visible;
            var accent = SeverityBrush(_currentAlert.Severity);
            AlertDot.Fill = accent;
            AlertReasonText.Text = _currentAlert.Reason;
            AlertReasonText.Foreground = accent;
            AlertPrimaryBtn.Content = _currentAlert.PrimaryActionTitle;
            AlertContainer.Background = (WpfBrush)FindResource(_currentAlert.Severity == UiSeverity.Error ? "RedTintBrush" : "OrangeTintBrush");
        }
        else
        {
            AlertContainer.Visibility = Visibility.Collapsed;
        }

        bool fresh = SesameBackendClient.HasFreshVerifiedResponse(s);
        DistanceText.Text = fresh
            ? SesameBackendClient.ReferenceDistanceText(s.CurrentFilteredRssi, s.Config.CalibratedNearRssi)
            : "-- m";
        DistanceText.Foreground = (WpfBrush)FindResource(fresh ? "TextPrimaryBrush" : "TextMutedBrush");

        LockThresholdText.Text = $"关门 {SesameBackendClient.ReferenceDistanceText(s.Config.LockThresholdRssi, s.Config.CalibratedNearRssi)}";
        UnlockThresholdText.Text = $"开门 {SesameBackendClient.ReferenceDistanceText(s.Config.UnlockThresholdRssi, s.Config.CalibratedNearRssi)}";

        UpdateTrackLayout(s, fresh);

        StyleSegmentButton(PresetNearBtn, s.Config.DistancePreset == DistancePreset.Near);
        StyleSegmentButton(PresetMediumBtn, s.Config.DistancePreset == DistancePreset.Medium);
        StyleSegmentButton(PresetFarBtn, s.Config.DistancePreset == DistancePreset.Far);

        SelfTestBtn.Content = s.IsRunningSelfTest ? "自检中..." : "自检开关门";
        SelfTestBtn.IsEnabled = !s.IsRunningSelfTest;

        bool pausedTemp = s.State.Kind == ProximityStateKind.PausedTemporary;
        PauseButtonsPanel.Visibility = pausedTemp ? Visibility.Collapsed : Visibility.Visible;
        ResumeBtn.Visibility = pausedTemp ? Visibility.Visible : Visibility.Collapsed;
        PowerBadgeText.Text = s.PowerStatusBadge;
    }

    private void SignalTrackCanvas_SizeChanged(object sender, SizeChangedEventArgs e)
    {
        UpdateTrackLayout(_backend.Latest, SesameBackendClient.HasFreshVerifiedResponse(_backend.Latest));
    }

    private void UpdateTrackLayout(EngineStatusSnapshot s, bool fresh)
    {
        double w = SignalTrackCanvas.ActualWidth;
        if (w <= 40) w = 290;
        double trackW = Math.Max(40, w - 22);

        static double Ratio(double dbm) => Math.Clamp((dbm - (-92.0)) / (-40.0 - (-92.0)), 0.0, 1.0);

        TrackBaseBar.Width = trackW;
        Canvas.SetLeft(TrackBaseBar, 0);

        double lockX = trackW * Ratio(s.Config.LockThresholdRssi);
        double unlockX = trackW * Ratio(s.Config.UnlockThresholdRssi);
        Canvas.SetLeft(LockTick, lockX);
        Canvas.SetLeft(UnlockTick, unlockX);
        Canvas.SetLeft(MiniDoorIcon, trackW + 5);

        if (fresh && s.CurrentFilteredRssi is double rssi)
        {
            double sx = Math.Clamp(trackW * Ratio(rssi), 10, trackW - 10);
            TrackGradientBar.Visibility = Visibility.Visible;
            TrackGradientBar.Width = trackW;
            TrackGradientBar.Clip = new RectangleGeometry(new Rect(0, 0, Math.Max(6, sx), 4));
            Canvas.SetLeft(SesameToken, sx - 10.5);
            SesameToken.Opacity = 1.0;
        }
        else
        {
            TrackGradientBar.Visibility = Visibility.Collapsed;
            Canvas.SetLeft(SesameToken, 0);
            SesameToken.Opacity = 0.5;
        }
    }

    private void StyleSegmentButton(WpfButton btn, bool active)
    {
        btn.Background = active ? (WpfBrush)FindResource("SurfaceBrush") : System.Windows.Media.Brushes.Transparent;
        btn.Foreground = (WpfBrush)FindResource(active ? "TextPrimaryBrush" : "TextSecondaryBrush");
        btn.BorderBrush = active ? (WpfBrush)FindResource("BorderBrushSubtle") : System.Windows.Media.Brushes.Transparent;
        btn.BorderThickness = new Thickness(active ? 0.8 : 0);
        btn.FontSize = 12;
        btn.FontWeight = active ? FontWeights.Medium : FontWeights.Normal;
        btn.Padding = new Thickness(4, 5, 4, 5);
        btn.Cursor = System.Windows.Input.Cursors.Hand;
    }

    private WpfBrush SeverityBrush(UiSeverity sev) => (WpfBrush)FindResource(sev switch
    {
        UiSeverity.Normal => "GreenBrush",
        UiSeverity.Warning => "OrangeBrush",
        UiSeverity.Error => "RedBrush",
        _ => "TextMutedBrush"
    });

    private async void MonitorToggle_Click(object sender, RoutedEventArgs e)
    {
        if (_suppressToggleEvent) return;
        var cfg = _backend.Latest.Config;
        cfg.IsMonitoringEnabled = MonitorToggle.IsChecked == true;
        await _backend.SendCommandAsync(new PipeCommandRequest { Action = "UPDATE_CONFIG", Config = cfg });
    }

    private async void AlertPrimaryBtn_Click(object sender, RoutedEventArgs e)
    {
        if (_currentAlert is null) return;
        switch (_currentAlert.Kind)
        {
            case "UNPAIRED":
            case "CRED_MISMATCH":
                await _backend.SendCommandAsync(new PipeCommandRequest { Action = "START_QR_PAIRING" });
                _openSettings(0);
                break;
            case "TIMEOUT":
            case "DISCONNECTED":
            case "BT_OFF":
                await _backend.SendCommandAsync(new PipeCommandRequest { Action = "RETRY_CONNECTION" });
                break;
            default:
                _openSettings(_currentAlert.TargetSettingsTabIndex);
                break;
        }
    }

    private void AlertDetailsBtn_Click(object sender, RoutedEventArgs e)
    {
        _openSettings(_currentAlert?.TargetSettingsTabIndex ?? 2);
    }

    private async void PresetNearBtn_Click(object sender, RoutedEventArgs e) =>
        await _backend.SendCommandAsync(new PipeCommandRequest { Action = "SELECT_PRESET", StringArg = DistancePreset.Near.ToString() });

    private async void PresetMediumBtn_Click(object sender, RoutedEventArgs e) =>
        await _backend.SendCommandAsync(new PipeCommandRequest { Action = "SELECT_PRESET", StringArg = DistancePreset.Medium.ToString() });

    private async void PresetFarBtn_Click(object sender, RoutedEventArgs e) =>
        await _backend.SendCommandAsync(new PipeCommandRequest { Action = "SELECT_PRESET", StringArg = DistancePreset.Far.ToString() });

    private void OpenSettingsBtn_Click(object sender, RoutedEventArgs e) => _openSettings(0);

    private async void SelfTestBtn_Click(object sender, RoutedEventArgs e) =>
        await _backend.SendCommandAsync(new PipeCommandRequest { Action = "SELF_TEST" });

    private async void Pause30Btn_Click(object sender, RoutedEventArgs e) =>
        await _backend.SendCommandAsync(new PipeCommandRequest { Action = "PAUSE_MINUTES", IntArg = 30 });

    private async void Pause60Btn_Click(object sender, RoutedEventArgs e) =>
        await _backend.SendCommandAsync(new PipeCommandRequest { Action = "PAUSE_MINUTES", IntArg = 60 });

    private async void ResumeBtn_Click(object sender, RoutedEventArgs e) =>
        await _backend.SendCommandAsync(new PipeCommandRequest { Action = "RESUME" });

    private void ExitBtn_Click(object sender, RoutedEventArgs e) => _exitApp();

    private void RenderUpdateStrip(AppUpdateState st)
    {
        switch (st.Kind)
        {
            case UpdatePhaseKind.Available when st.Manifest is not null:
                FlyoutUpdateStrip.Visibility = Visibility.Visible;
                FlyoutUpdateText.Text = $"发现新版本 v{st.Manifest.Version}";
                FlyoutUpdateBtn.Visibility = Visibility.Visible;
                FlyoutUpdateBar.Visibility = Visibility.Collapsed;
                break;
            case UpdatePhaseKind.Downloading when st.Manifest is not null:
                FlyoutUpdateStrip.Visibility = Visibility.Visible;
                FlyoutUpdateText.Text = $"下载 v{st.Manifest.Version} ({(int)(st.Progress * 100)}%)";
                FlyoutUpdateBtn.Visibility = Visibility.Collapsed;
                FlyoutUpdateBar.Visibility = Visibility.Visible;
                FlyoutUpdateBar.Value = st.Progress;
                break;
            case UpdatePhaseKind.Installing when st.Manifest is not null:
                FlyoutUpdateStrip.Visibility = Visibility.Visible;
                FlyoutUpdateText.Text = $"正在校验安装 v{st.Manifest.Version}...";
                FlyoutUpdateBtn.Visibility = Visibility.Collapsed;
                FlyoutUpdateBar.Visibility = Visibility.Collapsed;
                break;
            default:
                FlyoutUpdateStrip.Visibility = Visibility.Collapsed;
                break;
        }
    }

    private async void FlyoutUpdateBtn_Click(object sender, RoutedEventArgs e)
    {
        bool isModeA = _backend.IsUsingSystemService || _backend.Latest.Diagnostics.IsCredentialProviderRegistered;
        await _updater.DownloadAndInstallAsync(isModeA, () => Dispatcher.BeginInvoke(_exitApp));
    }
}
