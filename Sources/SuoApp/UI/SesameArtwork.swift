import AppKit
import SwiftUI

/// Adaptive native macOS Light/Dark design tokens aligned with minimalist system tools.
enum SesameTheme {
    private static func dynamic(light: NSColor, dark: NSColor) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            return isDark ? dark : light
        })
    }

    static let canvasBg = dynamic(
        light: NSColor(srgbRed: 0.961, green: 0.961, blue: 0.969, alpha: 1.0), // #F5F5F7
        dark: NSColor(srgbRed: 0.110, green: 0.110, blue: 0.118, alpha: 1.0)   // #1C1C1E
    )
    static let surface = dynamic(
        light: NSColor(srgbRed: 1.000, green: 1.000, blue: 1.000, alpha: 1.0), // #FFFFFF
        dark: NSColor(srgbRed: 0.149, green: 0.149, blue: 0.161, alpha: 1.0)   // #262629
    )
    static let border = dynamic(
        light: NSColor(srgbRed: 0.898, green: 0.898, blue: 0.902, alpha: 1.0), // #E5E5E6
        dark: NSColor(srgbRed: 0.220, green: 0.220, blue: 0.235, alpha: 1.0)   // #38383C
    )
    static let divider = dynamic(
        light: NSColor(srgbRed: 0.922, green: 0.922, blue: 0.929, alpha: 1.0), // #EBEBED
        dark: NSColor(srgbRed: 0.196, green: 0.196, blue: 0.212, alpha: 1.0)   // #323236
    )
    static let textPrimary = dynamic(
        light: NSColor(srgbRed: 0.114, green: 0.114, blue: 0.122, alpha: 1.0), // #1D1D1F
        dark: NSColor(srgbRed: 0.961, green: 0.961, blue: 0.969, alpha: 1.0)   // #F5F5F7
    )
    static let textSecondary = dynamic(
        light: NSColor(srgbRed: 0.431, green: 0.431, blue: 0.451, alpha: 1.0), // #6E6E73
        dark: NSColor(srgbRed: 0.631, green: 0.631, blue: 0.651, alpha: 1.0)   // #A1A1A6
    )
    static let textMuted = dynamic(
        light: NSColor(srgbRed: 0.525, green: 0.525, blue: 0.545, alpha: 1.0), // #86868B
        dark: NSColor(srgbRed: 0.557, green: 0.557, blue: 0.576, alpha: 1.0)   // #8E8E93
    )
    static let softButtonFill = dynamic(
        light: NSColor(srgbRed: 0.941, green: 0.941, blue: 0.953, alpha: 1.0), // #F0F0F3
        dark: NSColor(srgbRed: 0.200, green: 0.200, blue: 0.216, alpha: 1.0)   // #333337
    )
    static let softButtonPressed = dynamic(
        light: NSColor(srgbRed: 0.894, green: 0.894, blue: 0.914, alpha: 1.0),
        dark: NSColor(srgbRed: 0.250, green: 0.250, blue: 0.270, alpha: 1.0)
    )
    static let outlineBorder = dynamic(
        light: NSColor(srgbRed: 0.855, green: 0.855, blue: 0.871, alpha: 1.0), // #DADADE
        dark: NSColor(srgbRed: 0.282, green: 0.282, blue: 0.302, alpha: 1.0)   // #48484D
    )
    static let switchOffTrack = dynamic(
        light: NSColor(srgbRed: 0.865, green: 0.865, blue: 0.882, alpha: 1.0),
        dark: NSColor(srgbRed: 0.275, green: 0.275, blue: 0.295, alpha: 1.0)
    )
    static let segTrack = dynamic(
        light: NSColor(srgbRed: 0.918, green: 0.918, blue: 0.929, alpha: 1.0), // #EAEAEF
        dark: NSColor(srgbRed: 0.173, green: 0.173, blue: 0.188, alpha: 1.0)   // #2C2C30
    )
    static let green = dynamic(
        light: NSColor(srgbRed: 0.157, green: 0.655, blue: 0.349, alpha: 1.0), // #28A759
        dark: NSColor(srgbRed: 0.188, green: 0.820, blue: 0.345, alpha: 1.0)   // #30D158
    )
    static let amber = dynamic(
        light: NSColor(srgbRed: 0.898, green: 0.678, blue: 0.145, alpha: 1.0), // #E5AD25
        dark: NSColor(srgbRed: 1.000, green: 0.839, blue: 0.039, alpha: 1.0)
    )
    static let orange = dynamic(
        light: NSColor(srgbRed: 0.882, green: 0.478, blue: 0.118, alpha: 1.0), // #E17A1E
        dark: NSColor(srgbRed: 1.000, green: 0.624, blue: 0.039, alpha: 1.0)   // #FF9F0A
    )
    static let red = dynamic(
        light: NSColor(srgbRed: 0.851, green: 0.220, blue: 0.227, alpha: 1.0), // #D9383A
        dark: NSColor(srgbRed: 1.000, green: 0.271, blue: 0.227, alpha: 1.0)   // #FF453A
    )
    static let redTint = dynamic(
        light: NSColor(srgbRed: 0.992, green: 0.949, blue: 0.949, alpha: 1.0),
        dark: NSColor(srgbRed: 1.000, green: 0.271, blue: 0.227, alpha: 0.14)
    )
    static let orangeTint = dynamic(
        light: NSColor(srgbRed: 0.996, green: 0.969, blue: 0.937, alpha: 1.0),
        dark: NSColor(srgbRed: 1.000, green: 0.624, blue: 0.039, alpha: 0.14)
    )

    static func color(for severity: StatusSeverity) -> Color {
        switch severity {
        case .normal: return green
        case .warning: return orange
        case .error: return red
        case .muted: return textMuted
        }
    }

    static func tint(for severity: StatusSeverity) -> Color {
        switch severity {
        case .error: return redTint
        case .warning: return orangeTint
        case .normal, .muted: return softButtonFill
        }
    }
}

