import SwiftUI
import AppKit
import TermFlowCore

// MARK: - Window Chrome Layout Constants

public enum WindowChromeMetrics {
    public static let titlebarHeight: CGFloat = 42
    public static let trafficLightsLeadingInset: CGFloat = 78
    public static let trafficLightCenterY: CGFloat = 21
    public static let trafficLightStartX: CGFloat = 14
    public static let trafficLightSpacing: CGFloat = 20
    public static let dragRegionMinWidth: CGFloat = 112
    public static let defaultWindowWidth: CGFloat = 1280
    public static let defaultWindowHeight: CGFloat = 820
    public static let minWindowWidth: CGFloat = 920
    public static let minWindowHeight: CGFloat = 600
}

// MARK: - Accessibility Identifiers

public enum TermFlowAccessibilityID {
    public static let tabbar = "termflow.tabbar"
    public static let dragRegion = "termflow.dragRegion"
    public static let terminal = "termflow.terminal"
    public static let snippetPopover = "termflow.snippetPopover"
    public static let commandPalette = "termflow.commandPalette"
}

// MARK: - Locale-Safe Formatting (Never inserts thousands commas into ports/line numbers)

public enum TermFlowFormatting {
    public static func hostEndpoint(_ host: TermFlowCore.Host) -> String {
        "\(host.username)@\(host.hostname):\(host.port)"
    }

    public static func hostSubtitle(_ host: TermFlowCore.Host, showAddress: Bool = false) -> String {
        guard showAddress else {
            return "ssh, \(host.username)"
        }
        if host.port == 22 {
            return "ssh, \(host.username)@\(host.hostname)"
        }
        return "ssh, \(host.username)@\(host.hostname):\(host.port)"
    }

    public static func hostPickerLabel(_ host: TermFlowCore.Host) -> String {
        "\(host.label) (\(host.username)@\(host.hostname))"
    }

    public static func portMapping(_ rule: PortForwardRule) -> String {
        switch rule.direction {
        case .local:
            return "\(rule.bindAddress):\(rule.localPort) → \(rule.remoteHost):\(rule.remotePort)"
        case .remote:
            return "\(rule.bindAddress):\(rule.remotePort) ← \(rule.remoteHost):\(rule.localPort)"
        case .dynamic:
            return "SOCKS5 \(rule.bindAddress):\(rule.localPort)"
        }
    }
}

// MARK: - App Chrome Palette (Termius-Aligned Neutral & Dual-Accent System)

public struct AppChromePalette: Sendable {
    public let theme: TerminalTheme
    public let isDark: Bool

    public let chromeBar: Color
    public let sidebarBg: Color
    public let canvasBg: Color
    public let surfaceBg: Color
    public let surfaceHover: Color
    public let popoverBg: Color
    public let inputBg: Color
    public let border: Color
    public let borderStrong: Color
    public let textPrimary: Color
    public let textSecondary: Color
    public let textTertiary: Color

    public let accent: Color
    public let accentHover: Color
    public let accentSoft: Color
    public let connectedAccent: Color
    public let connectedAccentBright: Color
    public let connectedSoft: Color
    public let focusBorder: Color

    public let matchHighlightBg: Color
    public let matchHighlightFg: Color
    public let success: Color
    public let warning: Color
    public let danger: Color

