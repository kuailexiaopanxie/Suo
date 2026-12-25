using System.IO;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Media.Imaging;
using QRCoder;
using SesameCore;
using WpfBrush = System.Windows.Media.Brush;
using WpfButton = System.Windows.Controls.Button;

namespace SesameApp;

public partial class SettingsWindow : Window
{
    private readonly SesameBackendClient _backend;
    private readonly AppUpdateManager _updater;
    private readonly Action _exitApp;
    private int _selectedTabIndex;
    private bool _suppressUiEvents;
    private string _renderedQrContent = "";

    public SettingsWindow(SesameBackendClient backend, AppUpdateManager updater, Action exitApp)
    {
        InitializeComponent();
        _backend = backend;
        _updater = updater;
        _exitApp = exitApp;
        WinUserBox.Text = Environment.UserName;
        AppVersionText.Text = $"v{_updater.CurrentVersion}";

        _backend.UiSnapshotUpdated += snap =>
        {
            if (!Dispatcher.HasShutdownStarted)
                Dispatcher.BeginInvoke(() => Render(snap));
        };
        _updater.StateChanged += st =>
        {
            if (!Dispatcher.HasShutdownStarted)
                Dispatcher.BeginInvoke(() => RenderUpdateState(st));
        };
        IsVisibleChanged += (_, _) => _backend.RegisterVisibleUi(IsVisible);
        Closing += (_, args) =>
        {
            args.Cancel = true;
            Hide();
        };

        SelectTab(0);
        Render(_backend.Latest);
        RenderUpdateState(_updater.State);
    }

    public void SelectTab(int index)
    {
        _selectedTabIndex = Math.Clamp(index, 0, 2);
        PairingPane.Visibility = _selectedTabIndex == 0 ? Visibility.Visible : Visibility.Collapsed;
        DistancePane.Visibility = _selectedTabIndex == 1 ? Visibility.Visible : Visibility.Collapsed;
        SecurityPane.Visibility = _selectedTabIndex == 2 ? Visibility.Visible : Visibility.Collapsed;

        StyleTopTab(TabPairingBtn, _selectedTabIndex == 0);
        StyleTopTab(TabDistanceBtn, _selectedTabIndex == 1);
        StyleTopTab(TabSecurityBtn, _selectedTabIndex == 2);
        RenderTopStatus(_backend.Latest);
    }

    private void StyleTopTab(WpfButton btn, bool active)
    {
        btn.Background = active ? (WpfBrush)FindResource("SurfaceBrush") : System.Windows.Media.Brushes.Transparent;
        btn.Foreground = (WpfBrush)FindResource(active ? "TextPrimaryBrush" : "TextSecondaryBrush");
        btn.BorderBrush = active ? (WpfBrush)FindResource("BorderBrushSubtle") : System.Windows.Media.Brushes.Transparent;
        btn.BorderThickness = new Thickness(active ? 1 : 0);
        btn.FontSize = 13;
        btn.FontWeight = active ? FontWeights.Medium : FontWeights.Normal;
        btn.Padding = new Thickness(12, 5, 12, 5);
        btn.Cursor = System.Windows.Input.Cursors.Hand;
    }