// MARK: - Brand Monochrome Vector Icons

/// Custom vector glyph matching the user's monochrome Arched Door icon (open/closed animation).
struct SesameDoorArtwork: View {
    var isOpen: Bool = true
    var inkColor: Color = SesameTheme.textPrimary
    var holeColor: Color = SesameTheme.canvasBg

    var body: some View {
        GeometryReader { geo in
            let sx = geo.size.width / 100.0
            let sy = geo.size.height / 100.0

            ZStack {
                Path { p in
                    p.move(to: CGPoint(x: 18 * sx, y: 36 * sy))
                    p.addLine(to: CGPoint(x: 27 * sx, y: 40 * sy))
                    p.move(to: CGPoint(x: 15 * sx, y: 51 * sy))
                    p.addLine(to: CGPoint(x: 26 * sx, y: 49 * sy))
                }
                .stroke(inkColor, style: StrokeStyle(lineWidth: max(1.4, 5.5 * sx), lineCap: .round))
                .opacity(isOpen ? 1.0 : 0.0)
                .animation(.easeInOut(duration: 0.25), value: isOpen)

                Path { p in
                    p.move(to: CGPoint(x: 36 * sx, y: 75 * sy))
                    p.addLine(to: CGPoint(x: 36 * sx, y: 37 * sy))
                    p.addCurve(
                        to: CGPoint(x: 58 * sx, y: 18 * sy),
                        control1: CGPoint(x: 36 * sx, y: 22 * sy),
                        control2: CGPoint(x: 47 * sx, y: 16 * sy)
                    )
                    p.addCurve(
                        to: CGPoint(x: 70 * sx, y: 25 * sy),
                        control1: CGPoint(x: 64 * sx, y: 19 * sy),
                        control2: CGPoint(x: 68 * sx, y: 22 * sy)
                    )
                }
                .stroke(inkColor, style: StrokeStyle(lineWidth: max(1.8, 7.5 * sx), lineCap: .butt))

                if isOpen {
                    Path { p in
                        p.move(to: CGPoint(x: 58 * sx, y: 31 * sy))
                        p.addQuadCurve(to: CGPoint(x: 63 * sx, y: 25 * sy), control: CGPoint(x: 58 * sx, y: 26 * sy))
                        p.addLine(to: CGPoint(x: 80 * sx, y: 20 * sy))
                        p.addQuadCurve(to: CGPoint(x: 87 * sx, y: 26 * sy), control: CGPoint(x: 86 * sx, y: 19 * sy))
                        p.addLine(to: CGPoint(x: 87 * sx, y: 72 * sy))
                        p.addQuadCurve(to: CGPoint(x: 81 * sx, y: 79 * sy), control: CGPoint(x: 87 * sx, y: 77 * sy))
                        p.addLine(to: CGPoint(x: 63 * sx, y: 86 * sy))
                        p.addQuadCurve(to: CGPoint(x: 58 * sx, y: 81 * sy), control: CGPoint(x: 58 * sx, y: 87 * sy))
                        p.closeSubpath()
                    }
                    .fill(inkColor)

                    Circle()
                        .fill(holeColor)
                        .frame(width: 8.5 * sx, height: 8.5 * sy)
                        .position(x: 67 * sx, y: 54 * sy)
                } else {
                    RoundedRectangle(cornerRadius: 4 * sx)
                        .fill(inkColor)
                        .frame(width: 31 * sx, height: 53 * sy)
                        .position(x: 58 * sx, y: 52 * sy)

                    Circle()
                        .fill(holeColor)
                        .frame(width: 8 * sx, height: 8 * sy)
                        .position(x: 65 * sx, y: 53 * sy)
                }
            }
        }
        .aspectRatio(1, contentMode: .fit)
    }
}