    public init(theme: TerminalTheme) {
        self.theme = theme
        self.isDark = theme.isDark

        if theme.isDark {
            if theme.id == "termflow-midnight" {
                self.chromeBar = Color(hex: "#141729")
                self.sidebarBg = Color(hex: "#141729")
                self.canvasBg = Color(hex: "#1D2033")
                self.surfaceBg = Color(hex: "#282B3D")
                self.surfaceHover = Color(hex: "#32364A")
                self.popoverBg = Color(hex: "#282B3D")
                self.inputBg = Color(hex: "#141729")
                self.border = Color(hex: "#8D91A5").opacity(0.12)
                self.borderStrong = Color(hex: "#3E4257")
                self.textPrimary = Color(hex: "#FFFFFF")
                self.textSecondary = Color(hex: "#8D91A5")
                self.textTertiary = Color(hex: "#5A5E73")

                let accentColor = Color(hex: "#2091F6")
                self.accent = accentColor
                self.accentHover = Color(hex: "#58ADF8")
                self.accentSoft = accentColor.opacity(0.16)
                self.connectedAccent = Color(hex: "#21B568")
                self.connectedAccentBright = Color(hex: "#00D67A")
                self.connectedSoft = Color(hex: "#21B568").opacity(0.20)
                self.focusBorder = accentColor
                self.matchHighlightBg = accentColor.opacity(0.26)
                self.matchHighlightFg = Color.white
                self.success = Color(hex: "#21B568")
                self.warning = Color(hex: "#F8AA4B")
                self.danger = Color(hex: "#F25E61")
            } else {
                let base = NSColor(hex: theme.backgroundHex)
                let deepChrome = Color(nsColor: base.blended(withFraction: 0.24, of: .black) ?? base)
                self.chromeBar = deepChrome
                self.sidebarBg = deepChrome
                self.canvasBg = Color(hex: theme.backgroundHex)
                self.surfaceBg = Color(nsColor: base.blended(withFraction: 0.09, of: .white) ?? base)
                self.surfaceHover = Color(nsColor: base.blended(withFraction: 0.16, of: .white) ?? base)
                self.popoverBg = Color(nsColor: base.blended(withFraction: 0.11, of: .white) ?? base)
                self.inputBg = Color(nsColor: base.blended(withFraction: 0.18, of: .black) ?? base)
                self.border = Color.white.opacity(0.08)
                self.borderStrong = Color.white.opacity(0.16)
                self.textPrimary = Color(hex: theme.foregroundHex)
                self.textSecondary = Color(hex: theme.foregroundHex).opacity(0.68)
                self.textTertiary = Color(hex: theme.foregroundHex).opacity(0.45)

                let accentNS = NSColor(hex: theme.accentHex)
                let accentColor = Color(hex: theme.accentHex)
                self.accent = accentColor
                self.accentHover = Color(nsColor: accentNS.blended(withFraction: 0.22, of: .white) ?? accentNS)
                self.accentSoft = accentColor.opacity(0.16)
                self.connectedAccent = Color(hex: "#21B568")
                self.connectedAccentBright = Color(hex: "#00D67A")
                self.connectedSoft = Color(hex: "#21B568").opacity(0.20)
                self.focusBorder = accentColor
                self.matchHighlightBg = accentColor.opacity(0.26)
                self.matchHighlightFg = Color.white
                self.success = Color(hex: "#21B568")
                self.warning = Color(hex: "#F8AA4B")
                self.danger = Color(hex: "#F25E61")
            }
        } else {
            self.chromeBar = Color(hex: "#E5E9EC")
            self.sidebarBg = Color(hex: "#E5E9EC")
            self.canvasBg = Color(hex: "#EDF1F2")
            self.surfaceBg = Color(hex: "#FFFFFF")
            self.surfaceHover = Color(hex: "#F5F8FA")
            self.popoverBg = Color(hex: "#FFFFFF")
            self.inputBg = Color(hex: "#F7F9FA")
            self.border = Color(hex: "#141729").opacity(0.08)
            self.borderStrong = Color(hex: "#141729").opacity(0.16)
            self.textPrimary = Color(hex: "#141729")
            self.textSecondary = Color(hex: "#798C94")
            self.textTertiary = Color(hex: "#9BAAB1")

            let accentColor = Color(hex: theme.accentHex)
            self.accent = accentColor
            self.accentHover = Color(hex: "#167AD4")
            self.accentSoft = accentColor.opacity(0.12)
            self.connectedAccent = Color(hex: "#16A34A")
            self.connectedAccentBright = Color(hex: "#15803D")
            self.connectedSoft = Color(hex: "#21B568").opacity(0.16)
            self.focusBorder = accentColor
            self.matchHighlightBg = accentColor.opacity(0.18)
            self.matchHighlightFg = accentColor
            self.success = Color(hex: "#16A34A")
            self.warning = Color(hex: "#D97706")
            self.danger = Color(hex: "#DC2626")
        }
    }
}

// MARK: - Color Hex Helpers & SwiftTerm Conversion

public extension Color {
    init(hex: String) {
        let (r, g, b) = HexColorParser.rgbComponents(hex)
        self.init(.sRGB, red: r, green: g, blue: b, opacity: 1.0)
    }
}

public extension NSColor {
    convenience init(hex: String) {
        let (r, g, b) = HexColorParser.rgbComponents(hex)
        self.init(srgbRed: r, green: g, blue: b, alpha: 1.0)
    }
}

