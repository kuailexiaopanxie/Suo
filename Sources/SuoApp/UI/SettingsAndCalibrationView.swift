import Charts
import CoreBluetooth
import SwiftUI
import SuoCore

struct SettingsAndCalibrationView: View {
    private static let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f
    }()

    @ObservedObject var coordinator: AppCoordinator

    @State private var passwordInput: String = ""
    @State private var passwordSaveFeedback: String?
    @State private var isEditingDeviceName: Bool = false
    @State private var deviceNameDraft: String = ""
    @State private var showAdvancedCryptoDetails: Bool = false
    @State private var showSignalChart: Bool = false
    @State private var showTechDiagnostics: Bool = false

    @Namespace private var topTabNamespace
    @Namespace private var subScopeNamespace

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            topNavigationBar

            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    switch coordinator.selectedSettingsTab {
                    case .pairing:
                        pairingTabContent
                    case .presetsAndPower:
                        distanceAndPowerTabContent
                    case .security:
                        securityAndDiagnosticsTabContent
                    }
                }
                .padding(.horizontal, 20)
                .padding(.top, 8)
                .padding(.bottom, 22)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .ignoresSafeArea(edges: .top)
        .frame(minWidth: 680, idealWidth: 720, minHeight: 500, idealHeight: 590)
        .background(SesameTheme.canvasBg)
        .background(WindowTitlebarAligner(targetCenterYFromTop: 20))
        .onAppear {
            coordinator.refreshSystemPermissionsAndStatus()
        }
    }

    // MARK: - Top Horizontal Navigation Bar (Aligned on Exact Horizontal Line with Close Button)

    private var topNavigationBar: some View {
        ZStack {
            HStack(spacing: 0) {
                HStack(spacing: 7) {
                    SesameDoorArtwork(
                        isOpen: coordinator.state.isDoorOpen,
                        inkColor: SesameTheme.textPrimary,
                        holeColor: SesameTheme.canvasBg
                    )
                    .frame(width: 19, height: 19)

                    Text("芝麻开门")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(SesameTheme.textPrimary)
                }
                .padding(.leading, 72)

                Spacer()

                HStack(spacing: 10) {
                    HStack(spacing: 5) {
                        NativeStatusDot(color: SesameTheme.color(for: topBarStatus.severity), size: 6)
                        Text(topBarStatus.label)
                            .font(.system(size: 11.5))
                            .foregroundStyle(SesameTheme.textSecondary)
                    }

                    Button {
                        coordinator.refreshSystemPermissionsAndStatus()
                        if coordinator.config.hasCompanionSecret && !coordinator.hasFreshVerifiedResponse {
                            coordinator.retryCompanionConnection()
                        }
                    } label: {
                        Image(systemName: "arrow.clockwise")
                            .font(.system(size: 12.5, weight: .regular))
                            .foregroundStyle(SesameTheme.textSecondary)
                            .frame(width: 24, height: 24)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("刷新状态")
                }
            }

            // Center-locked Smooth Sliding Top Tab Strip
            HStack(spacing: 4) {
                ForEach(SettingsTab.allCases) { tab in
                    let selected = (coordinator.selectedSettingsTab == tab)
                    Button {
                        withAnimation(.spring(response: 0.24, dampingFraction: 0.84)) {
                            coordinator.selectedSettingsTab = tab
                        }
                    } label: {
                        Text(tab.rawValue)
                            .font(.system(size: 13, weight: selected ? .medium : .regular))
                            .foregroundStyle(selected ? SesameTheme.textPrimary : SesameTheme.textSecondary)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 5)
                            .background {
                                if selected {
                                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                                        .fill(SesameTheme.surface)
                                        .overlay(
                                            RoundedRectangle(cornerRadius: 7, style: .continuous)
                                                .stroke(SesameTheme.border, lineWidth: 1)
                                        )
                                        .matchedGeometryEffect(id: "topTabHighlight", in: topTabNamespace)
                                }
                            }
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .padding(.horizontal, 16)
        .frame(height: 40)
    }

    private var topBarStatus: StatusIndicatorValue {
        switch coordinator.selectedSettingsTab {
        case .pairing:
            return coordinator.authIndicator
        case .presetsAndPower:
            return StatusIndicatorValue(label: coordinator.config.distancePreset.title, severity: .normal)
        case .security:
            if coordinator.menuBarAlert != nil {
                return StatusIndicatorValue(label: "需关注", severity: coordinator.menuBarAlert?.severity ?? .warning)
            }
            return StatusIndicatorValue(label: "6 项正常", severity: .normal)
        }
    }

    // MARK: - Tab 1: 设备认主

    private var pairingTabContent: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 8) {
                HStack(spacing: 2) {
                    subScopePill("已认主设备", active: !isShowingQRCode) {
                        if isShowingQRCode {
                            coordinator.cancelCompanionQRPairing()
                        }
                    }
                    subScopePill("扫码配对", active: isShowingQRCode) {
                        if !isShowingQRCode {
                            coordinator.startCompanionQRPairing()
                        }
                    }
                }
                .padding(2)
                .background(SesameTheme.segTrack, in: RoundedRectangle(cornerRadius: 8, style: .continuous))

                Spacer()

                Text("将 iPhone 与这台 Mac 建立安全连接")
                    .font(.system(size: 11.5))
                    .foregroundStyle(SesameTheme.textMuted)
            }

            NativeGroupedBox {
                // Row 1: Bound Sesame Device
                HStack(alignment: .center, spacing: 12) {
                    SesameSeedArtwork(
                        seedColor: coordinator.config.hasCompanionSecret ? SesameTheme.textPrimary : SesameTheme.textMuted,
                        highlightColor: SesameTheme.surface
                    )
                    .frame(width: 26, height: 26)

                    VStack(alignment: .leading, spacing: 3) {
                        if isEditingDeviceName {
                            HStack(spacing: 6) {
                                TextField("输入手机名称（如：小螃蟹）", text: $deviceNameDraft)
                                    .textFieldStyle(.roundedBorder)
                                    .font(.system(size: 12.5))
                                    .frame(width: 170)
                                    .onSubmit { commitDeviceRename() }
                                Button("保存") { commitDeviceRename() }
                                    .buttonStyle(NativeSoftButtonStyle(compact: true))
                                Button("取消") { isEditingDeviceName = false }
                                    .buttonStyle(NativeOutlineButtonStyle(compact: true))
                            }
                        } else {
                            HStack(spacing: 7) {
                                Text(coordinator.config.hasCompanionSecret ? coordinator.boundDeviceShortName : "尚未认主 iPhone")
                                    .font(.system(size: 13.5, weight: .semibold))
                                    .foregroundStyle(SesameTheme.textPrimary)

                                if coordinator.config.hasCompanionSecret {
                                    Button {
                                        deviceNameDraft = coordinator.boundDeviceShortName
                                        isEditingDeviceName = true
                                    } label: {
                                        Image(systemName: "pencil")
                                            .font(.system(size: 10.5))
                                            .foregroundStyle(SesameTheme.textMuted)
                                            .frame(width: 18, height: 18)
                                            .contentShape(Rectangle())
                                    }
                                    .buttonStyle(.plain)
                                    .help("修改手机展示名称")
                                }

                                Text(pairingBadge.label)
                                    .font(.system(size: 11.5, weight: .medium))
                                    .foregroundStyle(SesameTheme.color(for: pairingBadge.severity))

                                if coordinator.config.hasCompanionSecret {
                                    Text("\(coordinator.connectionIndicator.label) · \(coordinator.authIndicator.label)")
                                        .font(.system(size: 12))
                                        .foregroundStyle(SesameTheme.textMuted)
                                }
                            }
                        }

                        HStack(spacing: 5) {
                            NativeStatusDot(color: SesameTheme.color(for: pairingBadge.severity), size: 5.5)
                            Text(pairingDeviceSubtitle)
                                .font(.system(size: 12))
                                .foregroundStyle(SesameTheme.textSecondary)
                                .lineLimit(1)
                        }
                    }

                    Spacer(minLength: 8)

                    HStack(spacing: 8) {
                        if coordinator.config.hasCompanionSecret {
                            Button("解除认主") {
                                isEditingDeviceName = false
                                coordinator.unbindCompanionDevice()
                            }
                            .buttonStyle(NativeOutlineButtonStyle())
                        }

                        Button(coordinator.config.hasCompanionSecret ? "重新生成暗号" : "生成配对二维码") {
                            coordinator.startCompanionQRPairing()
                        }
                        .buttonStyle(NativeSoftButtonStyle())

                        Toggle("", isOn: $coordinator.config.isMonitoringEnabled)
                            .toggleStyle(NativeSlidingSwitchStyle())
                            .labelsHidden()
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 14)

                // Row 2: Active QR Code / Pairing Feedback Row
                if case .idle = coordinator.blePairingState {
                    // Compact idle hint only when no device is bound yet
                    if !coordinator.config.hasCompanionSecret {
                        NativeHairline()
                        HStack {
                            Text("点击上方「生成配对二维码」，打开 iPhone「芝麻」扫码即可完成安全连接，无需登录 iCloud。")
                                .font(.system(size: 12))
                                .foregroundStyle(SesameTheme.textSecondary)
                            Spacer()
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 12)
                    }
                } else {
                    NativeHairline()
                    qrPairingRow
                        .padding(.horizontal, 16)
                        .padding(.vertical, 14)
                }

                NativeHairline()

                // Row 3: Collapsible Advanced Crypto Info
                VStack(alignment: .leading, spacing: 0) {
                    Button {
                        withAnimation(.easeInOut(duration: 0.18)) {
                            showAdvancedCryptoDetails.toggle()
                        }
                    } label: {
                        HStack {
                            Spacer()
                            HStack(spacing: 4) {
                                Text("高级加密详情")
                                Image(systemName: showAdvancedCryptoDetails ? "chevron.up" : "chevron.down")
                                    .font(.system(size: 10))
                            }
                            .font(.system(size: 12))
                            .foregroundStyle(SesameTheme.textSecondary)
                            Spacer()
                        }
                        .overlay(alignment: .trailing) {
                            Text("32 字节本地安全密钥 · 防重放")
                                .font(.system(size: 11))
                                .foregroundStyle(SesameTheme.textMuted)
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)

                    if showAdvancedCryptoDetails {
                        NativeHairline()
                        VStack(alignment: .leading, spacing: 6) {
                            advancedMetaLine("密钥规格", "32 字节（256-bit）随机共享密钥，仅存双端本机安全存储")
                            advancedMetaLine("身份验证算法", "HMAC-SHA256 双向挑战-响应，单次随机数防重放")
                            advancedMetaLine("密钥交换方式", "3 分钟一次性光学二维码交换，彻底解耦 iCloud")
                            advancedMetaLine("本机设备标识", coordinator.config.macDeviceID.uuidString)
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 11)
                    }
                }
            }

            // Quiet Status Legend Strip
            Button {
                coordinator.selectedSettingsTab = .security
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "checkmark.shield")
                        .font(.system(size: 13))
                        .foregroundStyle(SesameTheme.textSecondary)
                    Text("配对状态区分")
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(SesameTheme.textPrimary)
                    Text("身份验证通过（绿） · 等待扫码或验证中（橙） · 配对失败或已过期（红）")
                        .font(.system(size: 12))
                        .foregroundStyle(SesameTheme.textSecondary)
                        .lineLimit(1)
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.system(size: 11))
                        .foregroundStyle(SesameTheme.textMuted)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 11)
                .background(SesameTheme.surface, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .stroke(SesameTheme.border, lineWidth: 1)
                )
            }
            .buttonStyle(.plain)

            // Bottom Quiet Utility Row
            HStack(spacing: 6) {
                Text("iPhone 端「芝麻」未安装？")
                    .font(.system(size: 12))
                    .foregroundStyle(SesameTheme.textSecondary)
                Text("用 Xcode 打开 iOSCompanion/SuoCompanion.xcodeproj 编译到真机")
                    .font(.system(size: 12))
                    .foregroundStyle(SesameTheme.textMuted)
                    .lineLimit(1)
                Spacer()
                Button("查看安全自检 ›") {
                    coordinator.selectedSettingsTab = .security
                }
                .buttonStyle(.plain)
                .font(.system(size: 12))
                .foregroundStyle(SesameTheme.textSecondary)
            }
            .padding(.horizontal, 2)
        }
    }

    private var isShowingQRCode: Bool {
        if case .waitingForQRScan = coordinator.blePairingState { return true }
        return false
    }

    private var pairingBadge: StatusIndicatorValue {
        if case .failed = coordinator.blePairingState {
            return StatusIndicatorValue(label: "配对失败", severity: .error)
        }
        if case .waitingForQRScan = coordinator.blePairingState {
            return StatusIndicatorValue(label: "等待扫码", severity: .warning)
        }
        guard coordinator.config.hasCompanionSecret else {
            return StatusIndicatorValue(label: "未认主", severity: .muted)
        }
        if coordinator.hasActiveCredentialMismatch {
            return StatusIndicatorValue(label: "验证失败", severity: .error)
        }
        if coordinator.hasFreshVerifiedResponse {
            return StatusIndicatorValue(label: "已认主", severity: .normal)
        }
        return StatusIndicatorValue(label: "已认主", severity: .warning)
    }

    private var pairingDeviceSubtitle: String {
        guard coordinator.config.hasCompanionSecret else {
            return "尚未建立连接，请点击「生成配对二维码」完成认主"
        }
        if coordinator.hasActiveCredentialMismatch {
            return "身份验证失败，请点击「重新生成暗号」重新扫码"
        }
        if coordinator.hasActiveResponseTimeout {
            return "手机响应超时，请确保 iPhone 蓝牙开启且「芝麻」在后台运行"
        }
        if coordinator.hasFreshVerifiedResponse {
            return "已认主 iPhone，设备身份验证正常 · \(coordinator.currentReferenceDistanceText)"
        }
        if coordinator.isCompanionConnected {
            return "芝麻已连接，正在完成身份验证..."
        }
        return "已认主，等待 iPhone 靠近自动重连"
    }

    @ViewBuilder
    private var qrPairingRow: some View {
        switch coordinator.blePairingState {
        case .idle:
            EmptyView()

        case .waitingForQRScan(let qrContent, _):
            HStack(alignment: .center, spacing: 16) {
                if let qrImg = SuoCompanionGATTServer.generateQRCodeImage(from: qrContent, size: 136) {
                    ZStack {
                        Image(nsImage: qrImg)
                            .interpolation(.none)
                            .resizable()
                            .frame(width: 108, height: 108)
                            .padding(6)
                            .background(Color.white, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 8, style: .continuous)
                                    .stroke(SesameTheme.border, lineWidth: 1)
                            )
                        ZStack {
                            Circle()
                                .fill(Color.white)
                                .frame(width: 24, height: 24)
                                .overlay(Circle().stroke(SesameTheme.border, lineWidth: 1))
                            SesameSeedArtwork(seedColor: Color(red: 0.114, green: 0.114, blue: 0.122), highlightColor: .white)
                                .frame(width: 13, height: 13)
                        }
                    }
                }

                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 8) {
                        Text("等待 iPhone 扫描二维码")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(SesameTheme.textPrimary)

                        if !coordinator.qrCountdownText.isEmpty {
                            Text("剩余 \(coordinator.qrCountdownText)")
                                .font(.system(size: 11, weight: .medium, design: .monospaced))
                                .foregroundStyle(SesameTheme.textSecondary)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(SesameTheme.softButtonFill, in: RoundedRectangle(cornerRadius: 4))
                        }
                    }

                    Text("打开 iPhone「芝麻」App 扫描左侧二维码，即可与这台 Mac 建立安全连接；配对完成后二维码自动失效，无需登录 iCloud。")
                        .font(.system(size: 12))
                        .foregroundStyle(SesameTheme.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)

                    HStack(spacing: 8) {
                        Button("重新生成二维码") {
                            coordinator.startCompanionQRPairing()
                        }
                        .buttonStyle(NativeSoftButtonStyle(compact: true))

                        Button("收起二维码") {
                            coordinator.cancelCompanionQRPairing()
                        }
                        .buttonStyle(NativeOutlineButtonStyle(compact: true))
                    }
                    .padding(.top, 2)
                }
                Spacer(minLength: 0)
            }

        case .pairedSuccessfully(let deviceName):
            HStack(spacing: 8) {
                NativeStatusDot(color: SesameTheme.green, size: 7)
                Text("已认主 \(deviceName)，设备身份验证正常。")
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(SesameTheme.green)
                Spacer()
                Button("完成") {
                    coordinator.cancelCompanionQRPairing()
                }
                .buttonStyle(NativeOutlineButtonStyle(compact: true))
            }

        case .failed(let msg):
            HStack(spacing: 8) {
                NativeStatusDot(color: SesameTheme.red, size: 7)
                Text(msg.contains("过期") ? "二维码已过期，请重新生成。" : "配对失败，请重新扫描二维码。")
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(SesameTheme.red)
                Spacer()
                Button("重新生成") {
                    coordinator.startCompanionQRPairing()
                }
                .buttonStyle(NativeSoftButtonStyle(compact: true))
            }
        }
    }

    private func subScopePill(_ title: String, active: Bool, action: @escaping () -> Void) -> some View {
        Button {
            withAnimation(.spring(response: 0.24, dampingFraction: 0.84)) {
                action()
            }
        } label: {
            Text(title)
                .font(.system(size: 12, weight: active ? .medium : .regular))
                .foregroundStyle(active ? SesameTheme.textPrimary : SesameTheme.textSecondary)
                .padding(.horizontal, 11)
                .padding(.vertical, 5)
                .background {
                    if active {
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(SesameTheme.surface)
                            .overlay(
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .stroke(SesameTheme.border, lineWidth: 0.8)
                            )
                            .matchedGeometryEffect(id: "subScopeHighlight", in: subScopeNamespace)
                    }
                }
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func commitDeviceRename() {
        coordinator.updateCustomCompanionName(deviceNameDraft)
        isEditingDeviceName = false
    }

    private func advancedMetaLine(_ key: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(key)
                .font(.system(size: 11.5))
                .foregroundStyle(SesameTheme.textMuted)
                .frame(width: 92, alignment: .leading)
            Text(value)
                .font(.system(size: 11.5, design: .monospaced))
                .foregroundStyle(SesameTheme.textSecondary)
                .textSelection(.enabled)
        }
    }

    // MARK: - Tab 2: 距离档位与电源

    private var distanceAndPowerTabContent: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("距离档位与实景标定")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(SesameTheme.textSecondary)
                Spacer()
                Text("档位调节感应灵敏度，米数为参考估算距离")
                    .font(.system(size: 11.5))
                    .foregroundStyle(SesameTheme.textMuted)
            }
            .padding(.horizontal, 2)

            NativeGroupedBox {
                // Row 1: Distance Preset Segmented Selector
                HStack(spacing: 16) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("关门距离档位")
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(SesameTheme.textPrimary)
                        Text("基于工位基准自动设定关门与开门缓冲区间，减少临界抖动")
                            .font(.system(size: 11.5))
                            .foregroundStyle(SesameTheme.textMuted)
                    }
                    Spacer()
                    NativeSlidingSegmentedControl(
                        options: DistancePreset.allCases,
                        selection: Binding(
                            get: { coordinator.config.distancePreset },
                            set: { coordinator.selectDistancePreset($0) }
                        ),
                        titleProvider: { $0.title },
                        fontSize: 11.5,
                        verticalPadding: 5,
                        fillWidth: true,
                        showTrack: true
                    )
                    .frame(width: 280)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)

                NativeHairline()

                // Row 2: Compact 3-Column Inline Thresholds + Two-Step Calibration Action
                VStack(alignment: .leading, spacing: 10) {
                    HStack(alignment: .center, spacing: 0) {
                        thresholdMetric(
                            title: "工位基准",
                            value: coordinator.referenceDistanceText(for: coordinator.config.calibratedNearRSSI),
                            color: SesameTheme.textPrimary
                        )

                        Rectangle().fill(SesameTheme.divider).frame(width: 1, height: 28).padding(.trailing, 18)

                        thresholdMetric(
                            title: "开门返回线",
                            value: coordinator.referenceDistanceText(for: coordinator.config.unlockThresholdRSSI),
                            color: SesameTheme.green
                        )

                        Rectangle().fill(SesameTheme.divider).frame(width: 1, height: 28).padding(.trailing, 18)

                        thresholdMetric(
                            title: "关门锁屏线",
                            value: coordinator.referenceDistanceText(for: coordinator.config.lockThresholdRSSI),
                            color: SesameTheme.orange
                        )

                        Rectangle().fill(SesameTheme.divider).frame(width: 1, height: 28).padding(.trailing, 18)

                        if coordinator.calibrationPhase != .idle {
                            Button("取消标定") {
                                coordinator.cancelCalibration()
                            }
                            .buttonStyle(NativeOutlineButtonStyle())
                        } else {
                            Button("两步实景标定") {
                                coordinator.startCalibrationStep1Near()
                            }
                            .buttonStyle(NativeSoftButtonStyle())
                            .disabled(!coordinator.config.hasBoundTarget)
                        }
                    }

                    calibrationProgressView
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)

                NativeHairline()

                // Row 3: Leave Confirm Time
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("离开确认时间")
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(SesameTheme.textPrimary)
                        Text("离开超过关门线后的确认等待，同时检测键鼠操作防误锁")
                            .font(.system(size: 11.5))
                            .foregroundStyle(SesameTheme.textMuted)
                    }
                    Spacer()
                    HStack(spacing: 8) {
                        Text("\(Int(coordinator.config.leaveConfirmSeconds)) 秒")
                            .font(.system(size: 12.5, weight: .medium, design: .monospaced))
                            .foregroundStyle(SesameTheme.textPrimary)
                        Stepper("", value: $coordinator.config.leaveConfirmSeconds, in: 1 ... 15, step: 1)
                            .labelsHidden()
                            .controlSize(.small)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 11)

                NativeHairline()

                // Row 4: Bluetooth Disconnect Wait Time
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("蓝牙断开等待时间")
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(SesameTheme.textPrimary)
                        Text("超出此时间未收到手机有效响应则按离开自动锁屏")
                            .font(.system(size: 11.5))
                            .foregroundStyle(SesameTheme.textMuted)
                    }
                    Spacer()
                    HStack(spacing: 8) {
                        Text("\(Int(coordinator.config.signalLostTimeoutSeconds)) 秒")
                            .font(.system(size: 12.5, weight: .medium, design: .monospaced))
                            .foregroundStyle(SesameTheme.textPrimary)
                        Stepper("", value: $coordinator.config.signalLostTimeoutSeconds, in: 3 ... 20, step: 1)
                            .labelsHidden()
                            .controlSize(.small)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 11)
            }

            Text("MacBook 电源与合盖策略")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(SesameTheme.textSecondary)
                .padding(.horizontal, 2)
                .padding(.top, 2)

            NativeGroupedBox {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("自动关门落锁后立即熄灭显示器")
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(SesameTheme.textPrimary)
                        Text("离开时同步关闭屏幕背光，兼顾省电与防窥")
                            .font(.system(size: 11.5))
                            .foregroundStyle(SesameTheme.textMuted)
                    }
                    Spacer()
                    Toggle("", isOn: $coordinator.config.sleepDisplayOnLock)
                        .toggleStyle(NativeSlidingSwitchStyle())
                        .labelsHidden()
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 11)

                NativeHairline()

                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("电池供电浅休眠守候时长")
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(SesameTheme.textPrimary)
                        Text("未接外屏合盖时立即进入深度休眠，放包绝不发热")
                            .font(.system(size: 11.5))
                            .foregroundStyle(SesameTheme.textMuted)
                    }
                    Spacer()
                    Picker("", selection: $coordinator.config.batteryStandbyMinutes) {
                        Text("不保持（最省电）").tag(0)
                        Text("10 分钟").tag(10)
                        Text("20 分钟（推荐）").tag(20)
                        Text("30 分钟").tag(30)
                        Text("60 分钟").tag(60)
                    }
                    .labelsHidden()
                    .frame(width: 170)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 11)
            }

            // Collapsible Signal Trend Chart (Collapsed by default)
            VStack(alignment: .leading, spacing: 8) {
                Button {
                    withAnimation(.easeInOut(duration: 0.18)) {
                        showSignalChart.toggle()
                    }
                } label: {
                    HStack(spacing: 6) {
                        Text("信号趋势图（\(coordinator.liveCadenceLabel)）")
                            .font(.system(size: 12))
                            .foregroundStyle(SesameTheme.textSecondary)
                        Image(systemName: showSignalChart ? "chevron.up" : "chevron.down")
                            .font(.system(size: 10))
                            .foregroundStyle(SesameTheme.textMuted)
                        Spacer()
                        Text("当前：\(coordinator.powerStatusBadge)")
                            .font(.system(size: 11.5))
                            .foregroundStyle(SesameTheme.textMuted)
                    }
                    .padding(.horizontal, 2)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                if showSignalChart {
                    NativeGroupedBox {
                        VStack(alignment: .leading, spacing: 8) {
                            HStack {
                                Text(coordinator.signalTrendPlainText)
                                    .font(.system(size: 12))
                                    .foregroundStyle(SesameTheme.textSecondary)
                                Spacer()
                                if let rssi = coordinator.currentFilteredRSSI, coordinator.hasFreshVerifiedResponse {
                                    Text(String(format: "%.0f dBm", rssi))
                                        .font(.system(size: 11.5, design: .monospaced))
                                        .foregroundStyle(SesameTheme.textMuted)
                                }
                            }

                            if coordinator.rssiSamples.count >= 2 {
                                Chart(coordinator.rssiSamples) { sample in
                                    AreaMark(
                                        x: .value("时间", sample.timestamp),
                                        yStart: .value("下界", -98),
                                        yEnd: .value("信号强度", sample.filteredRSSI)
                                    )
                                    .foregroundStyle(
                                        LinearGradient(
                                            colors: [SesameTheme.textPrimary.opacity(0.12), SesameTheme.textPrimary.opacity(0.0)],
                                            startPoint: .top,
                                            endPoint: .bottom
                                        )
                                    )

                                    LineMark(
                                        x: .value("时间", sample.timestamp),
                                        y: .value("信号强度", sample.filteredRSSI)
                                    )
                                    .foregroundStyle(SesameTheme.textPrimary)
                                    .lineStyle(StrokeStyle(lineWidth: 1.8, lineCap: .round))

                                    RuleMark(y: .value("开门线", coordinator.config.unlockThresholdRSSI))
                                        .foregroundStyle(SesameTheme.green)
                                        .lineStyle(StrokeStyle(lineWidth: 1, dash: [4, 4]))

                                    RuleMark(y: .value("关门线", coordinator.config.lockThresholdRSSI))
                                        .foregroundStyle(SesameTheme.orange)
                                        .lineStyle(StrokeStyle(lineWidth: 1, dash: [4, 4]))
                                }
                                .chartYScale(domain: -98 ... -35)
                                .frame(height: 110)
                            } else {
                                Text("手机完成连接与身份验证后，此处将实时绘制信号变化曲线。")
                                    .font(.system(size: 11.5))
                                    .foregroundStyle(SesameTheme.textMuted)
                                    .frame(maxWidth: .infinity, minHeight: 60, alignment: .center)
                            }
                        }
                        .padding(14)
                    }
                }
            }
        }
    }

    private func thresholdMetric(title: String, value: String, color: Color) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .font(.system(size: 11))
                .foregroundStyle(SesameTheme.textMuted)
            Text(value)
                .font(.system(size: 14, weight: .semibold, design: .monospaced))
                .foregroundStyle(color)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private var calibrationProgressView: some View {
        switch coordinator.calibrationPhase {
        case .idle:
            EmptyView()
        case .samplingNear(let progress):
            VStack(alignment: .leading, spacing: 5) {
                Text("第 1 步：请保持日常工位坐姿，把手机放在平时位置（桌面或口袋）...")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(SesameTheme.textPrimary)
                ProgressView(value: progress).tint(SesameTheme.green)
            }
        case .readyForFar(let nearRSSI):
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("第 1 步完成（工位基准已记录）")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(SesameTheme.green)
                    Text("第 2 步：携带手机走到期望自动关门的位置站定，点击右侧采集。")
                        .font(.system(size: 11.5))
                        .foregroundStyle(SesameTheme.textSecondary)
                }
                Spacer()
                Button("采集关门点 (4.5s)") {
                    coordinator.startCalibrationStep2Far(nearRSSI: nearRSSI)
                }
                .buttonStyle(NativeSoftButtonStyle(compact: true))
            }
        case .samplingFar(_, let progress):
            VStack(alignment: .leading, spacing: 5) {
                Text("正在采集离开位置信号，请保持站定...")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(SesameTheme.textPrimary)
                ProgressView(value: progress).tint(SesameTheme.orange)
            }
        case .completed:
            Text("实景标定已完成并自动生效。")
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(SesameTheme.green)
        case .failed(let msg):
            Text(msg)
                .font(.system(size: 11.5))
                .foregroundStyle(SesameTheme.red)
        }
    }

    // MARK: - Tab 3: 安全防护与自检 (+ Collapsible Technical Diagnostics)

    private var securityAndDiagnosticsTabContent: some View {
        VStack(alignment: .leading, spacing: 14) {
            // Section 1: 6-Item Plain-Language Self-Check
            HStack {
                Text("运行状态自检")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(SesameTheme.textSecondary)
                Spacer()
                Button(coordinator.isRunningSelfTest ? "自检中..." : "一键自检开关门") {
                    coordinator.runSelfTestLockAndUnlock()
                }
                .buttonStyle(NativeOutlineButtonStyle(compact: true))
                .disabled(coordinator.isRunningSelfTest)
            }
            .padding(.horizontal, 2)

            NativeGroupedBox {
                diagRow("设备连接", connectionDiagStatus.severity, connectionDiagStatus.label, connectionDiagDetail)
                NativeHairline()
                diagRow("身份验证", authDiagStatus.severity, authDiagStatus.label, authDiagDetail)
                NativeHairline()
                diagRow("响应状态", responseDiagStatus.severity, responseDiagStatus.label, "仅有效验证后更新", mono: true)
                NativeHairline()
                diagRow("信号更新", signalDiagStatus.severity, signalDiagStatus.label, coordinator.signalTrendPlainText)
                NativeHairline()
                diagRow("自动锁屏", autoLockDiagStatus.severity, autoLockDiagStatus.label, autoLockDiagDetail)
                NativeHairline()
                diagRow("解锁授权", unlockAuthDiagStatus.severity, unlockAuthDiagStatus.label, unlockAuthDiagDetail)
            }

            // Section 2: Security Rules & Local Secure Storage
            Text("安全防护与本机安全存储")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(SesameTheme.textSecondary)
                .padding(.horizontal, 2)
                .padding(.top, 2)

            NativeGroupedBox {
                toggleRow(
                    "视频会议与全屏播放保护",
                    sub: "检测到 Zoom、腾讯会议或全屏视频时自动暂缓关门",
                    isOn: $coordinator.config.enableMeetingProtection
                )
                NativeHairline()
                toggleRow(
                    "仅对「自动离开关门」会话自动开门",
                    sub: "手动 ⌃⌘Q 锁屏后靠近不会自动解锁",
                    isOn: $coordinator.config.onlyUnlockAutoLockedSession
                )
                NativeHairline()
                toggleRow(
                    "连续 2 次解锁失败自动清除已保存密码",
                    sub: "防止系统改密后反复试错锁死账户",
                    isOn: $coordinator.config.clearPasswordOnCircuitBreak
                )
                NativeHairline()

                // Unlock mode selector
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("靠近自动解锁方式")
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(SesameTheme.textPrimary)
                        Text(coordinator.config.unlockMode == .fullAutoPassword
                             ? "靠近后自动输入本机安全存储中的密码解锁"
                             : "靠近仅自动点亮屏幕，配合 Apple Watch 等系统方式解锁")
                            .font(.system(size: 11.5))
                            .foregroundStyle(SesameTheme.textMuted)
                    }
                    Spacer()
                    NativeSlidingSegmentedControl(
                        options: [UnlockMode.fullAutoPassword, .wakeOnly],
                        selection: $coordinator.config.unlockMode,
                        titleProvider: { $0 == .fullAutoPassword ? "全自动解锁" : "仅点亮屏幕" },
                        fontSize: 11.5,
                        verticalPadding: 4.5,
                        fillWidth: true,
                        showTrack: true
                    )
                    .frame(width: 176)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 10)

                if coordinator.config.unlockMode == .fullAutoPassword {
                    if !coordinator.isAccessibilityGranted {
                        NativeHairline()
                        HStack {
                            NativeStatusDot(color: SesameTheme.orange, size: 6)
                            Text("需要授予辅助功能权限，才能在锁屏界面自动解锁")
                                .font(.system(size: 12))
                                .foregroundStyle(SesameTheme.textSecondary)
                            Spacer()
                            Button("前往授权") {
                                coordinator.requestAccessibilityPermission()
                            }
                            .buttonStyle(NativeSoftButtonStyle(compact: true))
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)
                    }

                    NativeHairline()

                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 10) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("本机开机密码（仅存本机安全存储）")
                                    .font(.system(size: 13, weight: .medium))
                                    .foregroundStyle(SesameTheme.textPrimary)
                                Text(coordinator.hasKeychainPassword
                                     ? "账户 \(NSUserName()) 已加密保存，密码永不发往 iPhone"
                                     : "尚未保存开机密码，密码仅存本机安全存储")
                                    .font(.system(size: 11.5))
                                    .foregroundStyle(SesameTheme.textMuted)
                            }
                            Spacer()
                            HStack(spacing: 6) {
                                SecureField("输入以更新密码...", text: $passwordInput)
                                    .textFieldStyle(.roundedBorder)
                                    .frame(width: 148)
                                    .onSubmit { savePasswordAction() }

                                Button("保存") { savePasswordAction() }
                                    .buttonStyle(NativeSoftButtonStyle(compact: true))
                                    .disabled(passwordInput.isEmpty)

                                if coordinator.hasKeychainPassword {
                                    Button("清除") {
                                        coordinator.clearUnlockPassword()
                                        passwordSaveFeedback = "已清除本机安全存储中的开机密码"
                                    }
                                    .buttonStyle(NativeOutlineButtonStyle(compact: true))
                                }
                            }
                        }

                        if case .circuitBroken = coordinator.state {
                            HStack {
                                Text("连续解锁失败已触发安全保护，请确认开机密码后重置。")
                                    .font(.system(size: 11.5))
                                    .foregroundStyle(SesameTheme.red)
                                Spacer()
                                Button("重置保护状态") {
                                    coordinator.resetCircuitBreaker()
                                }
                                .buttonStyle(NativeOutlineButtonStyle(compact: true))
                            }
                        } else if let feedback = passwordSaveFeedback {
                            Text(feedback)
                                .font(.system(size: 11.5))
                                .foregroundStyle(SesameTheme.textSecondary)
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                }

                NativeHairline()

                toggleRow(
                    "登录 macOS 时自动启动「芝麻开门」",
                    sub: "常驻顶部菜单栏，安静守候",
                    isOn: Binding(
                        get: { coordinator.launchAtLoginEnabled },
                        set: { coordinator.setLaunchAtLogin($0) }
                    )
                )

                NativeHairline()

                LocalSigningSettingsRowView(signing: coordinator.localSigning)

                NativeHairline()

                UpdateSettingsRowView(updater: coordinator.updater)
            }

            // Section 3: Collapsible Technical Diagnostics Drawer (Default Collapsed!)
            VStack(alignment: .leading, spacing: 8) {
                Button {
                    withAnimation(.easeInOut(duration: 0.18)) {
                        showTechDiagnostics.toggle()
                    }
                } label: {
                    HStack(spacing: 6) {
                        Text("技术诊断信息")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(SesameTheme.textSecondary)
                        Image(systemName: showTechDiagnostics ? "chevron.up" : "chevron.down")
                            .font(.system(size: 10))
                            .foregroundStyle(SesameTheme.textMuted)
                        Spacer()
                    }
                    .padding(.horizontal, 2)
                    .padding(.top, 2)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                if showTechDiagnostics {
                    technicalDiagnosticsBox
                }
            }
        }
    }

    // MARK: - 6-Item Real-Data Self-Check Projections

    private var connectionDiagStatus: StatusIndicatorValue {
        if coordinator.bluetoothState != .poweredOn && coordinator.bluetoothState != .unknown {
            return StatusIndicatorValue(label: "蓝牙不可用", severity: .error)
        }
        guard coordinator.config.hasCompanionSecret else {
            return StatusIndicatorValue(label: "尚未认主", severity: .muted)
        }
        return coordinator.isCompanionConnected
            ? StatusIndicatorValue(label: "设备连接正常", severity: .normal)
            : StatusIndicatorValue(label: "芝麻连接断开", severity: .warning)
    }

    private var connectionDiagDetail: String {
        guard coordinator.config.hasCompanionSecret else { return "请先前往「设备认主」扫码" }
        return coordinator.isCompanionConnected ? coordinator.boundDeviceShortName : "请检查 iPhone 蓝牙与芝麻 App"
    }

    private var authDiagStatus: StatusIndicatorValue {
        guard coordinator.config.hasCompanionSecret else {
            return StatusIndicatorValue(label: "未检测", severity: .muted)
        }
        if coordinator.hasActiveCredentialMismatch {
            return StatusIndicatorValue(label: "身份验证失败", severity: .error)
        }
        if coordinator.hasActiveResponseTimeout {
            return StatusIndicatorValue(label: "手机响应超时", severity: .warning)
        }
        if coordinator.hasFreshVerifiedResponse {
            return StatusIndicatorValue(label: "身份验证通过", severity: .normal)
        }
        if coordinator.isCompanionConnected {
            return StatusIndicatorValue(label: "身份验证中", severity: .warning)
        }
        return StatusIndicatorValue(label: "未检测", severity: .muted)
    }

    private var authDiagDetail: String {
        if coordinator.hasActiveCredentialMismatch { return "双端安全凭据不匹配，请重新认主" }
        if coordinator.hasActiveResponseTimeout { return "暂未收到有效的手机响应" }
        if coordinator.hasFreshVerifiedResponse { return "专属安全凭据校验正常" }
        return coordinator.isCompanionConnected ? "等待手机回复首次校验" : "连接后自动执行校验"
    }

    private var responseDiagStatus: StatusIndicatorValue {
        if coordinator.hasFreshVerifiedResponse {
            return StatusIndicatorValue(label: "最近响应 \(coordinator.lastVerifiedResponseDisplay)", severity: .normal)
        }
        if coordinator.lastPacketAt != nil {
            return StatusIndicatorValue(label: "上次 \(coordinator.lastVerifiedResponseDisplay)", severity: .warning)
        }
        return StatusIndicatorValue(label: "未检测到", severity: .muted)
    }

    private var signalDiagStatus: StatusIndicatorValue {
        if coordinator.hasFreshVerifiedResponse {
            return StatusIndicatorValue(label: "信号更新正常（\(coordinator.currentReferenceDistanceText)）", severity: .normal)
        }
        return StatusIndicatorValue(label: "信号未知", severity: .muted)
    }

    private var autoLockDiagStatus: StatusIndicatorValue {
        if !coordinator.config.isMonitoringEnabled {
            return StatusIndicatorValue(label: "守护已暂停", severity: .muted)
        }
        switch coordinator.state {
        case .paused(.activeMeetingOrVideo):
            return StatusIndicatorValue(label: "会议保护暂缓", severity: .normal)
        case .paused(.temporary), .paused(.clamshellClosed):
            return StatusIndicatorValue(label: "守护已暂停", severity: .muted)
        case .paused(.noTargetDevice):
            return StatusIndicatorValue(label: "尚未就绪", severity: .muted)
        case .unknown:
            return StatusIndicatorValue(label: "蓝牙不可用", severity: .error)
        default:
            return StatusIndicatorValue(label: "离开自动锁屏已开启", severity: .normal)
        }
    }

    private var autoLockDiagDetail: String {
        if let app = coordinator.activeMeetingAppName {
            return "检测到 \(app)，已自动暂缓关门"
        }
        return coordinator.config.enableMeetingProtection ? "当前无会议或全屏暂缓" : "会议防误锁已关闭"
    }

    private var unlockAuthDiagStatus: StatusIndicatorValue {
        if case .circuitBroken = coordinator.state {
            return StatusIndicatorValue(label: "已触发安全保护", severity: .error)
        }
        if coordinator.config.unlockMode == .wakeOnly {
            return StatusIndicatorValue(label: "仅点亮屏幕模式", severity: .normal)
        }
        if coordinator.isAccessibilityGranted && coordinator.hasKeychainPassword {
            if case .failed = coordinator.lastUnlockAuthOutcome {
                return StatusIndicatorValue(label: "上次解锁未成功", severity: .warning)
            }
            return StatusIndicatorValue(label: "解锁授权通过", severity: .normal)
        }
        return StatusIndicatorValue(label: "缺少权限或密码", severity: .warning)
    }

    private var unlockAuthDiagDetail: String {
        if coordinator.config.unlockMode == .wakeOnly {
            return "无需辅助功能与开机密码"
        }
        if !coordinator.isAccessibilityGranted { return "未授予辅助功能权限" }
        if !coordinator.hasKeychainPassword { return "尚未保存本机开机密码" }
        switch coordinator.lastUnlockAuthOutcome {
        case .notTriggered:
            return "辅助功能与本机安全存储已就绪"
        case .waiting:
            return "正在执行解锁授权..."
        case .succeeded(let date):
            return "上次解锁成功（\(Self.timeFormatter.string(from: date))）"
        case .failed(let reason):
            return reason
        }
    }

    // MARK: - Technical Diagnostics Grid (Real Telemetry Only)

    private var technicalDiagnosticsBox: some View {
        let diag = coordinator.diagnostics
        let btDesc: String = {
            switch coordinator.bluetoothState {
            case .poweredOn:
                return coordinator.isCompanionConnected
                    ? "Connected（订阅 \(diag.subscribedCentralCount) 台）"
                    : "PoweredOn / 未连接"
            case .poweredOff: return "PoweredOff"
            case .unauthorized: return "Unauthorized"
            case .unsupported: return "Unsupported"
            case .resetting: return "Resetting"
            default: return "Unknown"
            }
        }()

        let gattDesc = "\(diag.serviceRegistered ? "已注册" : "未注册") · \(diag.isAdvertising ? "广播中" : "未广播") · 53554F4B (0002/0003/0004)"

        let crCadence = String(format: "%.2fs", Double(diag.challengeIntervalMs) / 1000.0)
        let crDesc = "\(diag.isHighFrequencyMode ? "高频" : "常规") \(crCadence) · 连续超时 \(diag.consecutiveChallengeTimeouts) 次"

        let hmacDesc: String = {
            if coordinator.hasActiveCredentialMismatch {
                return "Failed（签名不匹配）"
            }
            if let seen = diag.lastVerifiedResponseAt {
                return "Verified · 最近 \(Self.timeFormatter.string(from: seen))"
            }
            return coordinator.isCompanionConnected ? "Pending（等待首包）" : "未检测"
        }()

        let rssiRawFilterDesc: String = {
            let rawStr = coordinator.currentRawRSSI.map { "\($0) dBm" } ?? "未知"
            let filtStr = coordinator.currentFilteredRSSI.map { String(format: "%.1f dBm", $0) } ?? "未知"
            return "\(rawStr) / \(filtStr)"
        }()

        let windowDesc = String(
            format: "%d 点中值 / %.1fs（当前 %d 样本）",
            diag.rssiWindowCapacity,
            diag.rssiWindowMaxAge,
            diag.rssiActiveWindowCount
        )

        let thresholdDesc = String(
            format: "工位 %.0f / 开门 %.0f / 关门 %.0f dBm",
            coordinator.config.calibratedNearRSSI,
            coordinator.config.unlockThresholdRSSI,
            coordinator.config.lockThresholdRSSI
        )

        let failureDesc: String = {
            if let fail = diag.lastAuthFailure {
                return fail.technicalDescription
            }
            if let commErr = diag.lastCommunicationError {
                return commErr
            }
            return "无"
        }()

        return NativeGroupedBox {
            techPairRow(leftKey: "BLE 连接状态", leftVal: btDesc, rightKey: "GATT 服务与特征", rightVal: gattDesc)
            NativeHairline()
            techPairRow(leftKey: "Challenge-Response", leftVal: crDesc, rightKey: "HMAC-SHA256 验签", rightVal: hmacDesc)
            NativeHairline()
            techPairRow(leftKey: "RSSI 原始 / 滤波", leftVal: rssiRawFilterDesc, rightKey: "RSSI 采样窗口", rightVal: windowDesc)
            NativeHairline()
            techPairRow(leftKey: "当前信号阈值", leftVal: thresholdDesc, rightKey: "认证失败 / 通信异常", rightVal: failureDesc)
        }
    }

    // MARK: - Reusable Row Helpers

    private func diagRow(_ label: String, _ severity: StatusSeverity, _ value: String, _ detail: String, mono: Bool = false) -> some View {
        HStack(spacing: 10) {
            Text(label)
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(SesameTheme.textPrimary)
                .frame(width: 96, alignment: .leading)

            HStack(spacing: 6) {
                NativeStatusDot(color: SesameTheme.color(for: severity), size: 6)
                Text(value)
                    .font(mono ? .system(size: 12, weight: .medium, design: .monospaced) : .system(size: 12.5))
                    .foregroundStyle(SesameTheme.textPrimary)
                    .lineLimit(1)
            }

            Spacer(minLength: 8)

            Text(detail)
                .font(.system(size: 11.5))
                .foregroundStyle(SesameTheme.textMuted)
                .lineLimit(1)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 9)
    }

    private func toggleRow(_ title: String, sub: String, isOn: Binding<Bool>) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 1.5) {
                Text(title)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(SesameTheme.textPrimary)
                Text(sub)
                    .font(.system(size: 11.5))
                    .foregroundStyle(SesameTheme.textMuted)
            }
            Spacer()
            Toggle("", isOn: isOn)
                .toggleStyle(NativeSlidingSwitchStyle())
                .labelsHidden()
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 9)
    }

    private func techPairRow(leftKey: String, leftVal: String, rightKey: String, rightVal: String) -> some View {
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 2) {
                Text(leftKey)
                    .font(.system(size: 10.5))
                    .foregroundStyle(SesameTheme.textMuted)
                Text(leftVal)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(SesameTheme.textPrimary)
                    .lineLimit(1)
                    .textSelection(.enabled)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            Rectangle().fill(SesameTheme.divider).frame(width: 1, height: 26).padding(.horizontal, 14)

            VStack(alignment: .leading, spacing: 2) {
                Text(rightKey)
                    .font(.system(size: 10.5))
                    .foregroundStyle(SesameTheme.textMuted)
                Text(rightVal)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(SesameTheme.textPrimary)
                    .lineLimit(1)
                    .textSelection(.enabled)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8.5)
    }

    private func savePasswordAction() {
        guard !passwordInput.isEmpty else { return }
        do {
            try coordinator.saveUnlockPassword(passwordInput)
            passwordInput = ""
            passwordSaveFeedback = "已加密存入本机安全存储，可点击上方「一键自检开关门」测试。"
        } catch {
            passwordSaveFeedback = "保存失败：\(error.localizedDescription)"
        }
    }
}