/// Custom vector glyph matching the user's plump monochrome Black Sesame Seed icon.
struct SesameSeedArtwork: View {
    var seedColor: Color = SesameTheme.textPrimary
    var highlightColor: Color = SesameTheme.surface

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

/// Renders an authentic macOS monochrome template NSImage of the Arched Door for the top menu bar.
enum SesameMenuBarIconFactory {
    static let openDoorImage: NSImage = makeDoorTemplate(isOpen: true)
    static let closedDoorImage: NSImage = makeDoorTemplate(isOpen: false)

    private static func makeDoorTemplate(isOpen: Bool) -> NSImage {
        let size = NSSize(width: 18, height: 18)
        let img = NSImage(size: size, flipped: true) { rect in
            let sx = rect.width / 100.0
            let sy = rect.height / 100.0
            NSColor.black.set()

            if isOpen {
                let ticks = NSBezierPath()
                ticks.lineWidth = 7.5 * sx
                ticks.lineCapStyle = .round
                ticks.move(to: NSPoint(x: 16 * sx, y: 36 * sy))
                ticks.line(to: NSPoint(x: 26 * sx, y: 40 * sy))
                ticks.move(to: NSPoint(x: 13 * sx, y: 52 * sy))
                ticks.line(to: NSPoint(x: 25 * sx, y: 50 * sy))
                ticks.stroke()
            }

            let arch = NSBezierPath()
            arch.lineWidth = 9.0 * sx
            arch.move(to: NSPoint(x: 35 * sx, y: 78 * sy))
            arch.line(to: NSPoint(x: 35 * sx, y: 36 * sy))
            arch.curve(
                to: NSPoint(x: 60 * sx, y: 17 * sy),
                controlPoint1: NSPoint(x: 35 * sx, y: 20 * sy),
                controlPoint2: NSPoint(x: 48 * sx, y: 15 * sy)
            )
            arch.curve(
                to: NSPoint(x: 72 * sx, y: 24 * sy),
                controlPoint1: NSPoint(x: 66 * sx, y: 18 * sy),
                controlPoint2: NSPoint(x: 70 * sx, y: 21 * sy)
            )
            arch.stroke()

            let leaf = NSBezierPath()
            if isOpen {
                leaf.move(to: NSPoint(x: 56 * sx, y: 30 * sy))
                leaf.line(to: NSPoint(x: 86 * sx, y: 20 * sy))
                leaf.line(to: NSPoint(x: 86 * sx, y: 76 * sy))
                leaf.line(to: NSPoint(x: 56 * sx, y: 88 * sy))
                leaf.close()
                leaf.fill()

                NSGraphicsContext.current?.compositingOperation = .clear
                let knob = NSBezierPath(ovalIn: NSRect(x: 62 * sx, y: 50 * sy, width: 10 * sx, height: 10 * sy))
                knob.fill()
            } else {
                let shutRect = NSRect(x: 43 * sx, y: 26 * sy, width: 32 * sx, height: 54 * sy)
                let shut = NSBezierPath(roundedRect: shutRect, xRadius: 5 * sx, yRadius: 5 * sy)
                shut.fill()

                NSGraphicsContext.current?.compositingOperation = .clear
                let knob = NSBezierPath(ovalIn: NSRect(x: 62 * sx, y: 50 * sy, width: 9 * sx, height: 9 * sy))
                knob.fill()
            }
            return true
        }
        img.isTemplate = true
        return img
    }
}

// MARK: - Native macOS Reusable Layout Primitives & Buttons

struct NativeGroupedBox<Content: View>: View {
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            content()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(SesameTheme.surface, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .stroke(SesameTheme.border, lineWidth: 1)
        )
    }
}