public enum HexColorParser {
    public static func rgbComponents(_ hex: String) -> (Double, Double, Double) {
        var cleaned = hex.trimmingCharacters(in: .whitespacesAndNewlines)
        if cleaned.hasPrefix("#") {
            cleaned.removeFirst()
        }
        guard cleaned.count == 6, let value = UInt64(cleaned, radix: 16) else {
            return (0.11, 0.11, 0.17)
        }
        let r = Double((value >> 16) & 0xFF) / 255.0
        let g = Double((value >> 8) & 0xFF) / 255.0
        let b = Double(value & 0xFF) / 255.0
        return (r, g, b)
    }
}

// MARK: - Termius Semantic Host Icon Badges

public struct TermiusHostBadgeStyle: Sendable, Equatable {
    public let symbol: String
    public let backgroundHex: String

    public init(symbol: String, backgroundHex: String) {
        self.symbol = symbol
        self.backgroundHex = backgroundHex
    }

    public var backgroundColor: Color {
        Color(hex: backgroundHex)
    }
}

public enum TermiusHostBadgeResolver {
    public static func resolve(for host: TermFlowCore.Host) -> TermiusHostBadgeStyle {
        resolve(label: host.label, hostname: host.hostname, tags: host.tags)
    }

    public static func resolve(label: String, hostname: String, tags: [String]) -> TermiusHostBadgeStyle {
        let haystack = ([label, hostname] + tags)
            .joined(separator: " ")
            .lowercased()

        if haystack.contains("ubuntu") {
            return TermiusHostBadgeStyle(symbol: "circle.grid.hex.fill", backgroundHex: "#E95420")
        }
        if haystack.contains("debian") || haystack.contains("centos") || haystack.contains("redhat") || haystack.contains("rhel") {
            return TermiusHostBadgeStyle(symbol: "cube.fill", backgroundHex: "#CE0056")
        }
        if haystack.contains("macos") || haystack.contains("apple") || haystack.contains("macbook")
            || haystack.contains("macmini") || haystack.contains("macstudio") || haystack.contains("darwin") {
            return TermiusHostBadgeStyle(symbol: "desktopcomputer", backgroundHex: "#49A3F2")
        }
        if haystack.contains("nas") || haystack.contains("storage") || haystack.contains("gitea")
            || haystack.contains("synology") || haystack.contains("truenas") || haystack.contains("backup") {
            return TermiusHostBadgeStyle(symbol: "externaldrive.fill", backgroundHex: "#21B568")
        }
        if haystack.contains("bastion") || haystack.contains("jump") || haystack.contains("proxy")
            || haystack.contains("gateway") || haystack.contains("vpn") {
            return TermiusHostBadgeStyle(symbol: "arrow.triangle.branch", backgroundHex: "#AF5FFF")
        }
        if haystack.contains("docker") || haystack.contains("k8s") || haystack.contains("kube")
            || haystack.contains("container") {
            return TermiusHostBadgeStyle(symbol: "shippingbox.fill", backgroundHex: "#2091F6")
        }
        if haystack.contains("postgres") || haystack.contains("mysql") || haystack.contains("redis")
            || haystack.contains("mongo") || haystack.contains("database") || haystack.contains("db") {
            return TermiusHostBadgeStyle(symbol: "cylinder.split.1x2.fill", backgroundHex: "#F8AA4B")
        }
        return TermiusHostBadgeStyle(symbol: "server.rack", backgroundHex: "#2091F6")
    }
}

public struct TermiusHostBadgeView: View {
    public let style: TermiusHostBadgeStyle
    public let size: CGFloat
    public let cornerRadius: CGFloat

    public init(style: TermiusHostBadgeStyle, size: CGFloat = 38, cornerRadius: CGFloat = 10) {
        self.style = style
        self.size = size
        self.cornerRadius = cornerRadius
    }

    public init(host: TermFlowCore.Host, size: CGFloat = 38, cornerRadius: CGFloat = 10) {
        self.style = TermiusHostBadgeResolver.resolve(for: host)
        self.size = size
        self.cornerRadius = cornerRadius
    }

    public var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                .fill(style.backgroundColor)
                .frame(width: size, height: size)
            Image(systemName: style.symbol)
                .font(.system(size: round(size * 0.44), weight: .semibold))
                .foregroundStyle(.white)
        }
    }
}

// MARK: - Clean Focus-Ring-Free Input Field

