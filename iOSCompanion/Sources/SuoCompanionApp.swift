import SwiftUI

@main
struct SuoCompanionApp: App {
    @StateObject private var client = CompanionBLEClient()
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            ContentView(client: client)
                .onChangeCompat(of: scenePhase) { newPhase in
                    if newPhase == .active {
                        client.handleAppDidBecomeActive()
                    }
                }
        }
    }
}

struct ContentView: View {
    @ObservedObject var client: CompanionBLEClient
    @Environment(\.colorScheme) private var colorScheme
    @State private var showQRScanner = false
    @State private var showNameEditor = false
    @State private var nameDraft = ""
    @State private var pulseActive = false

    private var isDark: Bool { colorScheme == .dark }
    private var bgColor: Color { isDark ? Color(red: 0.067, green: 0.067, blue: 0.071) : Color(red: 0.980, green: 0.976, blue: 0.965) }
    private var surfaceColor: Color { isDark ? Color(red: 0.110, green: 0.110, blue: 0.118) : Color.white }
    private var borderColor: Color { isDark ? Color(red: 0.200, green: 0.200, blue: 0.216) : Color(red: 0.902, green: 0.886, blue: 0.847) }
    private var inkColor: Color { isDark ? Color(red: 0.980, green: 0.976, blue: 0.965) : Color(red: 0.078, green: 0.078, blue: 0.078) }
    private var mutedColor: Color { isDark ? Color(red: 0.620, green: 0.608, blue: 0.576) : Color(red: 0.420, green: 0.404, blue: 0.369) }
    private let pineGreen = Color(red: 0.176, green: 0.541, blue: 0.357)
    private let terracotta = Color(red: 0.851, green: 0.420, blue: 0.153)

    private var activeComputer: PairedComputerCredential? { client.selectedComputer }
    private var activeLive: ComputerLiveState { client.selectedLiveState }
    private var appVersion: String {
        (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "1.0.17"
    }

    var body: some View {
        ZStack {
            bgColor.ignoresSafeArea()

            VStack(spacing: 0) {
                // Minimalist Header
                HStack {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text("芝麻")
                            .font(.system(size: 26, weight: .bold))
                            .foregroundStyle(inkColor)
                        Text("v\(appVersion)")
                            .font(.system(size: 12, weight: .medium, design: .monospaced))
                            .foregroundStyle(mutedColor.opacity(0.85))
                    }
                    Spacer()
                    if activeComputer != nil {
                        Button {
                            showQRScanner = true
                        } label: {
                            Image(systemName: "qrcode.viewfinder")
                                .font(.system(size: 17, weight: .semibold))
                                .foregroundStyle(inkColor)
                                .frame(width: 40, height: 40)
                                .background(surfaceColor, in: Circle())
                                .overlay(Circle().stroke(borderColor, lineWidth: 1))
                        }
                        .buttonStyle(SesameTactileButtonStyle())
                    }
                }
                .frame(minHeight: 40)
                .padding(.horizontal, 24)
                .padding(.top, 14)

                // Multi-Computer Switcher (Shown cleanly whenever 2+ computers like Mac + Windows are paired)
                if client.pairedComputers.count > 1 {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            ForEach(client.pairedComputers) { comp in
                                let selected = (comp.macId == activeComputer?.macId)
                                let connected = client.liveStates[comp.macId]?.isConnected == true
                                Button {
                                    withAnimation(.spring(response: 0.25, dampingFraction: 0.85)) {
                                        client.selectedComputerId = comp.macId
                                    }
                                } label: {
                                    HStack(spacing: 6) {
                                        Circle()
                                            .fill(connected ? pineGreen : mutedColor.opacity(0.45))
                                            .frame(width: 6.5, height: 6.5)
                                        Text(comp.macName)
                                            .font(.system(size: 13, weight: selected ? .semibold : .regular))
                                            .foregroundStyle(selected ? inkColor : mutedColor)
                                            .lineLimit(1)
                                    }
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 7)
                                    .background(selected ? surfaceColor : Color.clear, in: Capsule())
                                    .overlay(
                                        Capsule().stroke(selected ? borderColor : borderColor.opacity(0.5), lineWidth: 1)
                                    )
                                }
                                .buttonStyle(SesameTactileButtonStyle())
                            }
                        }
                        .padding(.horizontal, 24)
                    }
                    .padding(.top, 14)
                }