struct NativeHairline: View {
    var body: some View {
        Rectangle()
            .fill(SesameTheme.divider)
            .frame(height: 1)
    }
}

struct NativeStatusDot: View {
    let color: Color
    var size: CGFloat = 6

    var body: some View {
        Circle()
            .fill(color)
            .frame(width: size, height: size)
    }
}

struct NativeSoftButtonStyle: ButtonStyle {
    var compact: Bool = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: compact ? 11.5 : 12, weight: .medium))
            .foregroundStyle(SesameTheme.textPrimary)
            .padding(.horizontal, compact ? 10 : 12)
            .padding(.vertical, compact ? 5 : 6.5)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(configuration.isPressed ? SesameTheme.softButtonPressed : SesameTheme.softButtonFill)
            )
    }
}

struct NativeOutlineButtonStyle: ButtonStyle {
    var compact: Bool = false
    var textColor: Color = SesameTheme.textPrimary

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: compact ? 11.5 : 12, weight: .medium))
            .foregroundStyle(textColor)
            .padding(.horizontal, compact ? 10 : 12)
            .padding(.vertical, compact ? 5 : 6.5)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(configuration.isPressed ? SesameTheme.softButtonFill : SesameTheme.surface)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .stroke(SesameTheme.outlineBorder, lineWidth: 1)
            )
    }
}

/// Compact native macOS toolbar icon button: subtle glyph at rest, crisp white rounded-square pill on hover.
struct NativeFooterIconButton: View {
    let systemName: String
    let helpText: String
    var hoverTint: Color = SesameTheme.textPrimary
    var spinDegrees: Double = 0
    let action: () -> Void

    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(isHovered ? hoverTint : SesameTheme.textSecondary)
                .rotationEffect(.degrees(spinDegrees))
                .frame(width: 26, height: 26)
                .background(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(isHovered ? SesameTheme.surface : Color.clear)
                        .shadow(
                            color: isHovered ? Color.black.opacity(0.07) : Color.clear,
                            radius: 2,
                            y: 0.8
                        )
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .stroke(isHovered ? SesameTheme.border.opacity(0.85) : Color.clear, lineWidth: 0.7)
                )
                .contentShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
        }
        .buttonStyle(NativeFooterIconPressStyle())
        .help(helpText)
        .onHover { hovering in
            withAnimation(.easeOut(duration: 0.12)) {
                isHovered = hovering
            }
        }
    }
}

