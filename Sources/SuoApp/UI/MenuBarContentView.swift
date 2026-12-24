import AppKit
import CoreBluetooth
import SwiftUI
import SuoCore

struct MenuBarContentView: View {
    @ObservedObject var coordinator: AppCoordinator
    @Environment(\.openWindow) private var openWindow
    @State private var refreshSpinDegrees: Double = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            headerSection
            mainGroupedContent
            footerSection
        }
        .padding(.top, 14)
        .padding(.horizontal, 14)
        .padding(.bottom, 10)
        .frame(width: 348)
        .fixedSize(horizontal: false, vertical: true)
        .background(
            GeometryReader { proxy in
                MenuBarWindowAutoFitter(targetSize: proxy.size)
            }
        )
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(SesameTheme.canvasBg.ignoresSafeArea(.all))
        .onAppear {
            coordinator.refreshSystemPermissionsAndStatus()
        }
    }

    // MARK: - 1. Compact Header

    private var headerSection: some View {
        HStack(alignment: .center, spacing: 10) {
            SesameDoorArtwork(
                isOpen: coordinator.state.isDoorOpen,
                inkColor: SesameTheme.textPrimary,
                holeColor: SesameTheme.canvasBg
            )
            .frame(width: 24, height: 24)

            VStack(alignment: .leading, spacing: 2) {
                Text(coordinator.menuBarHeadlineTitle)
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(SesameTheme.textPrimary)
                    .lineLimit(1)

                Text(coordinator.menuBarHeadlineSubtitle)
                    .font(.system(size: 11.5))
                    .foregroundStyle(SesameTheme.textSecondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 4)

            HStack(spacing: 8) {
                HeaderUpdatePillView(updater: coordinator.updater)

                Toggle("", isOn: $coordinator.config.isMonitoringEnabled)
                    .toggleStyle(NativeSlidingSwitchStyle())
                    .labelsHidden()
            }
            .layoutPriority(1)
        }
        .padding(.horizontal, 2)
    }

    // MARK: - 2. Unified White Grouped Container

    private var mainGroupedContent: some View {
        NativeGroupedBox {
            // A. Three Status Indicators
            HStack(spacing: 0) {
                statusCell(title: "设备连接", indicator: coordinator.connectionIndicator)
                Rectangle().fill(SesameTheme.divider).frame(width: 1, height: 24)
                statusCell(title: "身份验证", indicator: coordinator.authIndicator)
                Rectangle().fill(SesameTheme.divider).frame(width: 1, height: 24)
                statusCell(title: "自动守护", indicator: coordinator.guardIndicator)
            }
            .padding(.vertical, 10)

            // B. Conditional Compact Alert Strip (Hidden when normal)
            if let alert = coordinator.menuBarAlert {
                NativeHairline()
                alertStrip(alert)
            }

            NativeHairline()

            // C. Streamlined Signal Track (No filler copy)
            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .firstTextBaseline) {
                    Text("芝麻信号")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(SesameTheme.textSecondary)
                    Spacer()
                    Text(coordinator.currentReferenceDistanceText)
                        .font(.system(size: 12.5, weight: .semibold, design: .monospaced))
                        .foregroundStyle(coordinator.hasFreshVerifiedResponse ? SesameTheme.textPrimary : SesameTheme.textMuted)
                }

                GradientSesameDistanceTrack(
                    currentRSSI: coordinator.currentFilteredRSSI,
                    lockThreshold: coordinator.config.lockThresholdRSSI,
                    unlockThreshold: coordinator.config.unlockThresholdRSSI,
                    isStale: !coordinator.hasFreshVerifiedResponse,
                    isDoorOpen: coordinator.state.isDoorOpen
                )

                HStack {
                    Text("关门 \(coordinator.referenceDistanceText(for: coordinator.config.lockThresholdRSSI))")
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(SesameTheme.orange)
                    Spacer()
                    Text("开门 \(coordinator.referenceDistanceText(for: coordinator.config.unlockThresholdRSSI))")
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(SesameTheme.green)
                }
            }
            .padding(.horizontal, 13)
            .padding(.vertical, 13)

            NativeHairline()

            // D. Smooth Sliding Segmented Distance Presets
            NativeSlidingSegmentedControl(
                options: [DistancePreset?.some(.near), .some(.medium), .some(.far)],
                selection: Binding(
                    get: {
                        coordinator.config.distancePreset == .customCalibrated ? nil : coordinator.config.distancePreset
                    },
                    set: { preset in
                        if let preset {
                            coordinator.selectDistancePreset(preset)
                        }
                    }
                ),
                titleProvider: { $0?.title ?? "" },
                fontSize: 12,
                verticalPadding: 5,
                fillWidth: true,
                showTrack: true
            )
            .padding(.horizontal, 13)
            .padding(.vertical, 11)
        }
    }

    private func statusCell(title: String, indicator: StatusIndicatorValue) -> some View {
        VStack(alignment: .center, spacing: 3) {
            Text(title)
                .font(.system(size: 10.5))
                .foregroundStyle(SesameTheme.textMuted)
            HStack(spacing: 4) {
                NativeStatusDot(color: SesameTheme.color(for: indicator.severity), size: 5.5)
                Text(indicator.label)
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(SesameTheme.textPrimary)
                    .lineLimit(1)
            }
        }
        .frame(maxWidth: .infinity)
    }

    private func alertStrip(_ alert: MenuBarAlertSpec) -> some View {
        let accent = SesameTheme.color(for: alert.severity)
        return VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 6) {
                NativeStatusDot(color: accent, size: 6)
                Text(alert.reason)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(accent)
                    .lineLimit(1)
            }
            HStack(spacing: 6) {
                Button(alert.primaryActionTitle) {
                    handleAlertPrimaryAction(alert.kind)
                }
                .buttonStyle(NativeSoftButtonStyle(compact: true))

                Button("查看详情") {
                    openSettingsWindow(tab: alert.detailsTab)
                }
                .buttonStyle(NativeOutlineButtonStyle(compact: true))
            }
        }
        .padding(.horizontal, 13)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(SesameTheme.tint(for: alert.severity))
    }

    // MARK: - 3. Single-Line Footer Toolbar

    private var footerSection: some View {
        HStack(spacing: 0) {
            if case .paused(.temporary) = coordinator.state {
                Button {
                    coordinator.resumeMonitoring()
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "play.circle")
                            .font(.system(size: 11))
                        Text("恢复守护")
                    }
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(SesameTheme.textPrimary)
                }
                .buttonStyle(.plain)
            } else {
                HStack(spacing: 3) {
                    Image(systemName: coordinator.powerStatusBadge.contains("电源") ? "bolt.fill" : "battery.75")
                        .font(.system(size: 10))
                    Text(coordinator.powerStatusBadge)
                }
                .font(.system(size: 11))
                .foregroundStyle(SesameTheme.textMuted)
                .lineLimit(1)
            }

            Spacer()

            HStack(spacing: 3) {
                NativeFooterIconButton(
                    systemName: "arrow.clockwise",
                    helpText: "刷新信号与连接",
                    spinDegrees: refreshSpinDegrees
                ) {
                    withAnimation(.easeInOut(duration: 0.55)) {
                        refreshSpinDegrees += 360
                    }
                    coordinator.refreshSystemPermissionsAndStatus()
                    if coordinator.config.hasCompanionSecret {
                        coordinator.retryCompanionConnection()
                    }
                }

                NativeFooterIconButton(
                    systemName: "gearshape",
                    helpText: "扫码配对与设置"
                ) {
                    openSettingsWindow(tab: .pairing)
                }

                NativeFooterIconButton(
                    systemName: "power",
                    helpText: "退出芝麻开门",
                    hoverTint: SesameTheme.red
                ) {
                    NSApplication.shared.terminate(nil)
                }
            }
        }
        .padding(.horizontal, 2)
    }

    // MARK: - Actions

    private func handleAlertPrimaryAction(_ kind: MenuBarAlertKind) {
        switch kind {
        case .bluetoothUnavailable:
            coordinator.openBluetoothPrivacySettings()
        case .unpaired, .credentialMismatch:
            coordinator.startCompanionQRPairing()
            openSettingsWindow(tab: .pairing)
        case .responseTimeout, .bluetoothDisconnected, .temporarilyUnresponsive:
            coordinator.retryCompanionConnection()
        case .missingAccessibility:
            coordinator.requestAccessibilityPermission()
        case .missingPassword, .circuitBroken:
            openSettingsWindow(tab: .security)
        }
    }

    private func openSettingsWindow(tab: SettingsTab) {
        coordinator.selectedSettingsTab = tab
        NSApp.activate(ignoringOtherApps: true)
        openWindow(id: "settings")
    }
}