private struct LocalSigningSettingsRowView: View {
    @ObservedObject var signing: LocalSigningManager

    var body: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text("本机固定签名证书")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(SesameTheme.textPrimary)
                    if case .active = signing.status {
                        HStack(spacing: 4) {
                            NativeStatusDot(color: SesameTheme.green, size: 5.5)
                            Text("已启用")
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(SesameTheme.green)
                        }
                    }
                }
                Text(statusSubtitle)
                    .font(.system(size: 11.5))
                    .foregroundStyle(statusColor)
                    .lineLimit(2)
            }

            Spacer(minLength: 8)

            trailingControl
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .onAppear {
            signing.refreshStatus()
        }
    }

    @ViewBuilder
    private var trailingControl: some View {
        switch signing.status {
        case .notInstalled, .unknown:
            Button("安装签名证书") {
                signing.installCertificateAndResignCurrentApp()
            }
            .buttonStyle(NativeSoftButtonStyle(compact: true))
        case .installedNeedsResign:
            Button("重签并重启") {
                signing.installCertificateAndResignCurrentApp()
            }
            .buttonStyle(NativeSoftButtonStyle(compact: true))
        case .active:
            Text("更新免重授权")
                .font(.system(size: 11.5))
                .foregroundStyle(SesameTheme.textMuted)
        case .working:
            HStack(spacing: 6) {
                ProgressView().controlSize(.mini)
                Text("处理中...")
                    .font(.system(size: 11.5))
                    .foregroundStyle(SesameTheme.textSecondary)
            }
        case .failed:
            Button("重试") {
                signing.installCertificateAndResignCurrentApp()
            }
            .buttonStyle(NativeSoftButtonStyle(compact: true))
        }
    }

    private var statusSubtitle: String {
        switch signing.status {
        case .unknown, .notInstalled:
            return "在登录钥匙串生成本机专属证书并重签，后续更新不再反复弹钥匙串"
        case .installedNeedsResign:
            return "本机已存在固定证书，但当前版本尚未重签，点击右侧即可应用"
        case .active:
            return "当前已由本机固定证书签名，后续应用内自动更新自动沿用此身份"
        case .working(let msg):
            return msg
        case .failed(let err):
            return err
        }
    }

    private var statusColor: Color {
        switch signing.status {
        case .active: return SesameTheme.textSecondary
        case .installedNeedsResign, .failed: return SesameTheme.orange
        default: return SesameTheme.textMuted
        }
    }
}

