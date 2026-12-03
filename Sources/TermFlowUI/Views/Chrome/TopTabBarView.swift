import SwiftUI
import AppKit
import QuartzCore
import TermFlowCore

public struct TopTabBarView: View {
    @ObservedObject public var workspace: AppWorkspaceViewModel
    public let palette: AppChromePalette

    @State private var isHoveringPlus: Bool = false
    @State private var isHoveringPalette: Bool = false
    @State private var isHoveringDrawer: Bool = false
    @State private var isHoveringSettings: Bool = false

    public init(workspace: AppWorkspaceViewModel, palette: AppChromePalette) {
        self.workspace = workspace
        self.palette = palette
    }

    public var body: some View {
        HStack(spacing: 6) {
            // Leading clearance for native macOS traffic lights (red / yellow / green)
            WindowDragHandleView()
                .frame(width: WindowChromeMetrics.trafficLightsLeadingInset, height: WindowChromeMetrics.titlebarHeight)

            // Vaults & SFTP borderless Termius capsules
            TermFlowPillButton(
                title: "Vaults",
                icon: "square.grid.2x2",
                isActive: workspace.destination == .vaults,
                palette: palette
            ) {
                workspace.destination = .vaults
            }

            TermFlowPillButton(
                title: "SFTP",
                icon: "folder.fill",
                isActive: workspace.destination == .sftp,
                palette: palette
            ) {
                workspace.destination = .sftp
            }

            if !workspace.tabs.isEmpty {
                Rectangle()
                    .fill(palette.borderStrong.opacity(0.7))
                    .frame(width: 1, height: 16)
                    .padding(.horizontal, 2)
            }

            // Active terminal session tabs
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 5) {
                    ForEach(workspace.tabs) { tab in
                        if let controller = workspace.paneControllers[tab.activePaneId] {
                            TerminalTabChipView(
                                tab: tab,
                                controller: controller,
                                isSelected: workspace.destination == .terminal(tabId: tab.id),
                                palette: palette,
                                onSelect: {
                                    workspace.destination = .terminal(tabId: tab.id)
                                    controller.requestFocus()
                                },
                                onClose: {
                                    workspace.closeTab(id: tab.id)
                                }
                            )
                        }
                    }
                }
            }
            .frame(maxWidth: 640)
            .fixedSize(horizontal: workspace.tabs.count <= 3, vertical: false)