    private void StyleSegment(WpfButton btn, bool active)
    {
        btn.Background = active ? (WpfBrush)FindResource("SurfaceBrush") : System.Windows.Media.Brushes.Transparent;
        btn.Foreground = (WpfBrush)FindResource(active ? "TextPrimaryBrush" : "TextSecondaryBrush");
        btn.BorderBrush = active ? (WpfBrush)FindResource("BorderBrushSubtle") : System.Windows.Media.Brushes.Transparent;
        btn.BorderThickness = new Thickness(active ? 0.8 : 0);
        btn.FontSize = 11.5;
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

    private void RenderTopStatus(EngineStatusSnapshot s)
    {
        UiIndicator ind = _selectedTabIndex switch
        {
            0 => SesameBackendClient.GetAuthIndicator(s),
            1 => new UiIndicator(s.Config.DistancePreset.Title(), UiSeverity.Normal),
            _ => SesameBackendClient.GetMenuBarAlert(s) is UiAlertSpec a
                ? new UiIndicator("需关注", a.Severity)
                : new UiIndicator("6 项正常", UiSeverity.Normal)
        };
        TopStatusDot.Fill = SeverityBrush(ind.Severity);
        TopStatusLabel.Text = ind.Label;
    }

    private void Render(EngineStatusSnapshot s)
    {
        _suppressUiEvents = true;
        try
        {
            RenderTopStatus(s);

            // Tab 1: 设备认主
            EngineModeTag.Text = s.Diagnostics.IsRunningInSystemService
                ? "运行于模式 A 后台服务"
                : "运行于轻量模式 B（免管理员）";

            BoundDeviceNameText.Text = s.Config.HasCompanionSecret ? s.Config.ActiveTargetDisplayName : "尚未认主手机";
            RenameDeviceBtn.Visibility = s.Config.HasCompanionSecret ? Visibility.Visible : Visibility.Collapsed;
            UnbindBtn.Visibility = s.Config.HasCompanionSecret ? Visibility.Visible : Visibility.Collapsed;
            GenerateQrBtn.Content = s.Config.HasCompanionSecret ? "重新生成暗号" : "生成配对二维码";
            PairingMonitorToggle.IsChecked = s.Config.IsMonitoringEnabled;
            DeviceIdMonoText.Text = $"设备标识：{s.Config.DeviceId}";

            bool fresh = SesameBackendClient.HasFreshVerifiedResponse(s);
            UiSeverity pairSev = !s.Config.HasCompanionSecret ? UiSeverity.Muted
                : SesameBackendClient.HasActiveCredentialMismatch(s) ? UiSeverity.Error
                : fresh ? UiSeverity.Normal : UiSeverity.Warning;
            PairingBadgeText.Text = !s.Config.HasCompanionSecret ? "未认主"
                : SesameBackendClient.HasActiveCredentialMismatch(s) ? "验证失败" : "已认主";
            PairingBadgeText.Foreground = SeverityBrush(pairSev);
            PairingSubDot.Fill = SeverityBrush(pairSev);
            PairingSubtitleText.Text = !s.Config.HasCompanionSecret
                ? "尚未建立连接，请点击「生成配对二维码」完成认主"
                : SesameBackendClient.HasActiveCredentialMismatch(s)
                    ? "身份验证失败，请点击「重新生成暗号」重新扫码"
                    : fresh
                        ? $"已认主手机，设备身份验证正常 · {SesameBackendClient.ReferenceDistanceText(s.CurrentFilteredRssi, s.Config.CalibratedNearRssi, s.Config.CalibratedFarRssi)}"
                        : s.IsCompanionConnected ? "芝麻已连接，正在完成身份验证..." : "已认主，等待手机靠近自动重连";

            if (s.PairingPhase == PairingUiPhase.WaitingForQrScan && !string.IsNullOrEmpty(s.PairingQrContent))
            {
                QrAreaBorder.Visibility = Visibility.Visible;
                QrTitleText.Text = "等待手机扫描二维码";
                if (s.PairingQrExpiresAt is DateTimeOffset exp)
                {
                    int secs = Math.Max(0, (int)Math.Ceiling((exp - DateTimeOffset.UtcNow).TotalSeconds));
                    QrCountdownText.Text = $"剩余 {secs / 60:00}:{secs % 60:00}";
                }
                if (_renderedQrContent != s.PairingQrContent)
                {
                    _renderedQrContent = s.PairingQrContent;
                    QrCodeImage.Source = RenderQrBitmap(s.PairingQrContent);
                }
            }
            else if (s.PairingPhase is PairingUiPhase.PairedSuccessfully or PairingUiPhase.Failed)
            {
                QrAreaBorder.Visibility = Visibility.Visible;
                QrTitleText.Text = s.PairingMessage;
                QrCountdownText.Text = s.PairingPhase == PairingUiPhase.PairedSuccessfully ? "已生效" : "需重试";
            }
            else
            {
                QrAreaBorder.Visibility = Visibility.Collapsed;
            }

            // Tab 2: 距离档位与电源
            StyleSegment(SetNearBtn, s.Config.DistancePreset == DistancePreset.Near);
            StyleSegment(SetMediumBtn, s.Config.DistancePreset == DistancePreset.Medium);
            StyleSegment(SetFarBtn, s.Config.DistancePreset == DistancePreset.Far);
            StyleSegment(SetCustomBtn, s.Config.DistancePreset == DistancePreset.CustomCalibrated);

            CalDeskText.Text = SesameBackendClient.ReferenceDistanceText(s.Config.CalibratedNearRssi, s.Config.CalibratedNearRssi, s.Config.CalibratedFarRssi);
            CalUnlockText.Text = SesameBackendClient.ReferenceDistanceText(s.Config.UnlockThresholdRssi, s.Config.CalibratedNearRssi, s.Config.CalibratedFarRssi);
            CalLockText.Text = SesameBackendClient.ReferenceDistanceText(s.Config.LockThresholdRssi, s.Config.CalibratedNearRssi, s.Config.CalibratedFarRssi);

            StartCalBtn.Content = s.CalibrationPhase == CalibrationUiPhase.Idle ? "两步实景标定" : "取消标定";
            StartCalBtn.IsEnabled = s.Config.HasCompanionSecret || s.CalibrationPhase != CalibrationUiPhase.Idle;
            CalibrationStatusPanel.Visibility = s.CalibrationPhase == CalibrationUiPhase.Idle ? Visibility.Collapsed : Visibility.Visible;
            CalMsgText.Text = s.CalibrationMessage;
            CalStep2Btn.Visibility = s.CalibrationPhase == CalibrationUiPhase.ReadyForFar ? Visibility.Visible : Visibility.Collapsed;
            CalProgressBar.Visibility = s.CalibrationPhase is CalibrationUiPhase.SamplingNear or CalibrationUiPhase.SamplingFar ? Visibility.Visible : Visibility.Collapsed;
            CalProgressBar.Value = s.CalibrationProgress;

            LeaveConfirmText.Text = $"{(int)s.Config.LeaveConfirmSeconds} 秒";
            DisconnectWaitText.Text = $"{(int)s.Config.SignalLostTimeoutSeconds} 秒";
            SleepDisplayToggle.IsChecked = s.Config.SleepDisplayOnLock;

            foreach (ComboBoxItem item in BatteryStandbyCombo.Items)
            {
                if (item.Tag is string t && int.TryParse(t, out int mins) && mins == s.Config.BatteryStandbyMinutes)
                {
                    BatteryStandbyCombo.SelectedItem = item;
                    break;
                }
            }

            // Tab 3: 6-Item Plain-Language Self-Check
            SecuritySelfTestBtn.Content = s.IsRunningSelfTest ? "自检中..." : "一键自检开关门";
            SecuritySelfTestBtn.IsEnabled = !s.IsRunningSelfTest;

            var cInd = SesameBackendClient.GetConnectionIndicator(s);
            SetDiagRow(D1Dot, D1Val, D1Detail, cInd.Severity,
                cInd.Severity == UiSeverity.Normal ? "设备连接正常" : cInd.Label,
                s.Config.HasCompanionSecret ? s.Config.ActiveTargetDisplayName : "请先前往「设备认主」扫码");

            var aInd = SesameBackendClient.GetAuthIndicator(s);
            SetDiagRow(D2Dot, D2Val, D2Detail, aInd.Severity,
                aInd.Severity == UiSeverity.Normal ? "身份验证通过" : aInd.Label,
                SesameBackendClient.HasActiveCredentialMismatch(s) ? "双端凭据不匹配，请重新认主" : "专属安全凭据校验");

            SetDiagRow(D3Dot, D3Val, null, fresh ? UiSeverity.Normal : (s.LastPacketAt is not null ? UiSeverity.Warning : UiSeverity.Muted),
                s.LastPacketAt is not null ? $"最近响应 {SesameBackendClient.FormatLastVerifiedResponse(s.LastPacketAt)}" : "未检测到",
                null);

            string trend = fresh
                ? RssiFilter.DescribeSignalTrend(s.RssiSamples, s.CurrentFilteredRssi, s.Config.LockThresholdRssi, s.Config.UnlockThresholdRssi)
                : "暂未收到手机信号";
            SetDiagRow(D4Dot, D4Val, D4Detail, fresh ? UiSeverity.Normal : UiSeverity.Muted,
                fresh ? $"信号更新正常（{SesameBackendClient.ReferenceDistanceText(s.CurrentFilteredRssi, s.Config.CalibratedNearRssi, s.Config.CalibratedFarRssi)}）" : "信号未知",
                trend);

            var gInd = SesameBackendClient.GetGuardIndicator(s);
            SetDiagRow(D5Dot, D5Val, D5Detail, gInd.Severity,
                gInd.Severity == UiSeverity.Normal ? "离开自动锁屏已开启" : gInd.Label,
                !string.IsNullOrEmpty(s.ActiveMeetingOrFullscreenApp) ? $"检测到 {s.ActiveMeetingOrFullscreenApp}" : "当前无会议或全屏暂缓");

            bool modeAReady = s.Diagnostics.IsRunningInSystemService && s.Diagnostics.IsCredentialProviderRegistered && s.HasStoredWindowsCredential;
            bool unlockOk = s.Config.UnlockMode == UnlockMode.WakeOnly || modeAReady;
            SetDiagRow(D6Dot, D6Val, D6Detail,
                s.State.Kind == ProximityStateKind.CircuitBroken ? UiSeverity.Error : (unlockOk ? UiSeverity.Normal : UiSeverity.Warning),
                s.Config.UnlockMode == UnlockMode.WakeOnly ? "仅唤醒屏幕模式（模式 B）" : (modeAReady ? "解锁授权通过（模式 A）" : "需安装模式 A 服务并保存密码"),
                s.LastUnlockOutcomeText);

            // Security Toggles & Credentials
            MeetingProtToggle.IsChecked = s.Config.EnableMeetingProtection;
            OnlyAutoLockToggle.IsChecked = s.Config.OnlyUnlockAutoLockedSession;
            ClearOnFailToggle.IsChecked = s.Config.ClearPasswordOnCircuitBreak;
            LaunchAtLoginToggle.IsChecked = _backend.IsLaunchAtLoginEnabled();

            StyleSegment(ModeABtn, s.Config.UnlockMode == UnlockMode.FullAutoCredentialProvider);
            StyleSegment(ModeBBtn, s.Config.UnlockMode == UnlockMode.WakeOnly);
            WinCredRow.Visibility = s.Config.UnlockMode == UnlockMode.FullAutoCredentialProvider ? Visibility.Visible : Visibility.Collapsed;
            ClearWinCredBtn.Visibility = s.HasStoredWindowsCredential ? Visibility.Visible : Visibility.Collapsed;
            WinCredStatusText.Text = s.HasStoredWindowsCredential
                ? $"已加密保存账户 {s.StoredWindowsAccountName}，密码仅存本机 DPAPI"
                : "尚未保存，密码经 Windows DPAPI 加密仅存本机，永不发往手机";

            // Technical Diagnostics Drawer (100% Real Telemetry)
            var d = s.Diagnostics;
            TechBleText.Text = !d.BluetoothAvailable ? "无蓝牙适配器"
                : !d.BluetoothPoweredOn ? "PoweredOff"
                : !d.PeripheralRoleSupported ? "网卡不支持 Peripheral Role"
                : !s.IsCompanionConnected ? "PoweredOn / 未连接"
                : (d.RejectedCentralCount > 0 || d.IgnoredUnauthorizedCount > 0)
                    ? $"Connected（主设备 {d.SubscribedCentralCount} 台 · 已隔离旧设备 {Math.Max(d.RejectedCentralCount, 1)} 台）"
                    : $"Connected（订阅 {d.SubscribedCentralCount} 台）";
            TechGattText.Text = $"{(d.ServiceRegistered ? "已注册" : "未注册")} · {(d.IsAdvertising ? "广播中" : "未广播")} · 53554F4B";
            TechCrText.Text = $"{(d.IsHighFrequencyMode ? "高频" : "常规")} {d.ChallengeIntervalMs / 1000.0:0.00}s · 超时 {d.ConsecutiveChallengeTimeouts} 次";
            TechHmacText.Text = SesameBackendClient.HasActiveCredentialMismatch(s)
                ? "Failed（签名不匹配）"
                : d.LastVerifiedResponseAt is DateTimeOffset lv ? $"Verified · {lv.LocalDateTime:HH:mm:ss}" : "未检测";
            TechRssiText.Text = $"{(s.CurrentRawRssi?.ToString() ?? "未知")} dBm / {(s.CurrentFilteredRssi is double fr ? $"{fr:0.0} dBm" : "未知")}";
            string motionTag = d.PhoneMotionState switch
            {
                DeviceMotionState.Stationary => " · IMU 静止",
                DeviceMotionState.Moving => " · IMU 移动中",
                _ => ""
            };
            TechWindowText.Text = $"{d.RssiWindowCapacity} 点中值 / {d.RssiWindowMaxAge:0.0}s（{d.RssiActiveWindowCount} 样本{motionTag}）";
            TechThresholdText.Text = $"工位 {s.Config.CalibratedNearRssi:0} / 开门 {s.Config.UnlockThresholdRssi:0} / 关门 {s.Config.LockThresholdRssi:0} dBm";
            string credTail = string.IsNullOrWhiteSpace(d.LastCredProviderStatus)
                ? $"管道 {d.ConnectedCredProviderCount}"
                : $"管道 {d.ConnectedCredProviderCount} · {d.LastCredProviderStatus}";
            TechServiceText.Text = $"服务 {(d.IsRunningInSystemService ? "已连接" : "未安装")} · CredProvider {(d.IsCredentialProviderRegistered ? "已注册" : "未注册")}（{credTail}）";
            TechErrorText.Text = d.LastAuthFailure?.TechnicalDescription() ?? d.LastCommunicationError ?? "无（运行正常）";
        }
        finally
        {
            _suppressUiEvents = false;
        }
    }

    private void SetDiagRow(System.Windows.Shapes.Ellipse dot, TextBlock val, TextBlock? detail, UiSeverity sev, string valueText, string? detailText)
    {
        dot.Fill = SeverityBrush(sev);
        val.Text = valueText;
        if (detail is not null && detailText is not null) detail.Text = detailText;
    }

    private static BitmapImage RenderQrBitmap(string content)
    {
        using var gen = new QRCodeGenerator();
        using var data = gen.CreateQrCode(content, QRCodeGenerator.ECCLevel.M);
        using var pngQr = new PngByteQRCode(data);
        byte[] bytes = pngQr.GetGraphic(8);
        using var ms = new MemoryStream(bytes);
        var bmp = new BitmapImage();
        bmp.BeginInit();
        bmp.CacheOption = BitmapCacheOption.OnLoad;
        bmp.StreamSource = ms;
        bmp.EndInit();
        bmp.Freeze();
        return bmp;
    }

    private async Task PushConfigUpdateAsync(Action<ProximityConfig> mutate)
    {
        if (_suppressUiEvents) return;
        var cfg = _backend.Latest.Config;
        mutate(cfg);
        await _backend.SendCommandAsync(new PipeCommandRequest { Action = "UPDATE_CONFIG", Config = cfg });
    }

    // Event Handlers
    private void TabPairingBtn_Click(object sender, RoutedEventArgs e) => SelectTab(0);
    private void TabDistanceBtn_Click(object sender, RoutedEventArgs e) => SelectTab(1);
    private void TabSecurityBtn_Click(object sender, RoutedEventArgs e) => SelectTab(2);
    private async void RefreshBtn_Click(object sender, RoutedEventArgs e) => await _backend.RefreshNowAsync();
    private void MinimizeBtn_Click(object sender, RoutedEventArgs e) => WindowState = WindowState.Minimized;
    private void CloseBtn_Click(object sender, RoutedEventArgs e) => Hide();

    private void RenameDeviceBtn_Click(object sender, RoutedEventArgs e)
    {
        DeviceNameTextBox.Text = _backend.Latest.Config.ActiveTargetDisplayName;
        DeviceNameDisplayRow.Visibility = Visibility.Collapsed;
        DeviceNameEditRow.Visibility = Visibility.Visible;
        DeviceNameTextBox.Focus();
    }

    private async void SaveRenameBtn_Click(object sender, RoutedEventArgs e)
    {
        await _backend.SendCommandAsync(new PipeCommandRequest { Action = "RENAME_PEER", StringArg = DeviceNameTextBox.Text });
        DeviceNameEditRow.Visibility = Visibility.Collapsed;
        DeviceNameDisplayRow.Visibility = Visibility.Visible;
    }

    private void CancelRenameBtn_Click(object sender, RoutedEventArgs e)
    {
        DeviceNameEditRow.Visibility = Visibility.Collapsed;
        DeviceNameDisplayRow.Visibility = Visibility.Visible;
    }

    private async void GenerateQrBtn_Click(object sender, RoutedEventArgs e) =>
        await _backend.SendCommandAsync(new PipeCommandRequest { Action = "START_QR_PAIRING" });

    private async void CancelQrBtn_Click(object sender, RoutedEventArgs e) =>
        await _backend.SendCommandAsync(new PipeCommandRequest { Action = "CANCEL_QR_PAIRING" });

    private async void UnbindBtn_Click(object sender, RoutedEventArgs e) =>
        await _backend.SendCommandAsync(new PipeCommandRequest { Action = "UNBIND" });

    private async void PairingMonitorToggle_Click(object sender, RoutedEventArgs e) =>
        await PushConfigUpdateAsync(c => c.IsMonitoringEnabled = PairingMonitorToggle.IsChecked == true);

    private async void SetNearBtn_Click(object sender, RoutedEventArgs e) =>
        await _backend.SendCommandAsync(new PipeCommandRequest { Action = "SELECT_PRESET", StringArg = DistancePreset.Near.ToString() });
    private async void SetMediumBtn_Click(object sender, RoutedEventArgs e) =>
        await _backend.SendCommandAsync(new PipeCommandRequest { Action = "SELECT_PRESET", StringArg = DistancePreset.Medium.ToString() });
    private async void SetFarBtn_Click(object sender, RoutedEventArgs e) =>
        await _backend.SendCommandAsync(new PipeCommandRequest { Action = "SELECT_PRESET", StringArg = DistancePreset.Far.ToString() });
    private async void SetCustomBtn_Click(object sender, RoutedEventArgs e) =>
        await _backend.SendCommandAsync(new PipeCommandRequest { Action = "SELECT_PRESET", StringArg = DistancePreset.CustomCalibrated.ToString() });

    private async void StartCalBtn_Click(object sender, RoutedEventArgs e)
    {
        string action = _backend.Latest.CalibrationPhase == CalibrationUiPhase.Idle ? "START_CAL_NEAR" : "CANCEL_CAL";
        await _backend.SendCommandAsync(new PipeCommandRequest { Action = action });
    }

    private async void CalStep2Btn_Click(object sender, RoutedEventArgs e) =>
        await _backend.SendCommandAsync(new PipeCommandRequest { Action = "START_CAL_FAR", DoubleArg = _backend.Latest.CalibrationNearRssi });

    private async void LeaveMinusBtn_Click(object sender, RoutedEventArgs e) =>
        await PushConfigUpdateAsync(c => c.LeaveConfirmSeconds = Math.Max(1, c.LeaveConfirmSeconds - 1));
    private async void LeavePlusBtn_Click(object sender, RoutedEventArgs e) =>
        await PushConfigUpdateAsync(c => c.LeaveConfirmSeconds = Math.Min(15, c.LeaveConfirmSeconds + 1));
    private async void DisconnectMinusBtn_Click(object sender, RoutedEventArgs e) =>
        await PushConfigUpdateAsync(c => c.SignalLostTimeoutSeconds = Math.Max(3, c.SignalLostTimeoutSeconds - 1));
    private async void DisconnectPlusBtn_Click(object sender, RoutedEventArgs e) =>
        await PushConfigUpdateAsync(c => c.SignalLostTimeoutSeconds = Math.Min(20, c.SignalLostTimeoutSeconds + 1));

    private async void PowerToggle_Click(object sender, RoutedEventArgs e) =>
        await PushConfigUpdateAsync(c => c.SleepDisplayOnLock = SleepDisplayToggle.IsChecked == true);

    private async void BatteryStandbyCombo_SelectionChanged(object sender, SelectionChangedEventArgs e)
    {
        if (_suppressUiEvents) return;
        if (BatteryStandbyCombo.SelectedItem is ComboBoxItem item && item.Tag is string t && int.TryParse(t, out int mins))
            await PushConfigUpdateAsync(c => c.BatteryStandbyMinutes = mins);
    }

    private async void SecuritySelfTestBtn_Click(object sender, RoutedEventArgs e) =>
        await _backend.SendCommandAsync(new PipeCommandRequest { Action = "SELF_TEST" });

    private async void SecurityToggle_Click(object sender, RoutedEventArgs e) =>
        await PushConfigUpdateAsync(c =>
        {
            c.EnableMeetingProtection = MeetingProtToggle.IsChecked == true;
            c.OnlyUnlockAutoLockedSession = OnlyAutoLockToggle.IsChecked == true;
            c.ClearPasswordOnCircuitBreak = ClearOnFailToggle.IsChecked == true;
        });

    private async void ModeABtn_Click(object sender, RoutedEventArgs e) =>
        await PushConfigUpdateAsync(c => c.UnlockMode = UnlockMode.FullAutoCredentialProvider);

    private async void ModeBBtn_Click(object sender, RoutedEventArgs e) =>
        await PushConfigUpdateAsync(c => c.UnlockMode = UnlockMode.WakeOnly);

    private async void SaveWinCredBtn_Click(object sender, RoutedEventArgs e)
    {
        string user = WinUserBox.Text.Trim();
        string pwd = WinPasswordBox.Password;
        if (string.IsNullOrEmpty(pwd)) return;
        var resp = await _backend.SendCommandAsync(new PipeCommandRequest
        {
            Action = "SAVE_WIN_CREDENTIAL_EX",
            StringArg = string.IsNullOrEmpty(user) ? Environment.UserName : user,
            StringArg2 = pwd
        });
        WinPasswordBox.Clear();
        WinCredFeedbackText.Visibility = Visibility.Visible;
        WinCredFeedbackText.Text = resp?.Ok == true
            ? "已加密存入本机安全存储（DPAPI）。"
            : $"保存失败：{resp?.Error ?? "未知错误"}";
    }

    private async void ClearWinCredBtn_Click(object sender, RoutedEventArgs e)
    {
        await _backend.SendCommandAsync(new PipeCommandRequest { Action = "CLEAR_WIN_CREDENTIAL" });
        WinCredFeedbackText.Visibility = Visibility.Visible;
        WinCredFeedbackText.Text = "已清除本机安全存储中的 Windows 登录密码。";
    }

    private void LaunchAtLoginToggle_Click(object sender, RoutedEventArgs e)
    {
        if (_suppressUiEvents) return;
        _backend.SetLaunchAtLogin(LaunchAtLoginToggle.IsChecked == true);
    }

    private void RenderUpdateState(AppUpdateState st)
    {
        _suppressUiEvents = true;
        AutoCheckUpdateToggle.IsChecked = _updater.AutoCheckEnabled;
        _suppressUiEvents = false;

        SettingsUpdateBar.Visibility = st.Kind == UpdatePhaseKind.Downloading ? Visibility.Visible : Visibility.Collapsed;
        SettingsUpdateBar.Value = st.Progress;

        CheckUpdateBtn.Visibility = st.Kind is UpdatePhaseKind.Idle or UpdatePhaseKind.UpToDate or UpdatePhaseKind.Checking
            ? Visibility.Visible : Visibility.Collapsed;
        CheckUpdateBtn.Content = st.Kind == UpdatePhaseKind.Checking ? "检查中..." : "检查更新";
        CheckUpdateBtn.IsEnabled = st.Kind != UpdatePhaseKind.Checking;

        InstallUpdateBtn.Visibility = st.Kind is UpdatePhaseKind.Available or UpdatePhaseKind.Downloading or UpdatePhaseKind.Installing
            ? Visibility.Visible : Visibility.Collapsed;
        bool isModeA = _backend.IsUsingSystemService || _backend.Latest.Diagnostics.IsCredentialProviderRegistered;
        InstallUpdateBtn.Content = st.Kind == UpdatePhaseKind.Available
            ? (isModeA ? "升级服务并重启" : "立即更新并重启")
            : "更新中...";
        InstallUpdateBtn.IsEnabled = st.Kind == UpdatePhaseKind.Available;

        WebReleaseBtn.Visibility = st.Kind == UpdatePhaseKind.Failed ? Visibility.Visible : Visibility.Collapsed;
        if (st.Kind == UpdatePhaseKind.Failed)
        {
            CheckUpdateBtn.Visibility = Visibility.Visible;
            CheckUpdateBtn.Content = "重试";
            CheckUpdateBtn.IsEnabled = true;
        }

        UpdateStatusText.Text = string.IsNullOrWhiteSpace(st.Message)
            ? "通过 GitHub Releases 安全校验 SHA-256 并一键升级"
            : st.Message;
        UpdateStatusText.Foreground = SeverityBrush(st.Kind switch
        {
            UpdatePhaseKind.Available => UiSeverity.Normal,
            UpdatePhaseKind.Failed => UiSeverity.Warning,
            _ => UiSeverity.Muted
        });
    }

    private async void CheckUpdateBtn_Click(object sender, RoutedEventArgs e) =>
        await _updater.CheckForUpdatesAsync(userInitiated: true);

    private async void InstallUpdateBtn_Click(object sender, RoutedEventArgs e)
    {
        bool isModeA = _backend.IsUsingSystemService || _backend.Latest.Diagnostics.IsCredentialProviderRegistered;
        await _updater.DownloadAndInstallAsync(isModeA, () => Dispatcher.BeginInvoke(_exitApp));
    }

    private void WebReleaseBtn_Click(object sender, RoutedEventArgs e) => _updater.OpenReleasesPage();

    private void AutoCheckUpdateToggle_Click(object sender, RoutedEventArgs e)
    {
        if (_suppressUiEvents) return;
        _updater.AutoCheckEnabled = AutoCheckUpdateToggle.IsChecked == true;
    }
}