public struct TermFlowTextField: View {
    private let placeholder: String
    @Binding private var text: String
    private let palette: AppChromePalette
    private let isSecure: Bool
    private let isMonospaced: Bool
    private let allowCopy: Bool
    private let leadingIcon: String?
    private let onSubmit: (() -> Void)?

    @FocusState private var isFocused: Bool
    @State private var isPasswordRevealed: Bool = false
    @State private var didCopyRecently: Bool = false
    @State private var copyFeedbackTask: Task<Void, Never>?

    public init(
        _ placeholder: String,
        text: Binding<String>,
        palette: AppChromePalette,
        isSecure: Bool = false,
        isMonospaced: Bool = false,
        allowCopy: Bool = false,
        leadingIcon: String? = nil,
        onSubmit: (() -> Void)? = nil
    ) {
        self.placeholder = placeholder
        self._text = text
        self.palette = palette
        self.isSecure = isSecure
        self.isMonospaced = isMonospaced
        self.allowCopy = allowCopy
        self.leadingIcon = leadingIcon
        self.onSubmit = onSubmit
    }

    public var body: some View {
        HStack(spacing: 8) {
            if let leadingIcon {
                Image(systemName: leadingIcon)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(isFocused ? palette.focusBorder : palette.textSecondary)
            }
            Group {
                if isSecure && !isPasswordRevealed {
                    SecureField(placeholder, text: $text)
                } else {
                    TextField(placeholder, text: $text)
                }
            }
            .textFieldStyle(.plain)
            .focusEffectDisabled()
            .focused($isFocused)
            .font(isMonospaced ? .system(size: 12.5, design: .monospaced) : .system(size: 13))
            .foregroundStyle(palette.textPrimary)
            .onSubmit {
                onSubmit?()
            }

            if leadingIcon == "magnifyingglass", !text.isEmpty {
                Button {
                    text = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 12))
                        .foregroundStyle(palette.textTertiary)
                }
                .buttonStyle(.termFlowFlat)
            }

            if allowCopy || isSecure {
                HStack(spacing: 2) {
                    if allowCopy, !text.isEmpty {
                        TermFlowInlineFieldActionButton(
                            icon: didCopyRecently ? "checkmark" : "doc.on.doc",
                            foreground: didCopyRecently ? palette.connectedAccent : palette.textSecondary,
                            hoverForeground: didCopyRecently ? palette.connectedAccent : palette.textPrimary,
                            palette: palette,
                            help: didCopyRecently ? "已复制" : "复制"
                        ) {
                            let pasteboard = NSPasteboard.general
                            pasteboard.clearContents()
                            pasteboard.setString(text, forType: .string)
                            didCopyRecently = true
                            copyFeedbackTask?.cancel()
                            copyFeedbackTask = Task { @MainActor in
                                try? await Task.sleep(nanoseconds: 1_600_000_000)
                                guard !Task.isCancelled else { return }
                                didCopyRecently = false
                            }
                        }
                    }

                    if isSecure {
                        TermFlowInlineFieldActionButton(
                            icon: isPasswordRevealed ? "eye.slash" : "eye",
                            foreground: isPasswordRevealed ? palette.accent : palette.textSecondary,
                            hoverForeground: palette.textPrimary,
                            palette: palette,
                            help: isPasswordRevealed ? "隐藏密码" : "显示密码"
                        ) {
                            let wasFocused = isFocused
                            isPasswordRevealed.toggle()
                            if wasFocused {
                                DispatchQueue.main.async {
                                    isFocused = true
                                }
                            }
                        }
                    }
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7.5)
        .background(palette.inputBg, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(
                    isFocused ? palette.focusBorder : palette.border,
                    lineWidth: isFocused ? 1.2 : 1
                )
        )
        .onDisappear {
            copyFeedbackTask?.cancel()
            copyFeedbackTask = nil
        }
    }
}

private struct TermFlowInlineFieldActionButton: View {
    let icon: String
    let foreground: Color
    let hoverForeground: Color
    let palette: AppChromePalette
    let help: String
    let action: () -> Void

    @State private var isHovered: Bool = false

    var body: some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(isHovered ? hoverForeground : foreground)
                .frame(width: 22, height: 22)
                .contentShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
                .background(
                    (isHovered ? palette.surfaceHover.opacity(0.85) : Color.clear),
                    in: RoundedRectangle(cornerRadius: 5, style: .continuous)
                )
        }
        .buttonStyle(.termFlowFlat)
        .onHover { isHovered = $0 }
        .help(help)
    }
}