            // Borderless lightweight + New Local Shell / Quick Connect button
            Menu {
                Button {
                    workspace.openLocalShell()
                } label: {
                    Label("新建本地终端", systemImage: "terminal")
                }

                if !workspace.vault.hosts.isEmpty {
                    Divider()
                    ForEach(workspace.vault.hosts.sorted(by: TermFlowCore.Host.displaySort).prefix(10)) { host in
                        Button {
                            workspace.connectToHost(host)
                        } label: {
                            Label("\(host.label) (\(host.hostname))", systemImage: "server.rack")
                        }
                    }
                }
            } label: {
                Image(systemName: "plus")
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(isHoveringPlus ? palette.textPrimary : palette.textSecondary)
                    .frame(width: 28, height: 28)
                    .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .background(
                        (isHoveringPlus ? palette.surfaceBg : Color.clear),
                        in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                    )
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .frame(width: 28, height: 28)
            .onHover { isHoveringPlus = $0 }
            .help("新建本地终端或连接主机")

            // Continuous empty draggable region (>= 96pt guaranteed)
            WindowDragHandleView()
                .frame(minWidth: WindowChromeMetrics.dragRegionMinWidth, maxWidth: .infinity, maxHeight: .infinity)
                .accessibilityIdentifier(TermFlowAccessibilityID.dragRegion)

            // Right utility controls: Command Palette (Cmd+K) & Snippets Drawer
            Button {
                workspace.isCommandPalettePresented = true
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 11.5, weight: .medium))
                    Text("⌘K")
                        .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                }
                .foregroundStyle(isHoveringPalette ? palette.textPrimary : palette.textSecondary)
                .padding(.horizontal, 9)
                .frame(height: 28)
                .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                .background(
                    (isHoveringPalette ? palette.surfaceBg : palette.surfaceBg.opacity(palette.isDark ? 0.45 : 0.65)),
                    in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                )
            }
            .buttonStyle(.termFlowFlat)
            .onHover { isHoveringPalette = $0 }
            .help("命令面板 (⌘K)")

            Button {
                workspace.isSnippetsDrawerOpen.toggle()
            } label: {
                Image(systemName: "sidebar.right")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(
                        workspace.isSnippetsDrawerOpen
                            ? palette.accent
                            : (isHoveringDrawer ? palette.textPrimary : palette.textSecondary)
                    )
                    .frame(width: 28, height: 28)
                    .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .background(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(
                                workspace.isSnippetsDrawerOpen
                                    ? palette.accentSoft
                                    : (isHoveringDrawer ? palette.surfaceBg : Color.clear)
                            )
                    )
            }
            .buttonStyle(.termFlowFlat)
            .onHover { isHoveringDrawer = $0 }
            .help("切换代码片段抽屉 (⇧⌘S)")

            let isSettingsActive = workspace.destination == .vaults && workspace.selectedVaultSection == .settings
            Button {
                if isSettingsActive {
                    workspace.selectedVaultSection = .hosts
                } else {
                    workspace.destination = .vaults
                    workspace.selectedVaultSection = .settings
                }
            } label: {
                Image(systemName: "gearshape")
                    .font(.system(size: 13.5, weight: .medium))
                    .foregroundStyle(
                        isSettingsActive
                            ? palette.accent
                            : (isHoveringSettings ? palette.textPrimary : palette.textSecondary)
                    )
                    .frame(width: 28, height: 28)
                    .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .background(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(
                                isSettingsActive
                                    ? palette.accentSoft
                                    : (isHoveringSettings ? palette.surfaceBg : Color.clear)
                            )
                    )
            }
            .buttonStyle(.termFlowFlat)
            .onHover { isHoveringSettings = $0 }
            .help("设置 (⌘,)")
            .padding(.trailing, 10)
        }
        .frame(height: WindowChromeMetrics.titlebarHeight)
        .background(palette.chromeBar)
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(palette.border)
                .frame(height: 1)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(TermFlowAccessibilityID.tabbar)
    }
}

/// Dedicated observed chip view aligned with Termius's restrained neutral dark gray-blue tab pill:
/// left close `×`, left-aligned clean title, right understated terminal icon.
private struct TerminalTabChipView: View {
    let tab: TerminalTab
    @ObservedObject var controller: TerminalPaneController
    let isSelected: Bool
    let palette: AppChromePalette
    let onSelect: () -> Void
    let onClose: () -> Void

    @State private var isHovered: Bool = false
    @State private var isCloseHovered: Bool = false

    private var iconTint: Color {
        switch controller.sessionStatus {
        case .connected:
            return palette.textSecondary
        case .connecting:
            return palette.warning
        case .disconnected, .failed:
            return palette.danger
        }
    }

    private var chipBackground: Color {
        if isSelected {
            if palette.isDark {
                return palette.theme.id == "termflow-midnight"
                    ? Color(hex: "#34384B")
                    : palette.surfaceHover
            }
            return palette.surfaceBg
        }
        if isHovered {
            return palette.surfaceBg
        }
        return palette.surfaceBg.opacity(palette.isDark ? 0.45 : 0.65)
    }

    private var chipBorder: Color {
        if isSelected {
            return palette.isDark ? Color.white.opacity(0.08) : palette.border
        }
        return Color.clear
    }

    private var titleForeground: Color {
        (isSelected || isHovered) ? palette.textPrimary : palette.textSecondary
    }