                Spacer()

                // Centerpiece Sesame Emblem + Concentric Ripples
                VStack(spacing: 24) {
                    ZStack {
                        Circle()
                            .stroke(inkColor.opacity(activeLive.isConnected ? 0.14 : 0.07), lineWidth: 1)
                            .frame(width: 190, height: 190)
                            .scaleEffect(pulseActive ? 1.12 : 0.94)
                            .opacity(pulseActive ? 0.15 : 0.6)

                        Circle()
                            .stroke(inkColor.opacity(activeLive.isConnected ? 0.20 : 0.09), lineWidth: 1)
                            .frame(width: 148, height: 148)
                            .scaleEffect(pulseActive ? 1.07 : 0.96)
                            .opacity(pulseActive ? 0.3 : 0.8)

                        ZStack {
                            Circle()
                                .fill(surfaceColor)
                                .frame(width: 112, height: 112)
                                .overlay(Circle().stroke(borderColor, lineWidth: 1.2))
                                .shadow(color: .black.opacity(isDark ? 0.35 : 0.07), radius: 12, y: 4)

                            iOSSesameSeedGlyph(seedColor: inkColor, highlightColor: surfaceColor)
                                .frame(width: 62, height: 62)
                        }
                        .overlay(alignment: .bottomTrailing) {
                            if activeComputer != nil {
                                ZStack {
                                    Circle()
                                        .fill(statusBadgeColor)
                                        .frame(width: 32, height: 32)
                                        .overlay(Circle().stroke(bgColor, lineWidth: 2.5))
                                    Image(systemName: statusBadgeSymbol)
                                        .font(.system(size: 13, weight: .bold))
                                        .foregroundStyle(Color(red: 0.980, green: 0.976, blue: 0.965))
                                }
                                .offset(x: 4, y: 4)
                            }
                        }
                    }
                    .onAppear {
                        withAnimation(.easeInOut(duration: 2.4).repeatForever(autoreverses: true)) {
                            pulseActive = true
                        }
                    }

                    VStack(spacing: 6) {
                        Text(activeComputer?.macName ?? "等待扫码认主")
                            .font(.system(size: 21, weight: .bold))
                            .foregroundStyle(inkColor)

                        Text(heroSubtitle)
                            .font(.system(size: 13, design: .monospaced))
                            .foregroundStyle(client.bluetoothState == .unauthorized ? terracotta : mutedColor)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 24)

                        if client.bluetoothState == .unauthorized {
                            Button {
                                client.openAppSettings()
                            } label: {
                                Text("前往系统设置开启蓝牙权限")
                                    .font(.system(size: 13, weight: .semibold))
                                    .foregroundStyle(terracotta)
                                    .padding(.horizontal, 14)
                                    .padding(.vertical, 8)
                                    .background(surfaceColor, in: Capsule())
                                    .overlay(Capsule().stroke(terracotta.opacity(0.45), lineWidth: 1))
                            }
                            .buttonStyle(SesameTactileButtonStyle())
                            .padding(.top, 4)
                        }
                    }
                }

                Spacer()

                // Bottom Tactile Action Stack
                VStack(spacing: 12) {
                    if let comp = activeComputer {
                        if activeLive.isLocked || !activeLive.isConnected {
                            Button {
                                client.triggerFaceIDUnlock()
                            } label: {
                                HStack(spacing: 8) {
                                    Image(systemName: "faceid")
                                        .font(.system(size: 18, weight: .semibold))
                                    Text("面容 ID · 芝麻开门")
                                        .font(.system(size: 15.5, weight: .bold))
                                }
                                .foregroundStyle(bgColor)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 15)
                                .background(inkColor, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                            }
                            .buttonStyle(SesameTactileButtonStyle())
                            .disabled(!activeLive.isConnected)
                            .opacity(activeLive.isConnected ? 1.0 : 0.45)
                        }

                        if activeLive.isConnected && !activeLive.isLocked {
                            Button {
                                client.triggerRemoteLock()
                            } label: {
                                Text("远程关门锁屏")
                                    .font(.system(size: 15, weight: .semibold))
                                    .foregroundStyle(inkColor)
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 14)
                                    .background(surfaceColor, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                                            .stroke(inkColor, lineWidth: 1.5)
                                    )
                            }
                            .buttonStyle(SesameTactileButtonStyle())
                        }

                        HStack(spacing: 16) {
                            Button("本机名称") {
                                nameDraft = client.customDeviceName
                                showNameEditor = true
                            }
                            .buttonStyle(.plain)
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(mutedColor)

                            Text("·").foregroundStyle(borderColor)

                            Button("添加电脑") {
                                showQRScanner = true
                            }
                            .buttonStyle(.plain)
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(mutedColor)

                            Text("·").foregroundStyle(borderColor)

                            Button("解除认主") {
                                client.unpairComputer(macId: comp.macId)
                            }
                            .buttonStyle(.plain)
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(terracotta)
                        }
                        .padding(.top, 4)
                    } else {
                        Button {
                            showQRScanner = true
                        } label: {
                            HStack(spacing: 8) {
                                Image(systemName: "qrcode.viewfinder")
                                    .font(.system(size: 17, weight: .semibold))
                                Text("扫码绑定电脑（Mac / Windows）")
                                    .font(.system(size: 15.5, weight: .bold))
                            }
                            .foregroundStyle(bgColor)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 15)
                            .background(inkColor, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                        }
                        .buttonStyle(SesameTactileButtonStyle())
                    }

                    Text("支持同时守护多台 Mac 与 Windows · 密码永不离开电脑")
                        .font(.system(size: 11.5))
                        .foregroundStyle(mutedColor.opacity(0.8))
                        .multilineTextAlignment(.center)
                        .padding(.top, 8)
                }
                .padding(.horizontal, 24)
                .padding(.bottom, 22)
            }
        }
        .sheet(isPresented: $showQRScanner) {
            QRCodeScannerView(
                onCodeScanned: { code in
                    showQRScanner = false
                    _ = client.applyScannedQRCode(code)
                },
                onCancel: {
                    showQRScanner = false
                }
            )
        }
        .deviceNameEditor(
            isPresented: $showNameEditor,
            draft: $nameDraft
        ) { savedName in
            client.customDeviceName = savedName
        }
    }

    private var heroSubtitle: String {
        if let alert = client.lastScanAlertMessage, !alert.isEmpty {
            return alert
        }
        if let btIssue = client.bluetoothIssueMessage {
            return btIssue
        }
        guard activeComputer != nil else {
            return client.globalStatusMessage
        }
        if !activeLive.isConnected {
            let msg = activeLive.statusMessage.trimmingCharacters(in: .whitespacesAndNewlines)
            if !msg.isEmpty && !msg.hasPrefix("已断开") && !msg.hasPrefix("等待靠近") {
                return msg
            }
            return "已超出蓝牙范围 · 靠近后自动重连"
        }
        let rssiPart = activeLive.lastRSSI.map { "信号 \($0) dBm" } ?? "身份校验中"
        return activeLive.isLocked ? "门已落锁 · \(rssiPart) · 随时可开" : "门已开启 · \(rssiPart) · 守护中"
    }

    private var statusBadgeColor: Color {
        guard activeLive.isConnected else { return mutedColor }
        return activeLive.isLocked ? terracotta : pineGreen
    }

    private var statusBadgeSymbol: String {
        guard activeLive.isConnected else { return "wave.3.right" }
        return activeLive.isLocked ? "lock.fill" : "checkmark"
    }
}