private struct MenuBarWindowAutoFitter: NSViewRepresentable {
    let targetSize: CGSize

    final class HelperView: NSView {
        var desiredSize: CGSize = .zero
        private var windowObserver: NSObjectProtocol?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let obs = windowObserver {
                NotificationCenter.default.removeObserver(obs)
                windowObserver = nil
            }
            guard let win = window else { return }
            applyFit(to: win)
            windowObserver = NotificationCenter.default.addObserver(
                forName: NSWindow.didBecomeKeyNotification,
                object: win,
                queue: .main
            ) { [weak self, weak win] _ in
                guard let self, let win else { return }
                self.applyFit(to: win)
            }
        }

        deinit {
            if let obs = windowObserver {
                NotificationCenter.default.removeObserver(obs)
            }
        }

        func applyFit(to window: NSWindow) {
            guard desiredSize.width > 100, desiredSize.height > 80 else { return }
            let target = NSSize(width: ceil(desiredSize.width), height: ceil(desiredSize.height))
            let current = window.contentLayoutRect.size
            if abs(current.width - target.width) < 0.5, abs(current.height - target.height) < 0.5 {
                return
            }
            let oldFrame = window.frame
            let newFrameSize = window.frameRect(forContentRect: NSRect(origin: .zero, size: target)).size
            let newOriginY = oldFrame.maxY - newFrameSize.height
            window.setFrame(
                NSRect(x: oldFrame.origin.x, y: newOriginY, width: newFrameSize.width, height: newFrameSize.height),
                display: true,
                animate: false
            )
        }
    }

    func makeNSView(context: Context) -> HelperView {
        let v = HelperView()
        v.desiredSize = targetSize
        return v
    }

    func updateNSView(_ nsView: HelperView, context: Context) {
        nsView.desiredSize = targetSize
        if let win = nsView.window {
            DispatchQueue.main.async {
                nsView.applyFit(to: win)
            }
        }
    }
}