    var body: some View {
        HStack(spacing: 8) {
            Button(action: onClose) {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(isCloseHovered ? palette.textPrimary : palette.textSecondary)
                    .frame(width: 18, height: 18)
                    .background(
                        Circle().fill(
                            isCloseHovered
                                ? (palette.isDark ? Color.white.opacity(0.10) : palette.surfaceHover)
                                : Color.clear
                        )
                    )
            }
            .buttonStyle(.termFlowFlat)
            .onHover { isCloseHovered = $0 }

            Button(action: onSelect) {
                HStack(spacing: 8) {
                    Text(verbatim: tab.title)
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(titleForeground)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Spacer(minLength: 0)
                    if controller.sessionStatus == .connecting {
                        ConnectingPulseTerminalIcon(tint: iconTint)
                            .frame(width: 18, height: 18)
                    } else {
                        Image(systemName: "terminal")
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(iconTint)
                            .frame(width: 18, height: 18)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .contentShape(Rectangle())
            }
            .buttonStyle(.termFlowFlat)
        }
        .padding(.horizontal, 8)
        .frame(minWidth: 136, idealWidth: 168, maxWidth: 210)
        .frame(height: 28)
        .contentShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
        .background(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .fill(chipBackground)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .strokeBorder(chipBorder, lineWidth: 1)
        )
        .onHover { isHovered = $0 }
    }
}

/// Core Animation layer-driven pulsing terminal icon used exclusively while a tab
/// is `.connecting`. Offloads opacity pulsing to the WindowServer render server
/// (zero per-frame `NSHostingView` layout/display-list updates) and deterministically
/// tears down the animation when the tab leaves `.connecting`, avoiding SwiftUI
/// `.repeatForever` `AnimatableAttribute` leaks that keep burning idle CPU.
internal struct ConnectingPulseTerminalIcon: NSViewRepresentable {
    let tint: Color

    func makeNSView(context: Context) -> ConnectingPulseIconNSView {
        let view = ConnectingPulseIconNSView()
        view.update(tint: NSColor(tint))
        return view
    }

    func updateNSView(_ nsView: ConnectingPulseIconNSView, context: Context) {
        nsView.update(tint: NSColor(tint))
    }

    static func dismantleNSView(_ nsView: ConnectingPulseIconNSView, coordinator: ()) {
        nsView.stopPulseAnimation()
    }
}

internal final class ConnectingPulseIconNSView: NSView {
    static let pulseAnimationKey = "termflow.connectingPulse"

    private let imageView: NSImageView = {
        let iv = NSImageView()
        iv.isEditable = false
        iv.imageScaling = .scaleNone
        iv.imageAlignment = .alignCenter
        let config = NSImage.SymbolConfiguration(pointSize: 11.5, weight: .medium)
        iv.image = NSImage(systemSymbolName: "terminal", accessibilityDescription: nil)?
            .withSymbolConfiguration(config)
        iv.translatesAutoresizingMaskIntoConstraints = false
        return iv
    }()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        addSubview(imageView)
        NSLayoutConstraint.activate([
            imageView.centerXAnchor.constraint(equalTo: centerXAnchor),
            imageView.centerYAnchor.constraint(equalTo: centerYAnchor),
            imageView.widthAnchor.constraint(equalTo: widthAnchor),
            imageView.heightAnchor.constraint(equalTo: heightAnchor)
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var intrinsicContentSize: NSSize {
        NSSize(width: 18, height: 18)
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        nil
    }

    func update(tint: NSColor) {
        imageView.contentTintColor = tint
        if window != nil {
            startPulseAnimationIfNeeded()
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil {
            startPulseAnimationIfNeeded()
        } else {
            stopPulseAnimation()
        }
    }

    func startPulseAnimationIfNeeded() {
        wantsLayer = true
        guard let layer else { return }
        if layer.animation(forKey: Self.pulseAnimationKey) != nil {
            return
        }
        let pulse = CABasicAnimation(keyPath: "opacity")
        pulse.fromValue = 1.0
        pulse.toValue = 0.38
        pulse.duration = 0.75
        pulse.autoreverses = true
        pulse.repeatCount = .infinity
        pulse.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        pulse.isRemovedOnCompletion = false
        layer.add(pulse, forKey: Self.pulseAnimationKey)
    }

    func stopPulseAnimation() {
        layer?.removeAnimation(forKey: Self.pulseAnimationKey)
        layer?.opacity = 1.0
    }
}