/// Vector glyph matching the user's exact plump Black Sesame Seed icon.
struct iOSSesameSeedGlyph: View {
    let seedColor: Color
    let highlightColor: Color

    var body: some View {
        GeometryReader { geo in
            let sx = geo.size.width / 100.0
            let sy = geo.size.height / 100.0

            ZStack {
                Path { p in
                    p.move(to: CGPoint(x: 24 * sx, y: 68 * sy))
                    p.addCurve(
                        to: CGPoint(x: 42 * sx, y: 27 * sy),
                        control1: CGPoint(x: 16 * sx, y: 55 * sy),
                        control2: CGPoint(x: 24 * sx, y: 38 * sy)
                    )
                    p.addCurve(
                        to: CGPoint(x: 82 * sx, y: 20 * sy),
                        control1: CGPoint(x: 58 * sx, y: 17 * sy),
                        control2: CGPoint(x: 75 * sx, y: 13 * sy)
                    )
                    p.addCurve(
                        to: CGPoint(x: 72 * sx, y: 63 * sy),
                        control1: CGPoint(x: 89 * sx, y: 27 * sy),
                        control2: CGPoint(x: 83 * sx, y: 46 * sy)
                    )
                    p.addCurve(
                        to: CGPoint(x: 24 * sx, y: 68 * sy),
                        control1: CGPoint(x: 59 * sx, y: 82 * sy),
                        control2: CGPoint(x: 34 * sx, y: 84 * sy)
                    )
                    p.closeSubpath()
                }
                .fill(seedColor)

                Path { p in
                    p.move(to: CGPoint(x: 31 * sx, y: 54 * sy))
                    p.addCurve(
                        to: CGPoint(x: 56 * sx, y: 27 * sy),
                        control1: CGPoint(x: 30 * sx, y: 46 * sy),
                        control2: CGPoint(x: 39 * sx, y: 36 * sy)
                    )
                    p.addQuadCurve(
                        to: CGPoint(x: 59 * sx, y: 31 * sy),
                        control: CGPoint(x: 62 * sx, y: 25 * sy)
                    )
                    p.addCurve(
                        to: CGPoint(x: 35 * sx, y: 56 * sy),
                        control1: CGPoint(x: 48 * sx, y: 41 * sy),
                        control2: CGPoint(x: 40 * sx, y: 50 * sy)
                    )
                    p.addQuadCurve(
                        to: CGPoint(x: 31 * sx, y: 54 * sy),
                        control: CGPoint(x: 32 * sx, y: 58 * sy)
                    )
                    p.closeSubpath()
                }
                .fill(highlightColor)
            }
        }
        .aspectRatio(1, contentMode: .fit)
    }
}