private struct HeaderUpdatePillView: View {
    @ObservedObject var updater: AppUpdateManager
    @State private var isHovered = false

    var body: some View {
        switch updater.phase {
        case .available(let manifest):
            Button {
                updater.downloadAndInstallAvailableUpdate()
            } label: {
                HStack(spacing: 3.5) {
                    Image(systemName: "arrow.up")
                        .font(.system(size: 9.5, weight: .semibold))
                    Text("更新")
                        .font(.system(size: 11, weight: .medium))
                }
                .foregroundStyle(SesameTheme.green)
                .padding(.horizontal, 9)
                .padding(.vertical, 4)
                .background(
                    Capsule()
                        .fill(SesameTheme.green.opacity(isHovered ? 0.17 : 0.10))
                )
                .overlay(
                    Capsule()
                        .strokeBorder(SesameTheme.green.opacity(isHovered ? 0.42 : 0.26), lineWidth: 0.8)
                )
            }
            .buttonStyle(.plain)
            .help("发现新版本 v\(manifest.version)，点击立即更新")
            .onHover { isHovered = $0 }

        case .downloading(_, let progress, let bps):
            let pct = Int(progress * 100)
            let speedStr = AppUpdateManager.formatSpeed(bps)
            let label = speedStr.isEmpty ? "下载 \(pct)%" : "\(pct)% · \(speedStr)"
            HStack(spacing: 4) {
                Image(systemName: "arrow.up")
                    .font(.system(size: 9.5, weight: .semibold))
                Text(label)
                    .font(.system(size: 10.5, weight: .medium))
                    .monospacedDigit()
                    .lineLimit(1)
            }
            .foregroundStyle(SesameTheme.green)
            .padding(.horizontal, 8.5)
            .padding(.vertical, 4)
            .background(
                Capsule()
                    .fill(SesameTheme.green.opacity(0.10))
            )
            .overlay(
                Capsule()
                    .strokeBorder(SesameTheme.green.opacity(0.26), lineWidth: 0.8)
            )

        case .installing:
            HStack(spacing: 4) {
                Image(systemName: "arrow.up")
                    .font(.system(size: 9.5, weight: .semibold))
                Text("安装中...")
                    .font(.system(size: 10.5, weight: .medium))
                    .lineLimit(1)
            }
            .foregroundStyle(SesameTheme.green)
            .padding(.horizontal, 8.5)
            .padding(.vertical, 4)
            .background(
                Capsule()
                    .fill(SesameTheme.green.opacity(0.10))
            )
            .overlay(
                Capsule()
                    .strokeBorder(SesameTheme.green.opacity(0.26), lineWidth: 0.8)
            )

        default:
            EmptyView()
        }
    }
}