private struct NativeFooterIconPressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.93 : 1.0)
            .opacity(configuration.isPressed ? 0.75 : 1.0)
            .animation(.easeOut(duration: 0.08), value: configuration.isPressed)
    }
}

/// Interactive slim macOS switch supporting both click and smooth horizontal drag/slide.
struct NativeSlidingSwitchStyle: ToggleStyle {
    var onColor: Color = SesameTheme.green

    func makeBody(configuration: Configuration) -> some View {
        NativeSlidingSwitchControl(isOn: configuration.$isOn, onColor: onColor)
    }
}

private struct NativeSlidingSwitchControl: View {
    @Binding var isOn: Bool
    let onColor: Color

    @State private var dragTranslation: CGFloat = 0
    @State private var isDragging: Bool = false

    private let width: CGFloat = 34
    private let height: CGFloat = 19
    private let thumbSize: CGFloat = 15
    private let padding: CGFloat = 2

    private var maxTravel: CGFloat {
        width - thumbSize - padding * 2
    }

    private var currentOffsetX: CGFloat {
        let base = isOn ? maxTravel : 0
        if isDragging {
            return min(maxTravel, max(0, base + dragTranslation))
        }
        return base
    }

    private var effectiveOnVisual: Bool {
        if isDragging {
            return currentOffsetX >= maxTravel * 0.5
        }
        return isOn
    }

    var body: some View {
        ZStack(alignment: .leading) {
            Capsule()
                .fill(effectiveOnVisual ? onColor : SesameTheme.switchOffTrack)
                .frame(width: width, height: height)
                .animation(.easeInOut(duration: 0.18), value: effectiveOnVisual)

            Circle()
                .fill(Color.white)
                .frame(width: thumbSize, height: thumbSize)
                .shadow(color: .black.opacity(0.14), radius: 1.0, y: 0.6)
                .offset(x: padding + currentOffsetX)
                .animation(isDragging ? nil : .spring(response: 0.24, dampingFraction: 0.80), value: currentOffsetX)
        }
        .frame(width: width, height: height)
        .contentShape(Rectangle())
        .gesture(
            DragGesture(minimumDistance: 0)
                .onChanged { value in
                    if abs(value.translation.width) > 2 {
                        isDragging = true
                        dragTranslation = value.translation.width
                    }
                }
                .onEnded { value in
                    let finalState: Bool
                    if isDragging {
                        let projected = (isOn ? maxTravel : 0) + value.translation.width
                        finalState = projected >= maxTravel * 0.5
                    } else {
                        finalState = !isOn
                    }
                    isDragging = false
                    dragTranslation = 0
                    withAnimation(.spring(response: 0.24, dampingFraction: 0.80)) {
                        isOn = finalState
                    }
                }
        )
        .accessibilityAddTraits(.isButton)
    }
}

/// Smooth spring-sliding segmented control supporting both click and horizontal drag/slide across segments.
struct NativeSlidingSegmentedControl<Option: Hashable>: View {
    let options: [Option]
    @Binding var selection: Option
    let titleProvider: (Option) -> String
    var fontSize: CGFloat = 12
    var verticalPadding: CGFloat = 5
    var horizontalItemPadding: CGFloat = 8
    var fillWidth: Bool = true
    var showTrack: Bool = true
    var cornerRadius: CGFloat = 6
    var onSelect: ((Option) -> Void)? = nil

    @Namespace private var pillNamespace