// MARK: - Flat Button Style (Zero Click-Dim / Flash)

public struct TermFlowFlatButtonStyle: ButtonStyle {
    public init() {}
    public func makeBody(configuration: Configuration) -> some View {
        configuration.label
    }
}

public extension ButtonStyle where Self == TermFlowFlatButtonStyle {
    static var termFlowFlat: TermFlowFlatButtonStyle { TermFlowFlatButtonStyle() }
}

/// Fires `onSingleClick` immediately (0ms delay, avoiding SwiftUI's ~300ms double-tap wait)
/// and fires `onDoubleClick` if a second click occurs within `NSEvent.doubleClickInterval`.
public struct InstantClickAndDoubleClickModifier: ViewModifier {
    private let onSingleClick: () -> Void
    private let onDoubleClick: () -> Void
    @State private var lastClickDate: Date = .distantPast

    public init(onSingleClick: @escaping () -> Void, onDoubleClick: @escaping () -> Void) {
        self.onSingleClick = onSingleClick
        self.onDoubleClick = onDoubleClick
    }

    public func body(content: Content) -> some View {
        content.onTapGesture {
            let now = Date()
            let isDouble = now.timeIntervalSince(lastClickDate) <= NSEvent.doubleClickInterval
            onSingleClick()
            if isDouble {
                lastClickDate = .distantPast
                onDoubleClick()
            } else {
                lastClickDate = now
            }
        }
    }
}

public extension View {
    func onInstantClick(
        single: @escaping () -> Void,
        double: @escaping () -> Void
    ) -> some View {
        modifier(InstantClickAndDoubleClickModifier(onSingleClick: single, onDoubleClick: double))
    }
}

// MARK: - Shared Termius UI Primitives (Reusable Across Stage 1 & Stage 2)

public struct TermFlowPillButton: View {
    let title: String
    let icon: String?
    let isActive: Bool
    let palette: AppChromePalette
    let action: () -> Void

    @State private var isHovered: Bool = false

    public init(
        title: String,
        icon: String? = nil,
        isActive: Bool,
        palette: AppChromePalette,
        action: @escaping () -> Void
    ) {
        self.title = title
        self.icon = icon
        self.isActive = isActive
        self.palette = palette
        self.action = action
    }

    public var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                if let icon {
                    Image(systemName: icon)
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(
                            isActive
                                ? palette.accent
                                : (isHovered ? palette.textPrimary : palette.textSecondary)
                        )
                }
                Text(title)
                    .font(.system(size: 12, weight: isActive ? .semibold : .medium))
                    .foregroundStyle(isActive || isHovered ? palette.textPrimary : palette.textSecondary)
                    .lineLimit(1)
            }
            .padding(.horizontal, 11)
            .frame(height: 28)
            .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(
                        isActive
                            ? palette.surfaceBg
                            : (isHovered ? palette.surfaceBg.opacity(palette.isDark ? 0.6 : 0.85) : Color.clear)
                    )
            )
        }
        .buttonStyle(.termFlowFlat)
        .onHover { isHovered = $0 }
    }
}

public struct TermFlowPrimaryButton: View {
    let title: String
    let icon: String?
    let tint: Color?
    let hoverTint: Color?
    let palette: AppChromePalette
    let isDisabled: Bool
    let action: () -> Void

    @State private var isHovered: Bool = false

    public init(
        _ title: String,
        icon: String? = nil,
        tint: Color? = nil,
        hoverTint: Color? = nil,
        palette: AppChromePalette,
        isDisabled: Bool = false,
        action: @escaping () -> Void
    ) {
        self.title = title
        self.icon = icon
        self.tint = tint
        self.hoverTint = hoverTint
        self.palette = palette
        self.isDisabled = isDisabled
        self.action = action
    }

    public var body: some View {
        let baseFill = tint ?? palette.accent
        let hoverFill = hoverTint ?? (tint?.opacity(0.88) ?? palette.accentHover)

        Button(action: action) {
            HStack(spacing: 5) {
                if let icon {
                    Image(systemName: icon)
                        .font(.system(size: 11, weight: .bold))
                }
                Text(title)
                    .font(.system(size: 12, weight: .semibold))
                    .lineLimit(1)
            }
            .foregroundStyle(.white)
            .padding(.horizontal, 11)
            .frame(height: 28)
            .contentShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
            .background(
                (isHovered && !isDisabled ? hoverFill : baseFill),
                in: RoundedRectangle(cornerRadius: 7, style: .continuous)
            )
            .opacity(isDisabled ? 0.45 : 1)
        }
        .buttonStyle(.termFlowFlat)
        .disabled(isDisabled)
        .onHover { isHovered = $0 }
    }
}