private struct UpdateSettingsRowView: View {
    @ObservedObject var updater: AppUpdateManager

    private static let timeFmt: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm"
        return f
    }()

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text("软件版本与自动更新")
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(SesameTheme.textPrimary)
                        Text("v\(updater.currentVersion)")
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(SesameTheme.textMuted)
                    }
                    Text(statusSubtitle)
                        .font(.system(size: 11.5))
                        .foregroundStyle(statusColor)
                        .lineLimit(2)
                }

                Spacer(minLength: 8)

                HStack(spacing: 8) {
                    actionButtons

                    HStack(spacing: 5) {
                        Text("自动检查")
                            .font(.system(size: 11))
                            .foregroundStyle(SesameTheme.textMuted)
                        Toggle("", isOn: $updater.autoCheckEnabled)
                            .toggleStyle(NativeSlidingSwitchStyle())
                            .labelsHidden()
                    }
                }
            }

            if case .downloading(_, let progress) = updater.phase {
                ProgressView(value: progress)
                    .progressViewStyle(.linear)
                    .tint(SesameTheme.green)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }

    @ViewBuilder
    private var actionButtons: some View {
        switch updater.phase {
        case .available:
            Button("立即更新并重启") {
                updater.downloadAndInstallAvailableUpdate()
            }
            .buttonStyle(NativeSoftButtonStyle(compact: true))
        case .downloading, .installing:
            Button("更新中...") {}
                .buttonStyle(NativeOutlineButtonStyle(compact: true))
                .disabled(true)
        case .failed:
            Button("重试") {
                updater.checkForUpdates(userInitiated: true)
            }
            .buttonStyle(NativeSoftButtonStyle(compact: true))
            Button("网页下载") {
                updater.openReleasesPage()
            }
            .buttonStyle(NativeOutlineButtonStyle(compact: true))
        default:
            Button(updater.phase == .checking ? "检查中..." : "检查更新") {
                updater.checkForUpdates(userInitiated: true)
            }
            .buttonStyle(NativeOutlineButtonStyle(compact: true))
            .disabled(updater.phase == .checking)
        }
    }

    private var statusSubtitle: String {
        switch updater.phase {
        case .idle:
            return "通过 GitHub Releases 安全校验 SHA-256 并一键升级"
        case .checking:
            return "正在检查 GitHub 最新版本..."
        case .upToDate(let date):
            return "已是最新版本（\(Self.timeFmt.string(from: date)) 已检查）"
        case .available(let manifest):
            let note = (manifest.notes?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : " · \($0)" } ?? ""
            return "发现新版本 v\(manifest.version)\(note)"
        case .downloading(let version, let progress):
            return "正在下载 v\(version)（\(Int(progress * 100))%）..."
        case .installing(let version):
            return "正在校验 SHA-256 并准备替换 v\(version)..."
        case .failed(let message):
            return message
        }
    }

    private var statusColor: Color {
        switch updater.phase {
        case .available: return SesameTheme.green
        case .failed: return SesameTheme.orange
        default: return SesameTheme.textMuted
        }
    }
}