    var body: some View {
        GeometryReader { geo in
            HStack(spacing: showTrack ? 2 : 4) {
                ForEach(options, id: \.self) { option in
                    let active = (selection == option)
                    Button {
                        select(option)
                    } label: {
                        Text(titleProvider(option))
                            .font(.system(size: fontSize, weight: active ? .medium : .regular))
                            .foregroundStyle(active ? SesameTheme.textPrimary : SesameTheme.textSecondary)
                            .padding(.horizontal, fillWidth ? 4 : horizontalItemPadding)
                            .padding(.vertical, verticalPadding)
                            .frame(maxWidth: fillWidth ? .infinity : nil)
                            .background {
                                if active {
                                    RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                                        .fill(SesameTheme.surface)
                                        .overlay(
                                            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                                                .stroke(SesameTheme.border, lineWidth: showTrack ? 0.8 : 1.0)
                                        )
                                        .matchedGeometryEffect(id: "slidingSegmentPill", in: pillNamespace)
                                }
                            }
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(showTrack ? 2.5 : 0)
            .background {
                if showTrack {
                    RoundedRectangle(cornerRadius: cornerRadius + 2, style: .continuous)
                        .fill(SesameTheme.segTrack)
                }
            }
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 6)
                    .onChanged { value in
                        guard !options.isEmpty, geo.size.width > 0 else { return }
                        let fraction = max(0, min(0.999, value.location.x / geo.size.width))
                        let idx = Int(fraction * CGFloat(options.count))
                        if options.indices.contains(idx), options[idx] != selection {
                            select(options[idx])
                        }
                    }
            )
        }
        .frame(height: verticalPadding * 2 + fontSize + (showTrack ? 9 : 5))
    }

    private func select(_ option: Option) {
        withAnimation(.spring(response: 0.24, dampingFraction: 0.84)) {
            selection = option
        }
        onSelect?(option)
    }
}

/// Aligns the native macOS window close/minimize/zoom buttons vertically to the exact centerline of our custom top bar.
struct WindowTitlebarAligner: NSViewRepresentable {
    let targetCenterYFromTop: CGFloat

    func makeNSView(context: Context) -> TitlebarAlignHelperView {
        let view = TitlebarAlignHelperView()
        view.targetCenterYFromTop = targetCenterYFromTop
        return view
    }

    func updateNSView(_ nsView: TitlebarAlignHelperView, context: Context) {
        nsView.targetCenterYFromTop = targetCenterYFromTop
        nsView.alignWindowTrafficLights()
    }
}

final class TitlebarAlignHelperView: NSView {
    var targetCenterYFromTop: CGFloat = 20
    private var resizeObserver: NSObjectProtocol?

    override func hitTest(_ point: NSPoint) -> NSView? {
        nil
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let obs = resizeObserver {
            NotificationCenter.default.removeObserver(obs)
            resizeObserver = nil
        }
        guard let window else { return }
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.isMovableByWindowBackground = true
        window.styleMask.insert(.fullSizeContentView)

        alignWindowTrafficLights()
        DispatchQueue.main.async { [weak self] in
            self?.alignWindowTrafficLights()
        }

        resizeObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didResizeNotification,
            object: window,
            queue: .main
        ) { [weak self] _ in
            self?.alignWindowTrafficLights()
        }
    }

    deinit {
        if let obs = resizeObserver {
            NotificationCenter.default.removeObserver(obs)
        }
    }

    func alignWindowTrafficLights() {
        guard let window else { return }
        let types: [NSWindow.ButtonType] = [.closeButton, .miniaturizeButton, .zoomButton]
        for type in types {
            guard let btn = window.standardWindowButton(type),
                  let container = btn.superview else { continue }
            let containerHeight = container.bounds.height
            let btnHeight = btn.frame.height
            // In AppKit bottom-up coordinates, distance from top edge = targetCenterYFromTop
            let desiredY: CGFloat
            if container.isFlipped {
                desiredY = max(2, targetCenterYFromTop - btnHeight / 2.0)
            } else {
                desiredY = max(1, min(containerHeight - btnHeight - 1, containerHeight - targetCenterYFromTop - btnHeight / 2.0))
            }
            var frame = btn.frame
            if abs(frame.origin.y - desiredY) > 0.4 {
                frame.origin.y = desiredY
                btn.frame = frame
            }
        }
    }
}