public struct TermFlowSecondaryButton: View {
    let title: String
    let icon: String?
    let palette: AppChromePalette
    let isDisabled: Bool
    let action: () -> Void

    @State private var isHovered: Bool = false

    public init(
        _ title: String,
        icon: String? = nil,
        palette: AppChromePalette,
        isDisabled: Bool = false,
        action: @escaping () -> Void
    ) {
        self.title = title
        self.icon = icon
        self.palette = palette
        self.isDisabled = isDisabled
        self.action = action
    }

    public var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                if let icon {
                    Image(systemName: icon)
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(isHovered ? palette.textPrimary : palette.textSecondary)
                }
                Text(title)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(palette.textPrimary)
                    .lineLimit(1)
            }
            .padding(.horizontal, 10)
            .frame(height: 28)
            .contentShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
            .background(
                (isHovered && !isDisabled ? palette.surfaceHover : palette.surfaceBg),
                in: RoundedRectangle(cornerRadius: 7, style: .continuous)
            )
            .opacity(isDisabled ? 0.45 : 1)
        }
        .buttonStyle(.termFlowFlat)
        .disabled(isDisabled)
        .onHover { isHovered = $0 }
    }
}

public struct TermFlowIconButton: View {
    let icon: String
    let size: CGFloat
    let iconSize: CGFloat
    let cornerRadius: CGFloat
    let foreground: Color?
    let hoverForeground: Color?
    let background: Color
    let hoverBackground: Color?
    let palette: AppChromePalette
    let helpText: String?
    let action: () -> Void

    @State private var isHovered: Bool = false

    public init(
        icon: String,
        size: CGFloat = 28,
        iconSize: CGFloat = 12,
        cornerRadius: CGFloat = 7,
        foreground: Color? = nil,
        hoverForeground: Color? = nil,
        background: Color = .clear,
        hoverBackground: Color? = nil,
        palette: AppChromePalette,
        help: String? = nil,
        action: @escaping () -> Void
    ) {
        self.icon = icon
        self.size = size
        self.iconSize = iconSize
        self.cornerRadius = cornerRadius
        self.foreground = foreground
        self.hoverForeground = hoverForeground
        self.background = background
        self.hoverBackground = hoverBackground
        self.palette = palette
        self.helpText = help
        self.action = action
    }

    public var body: some View {
        let fg = isHovered
            ? (hoverForeground ?? foreground ?? palette.textPrimary)
            : (foreground ?? palette.textSecondary)
        let bg = isHovered ? (hoverBackground ?? palette.surfaceHover) : background

        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: iconSize, weight: .semibold))
                .foregroundStyle(fg)
                .frame(width: size, height: size)
                .contentShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
                .background(bg, in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
        }
        .buttonStyle(.termFlowFlat)
        .onHover { isHovered = $0 }
        .modifier(OptionalHelpModifier(text: helpText))
    }
}

private struct OptionalHelpModifier: ViewModifier {
    let text: String?

    func body(content: Content) -> some View {
        if let text {
            content.help(text)
        } else {
            content
        }
    }
}

public struct TermFlowSectionCard<Content: View>: View {
    let title: String?
    let palette: AppChromePalette
    let padding: CGFloat
    @ViewBuilder let content: () -> Content

    public init(
        title: String? = nil,
        palette: AppChromePalette,
        padding: CGFloat = 14,
        @ViewBuilder content: @escaping () -> Content
    ) {
        self.title = title
        self.palette = palette
        self.padding = padding
        self.content = content
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let title {
                Text(title)
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(palette.textSecondary)
                    .padding(.leading, 4)
            }
            VStack(alignment: .leading, spacing: 12) {
                content()
            }
            .padding(padding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(palette.surfaceBg, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
    }
}

public struct TermFlowBadge: View {
    let text: String
    let tint: Color

    public init(_ text: String, tint: Color) {
        self.text = text
        self.tint = tint
    }

    public var body: some View {
        Text(text)
            .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
            .foregroundStyle(tint)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(tint.opacity(0.14), in: RoundedRectangle(cornerRadius: 5, style: .continuous))
    }
}