private struct SesameTactileButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .contentShape(Rectangle())
            .scaleEffect(configuration.isPressed ? 0.975 : 1.0)
            .opacity(configuration.isPressed ? 0.84 : 1.0)
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
    }
}

private extension View {
    @ViewBuilder
    func onChangeCompat<V: Equatable>(of value: V, perform action: @escaping (V) -> Void) -> some View {
        if #available(iOS 17.0, *) {
            self.onChange(of: value) { _, newValue in
                action(newValue)
            }
        } else {
            self.onChange(of: value, perform: action)
        }
    }

    @ViewBuilder
    func deviceNameEditor(
        isPresented: Binding<Bool>,
        draft: Binding<String>,
        onSave: @escaping (String) -> Void
    ) -> some View {
        if #available(iOS 16.0, *) {
            self.alert("设置本机展示名称", isPresented: isPresented) {
                TextField("例如：小螃蟹", text: draft)
                Button("保存") {
                    onSave(draft.wrappedValue.trimmingCharacters(in: .whitespacesAndNewlines))
                }
                Button("取消", role: .cancel) {}
            } message: {
                Text("iOS 16+ 默认隐藏系统设备名，填写后将同步显示在 Mac 与 Windows 端「芝麻开门」中。")
            }
        } else {
            self.sheet(isPresented: isPresented) {
                NavigationView {
                    Form {
                        Section(
                            footer: Text("填写后将同步显示在 Mac 与 Windows 端「芝麻开门」中，留空则使用系统设备名称。")
                        ) {
                            TextField("例如：小螃蟹", text: draft)
                        }
                    }
                    .navigationTitle("设置本机展示名称")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("取消") {
                                isPresented.wrappedValue = false
                            }
                        }
                        ToolbarItem(placement: .confirmationAction) {
                            Button("保存") {
                                onSave(draft.wrappedValue.trimmingCharacters(in: .whitespacesAndNewlines))
                                isPresented.wrappedValue = false
                            }
                        }
                    }
                }
                .navigationViewStyle(.stack)
            }
        }
    }
}