/// Sleek orange -> amber -> green semantic gradient distance track with gliding Black Sesame badge & mini arched door.
struct GradientSesameDistanceTrack: View {
    let currentRSSI: Double?
    let lockThreshold: Double
    let unlockThreshold: Double
    let isStale: Bool
    let isDoorOpen: Bool

    private let minDBM: Double = -92.0
    private let maxDBM: Double = -40.0

    private func ratio(_ dbm: Double) -> CGFloat {
        let clamped = min(maxDBM, max(minDBM, dbm))
        return CGFloat((clamped - minDBM) / (maxDBM - minDBM))
    }

    var body: some View {
        GeometryReader { geo in
            let doorSpace: CGFloat = 22
            let trackWidth = max(40, geo.size.width - doorSpace)
            let lockX = trackWidth * ratio(lockThreshold)
            let unlockX = trackWidth * ratio(unlockThreshold)
            let liveRSSI = isStale ? nil : currentRSSI
            let sesameX = liveRSSI.map { max(10, min(trackWidth - 10, trackWidth * ratio($0))) }

            ZStack(alignment: .leading) {
                Capsule()
                    .fill(SesameTheme.segTrack)
                    .frame(width: trackWidth, height: 4)

                if let sx = sesameX {
                    Capsule()
                        .fill(
                            LinearGradient(
                                stops: [
                                    .init(color: SesameTheme.orange, location: 0.0),
                                    .init(color: SesameTheme.orange, location: 0.36),
                                    .init(color: SesameTheme.amber, location: 0.56),
                                    .init(color: SesameTheme.green, location: 0.76),
                                    .init(color: SesameTheme.green, location: 1.0)
                                ],
                                startPoint: .leading,
                                endPoint: .trailing
                            )
                        )
                        .frame(width: trackWidth, height: 4)
                        .mask(alignment: .leading) {
                            Capsule()
                                .frame(width: max(6, sx), height: 4)
                        }
                        .animation(.easeOut(duration: 0.22), value: sx)
                }

                // Thin Lock Threshold Tick (Orange)
                Capsule()
                    .fill(SesameTheme.orange)
                    .frame(width: 1.8, height: 12)
                    .offset(x: lockX)

                // Thin Unlock Threshold Tick (Green)
                Capsule()
                    .fill(SesameTheme.green)
                    .frame(width: 1.8, height: 12)
                    .offset(x: unlockX)

                // Gliding Black Sesame Seed Badge
                ZStack {
                    Circle()
                        .fill(SesameTheme.surface)
                        .frame(width: 21, height: 21)
                        .overlay(
                            Circle()
                                .stroke(sesameX != nil ? SesameTheme.textPrimary : SesameTheme.outlineBorder, lineWidth: 1.3)
                        )
                        .shadow(color: .black.opacity(0.08), radius: 1.5, y: 0.5)

                    SesameSeedArtwork(
                        seedColor: sesameX != nil ? SesameTheme.textPrimary : SesameTheme.textMuted,
                        highlightColor: SesameTheme.surface
                    )
                    .frame(width: 12, height: 12)
                }
                .opacity(sesameX != nil ? 1.0 : 0.55)
                .offset(x: (sesameX ?? 10) - 10.5)
                .animation(.spring(response: 0.30, dampingFraction: 0.82), value: sesameX ?? 10)

                // Compact Arched Door at Right End
                SesameDoorArtwork(
                    isOpen: isDoorOpen,
                    inkColor: SesameTheme.textPrimary,
                    holeColor: SesameTheme.surface
                )
                .frame(width: 17, height: 17)
                .offset(x: trackWidth + 5)
            }
            .frame(maxHeight: .infinity)
        }
        .frame(height: 24)
    }
}
