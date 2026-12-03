import SwiftUI
import TermFlowCore

public struct CommandPaletteView: View {
    @ObservedObject public var workspace: AppWorkspaceViewModel
    public let palette: AppChromePalette

    @State private var query: String = ""
    @State private var selectedIndex: Int = 0
    @State private var cachedResults: [CommandPaletteItem] = []
    @FocusState private var isSearchFocused: Bool

    public var body: some View {
        let results = cachedResults

        ZStack(alignment: .top) {
            Color.black.opacity(palette.isDark ? 0.54 : 0.30)
                .ignoresSafeArea()
                .onTapGesture {
                    workspace.isCommandPalettePresented = false
                }

            VStack(spacing: 0) {
                // Deep navy search header
                HStack(spacing: 11) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 14.5, weight: .semibold))
                        .foregroundStyle(palette.accent)

                    TextField("输入主机名、代码片段或操作…", text: $query)
                        .textFieldStyle(.plain)
                        .focusEffectDisabled()
                        .focused($isSearchFocused)
                        .font(.system(size: 14.5))
                        .foregroundStyle(palette.textPrimary)
                        .onSubmit {
                            executeSelected()
                        }

                    if !query.isEmpty {
                        TermFlowIconButton(
                            icon: "xmark.circle.fill",
                            size: 22,
                            iconSize: 12,
                            cornerRadius: 6,
                            foreground: palette.textTertiary,
                            hoverForeground: palette.textSecondary,
                            hoverBackground: Color.clear,
                            palette: palette
                        ) {
                            query = ""
                        }
                    }

                    Text("ESC")
                        .font(.system(size: 10, weight: .semibold, design: .monospaced))
                        .foregroundStyle(palette.textSecondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 3)
                        .background(palette.surfaceBg, in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 5, style: .continuous)
                                .strokeBorder(palette.border, lineWidth: 1)
                        )
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 14)
                .background(palette.chromeBar)

                Rectangle().fill(palette.border).frame(height: 1)

                if results.isEmpty {
                    VStack(spacing: 8) {
                        Image(systemName: "magnifyingglass")
                            .font(.system(size: 20, weight: .medium))
                            .foregroundStyle(palette.textTertiary)
                        Text("未找到匹配的主机、代码片段或操作")
                            .font(.system(size: 13))
                            .foregroundStyle(palette.textSecondary)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 32)
                } else {
                    ScrollView {
                        LazyVStack(spacing: 3) {
                            ForEach(Array(results.enumerated()), id: \.element.id) { index, item in
                                let isSelected = index == selectedIndex
                                Button {
                                    workspace.executeCommandPaletteItem(item)
                                } label: {
                                    HStack(spacing: 11) {
                                        itemLeadingBadge(for: item, isSelected: isSelected)

                                        VStack(alignment: .leading, spacing: 2) {
                                            Text(item.title)
                                                .font(
                                                    .system(
                                                        size: 13,
                                                        weight: isSelected ? .semibold : .medium,
                                                        design: item.category == "代码片段" ? .monospaced : .default
                                                    )
                                                )
                                                .foregroundStyle(palette.textPrimary)
                                                .lineLimit(1)
                                            Text(item.subtitle)
                                                .font(.system(size: 11.5, design: item.category == "主机" || item.category == "SFTP" ? .monospaced : .default))
                                                .foregroundStyle(palette.textSecondary)
                                                .lineLimit(1)
                                        }

                                        Spacer(minLength: 8)

                                        if isSelected {
                                            let hint = actionHint(for: item)
                                            Text(hint.label)
                                                .font(.system(size: 11, weight: .semibold, design: .monospaced))
                                                .foregroundStyle(hint.foreground)
                                                .padding(.horizontal, 8)
                                                .padding(.vertical, 3.5)
                                                .background(
                                                    hint.background,
                                                    in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                                                )
                                        } else {
                                            TermFlowBadge(item.category, tint: palette.textSecondary)
                                        }
                                    }
                                    .padding(.horizontal, 11)
                                    .padding(.vertical, 8)
                                    .contentShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
                                    .background(
                                        RoundedRectangle(cornerRadius: 9, style: .continuous)
                                            .fill(isSelected ? palette.surfaceHover : Color.clear)
                                    )
                                }
                                .buttonStyle(.termFlowFlat)
                                .onHover { hovering in
                                    if hovering { selectedIndex = index }
                                }
                            }
                        }
                        .padding(8)
                    }
                    .frame(maxHeight: 390)
                }

                Rectangle().fill(palette.border).frame(height: 1)

                HStack(spacing: 14) {
                    footerKeyHint(keys: "↑↓", label: "切换")
                    footerKeyHint(keys: "↵", label: "执行")
                    footerKeyHint(keys: "ESC", label: "关闭")
                    Spacer(minLength: 0)
                    Text("\(results.count) 项结果")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(palette.textTertiary)
                }
                .padding(.horizontal, 14)
                .frame(height: 30)
                .background(palette.chromeBar)
            }
            .frame(width: 580)
            .background(palette.canvasBg)
            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(palette.borderStrong, lineWidth: 1)
            )
            .shadow(color: Color.black.opacity(palette.isDark ? 0.56 : 0.18), radius: 30, x: 0, y: 16)
            .padding(.top, 76)
            .accessibilityIdentifier(TermFlowAccessibilityID.commandPalette)
        }
        .onAppear {
            selectedIndex = 0
            cachedResults = Array(workspace.searchCommandPalette(query: query).prefix(12))
            isSearchFocused = true
        }
        .onChange(of: query) { _, newValue in
            selectedIndex = 0
            cachedResults = Array(workspace.searchCommandPalette(query: newValue).prefix(12))
        }
        .onKeyPress(.upArrow) {
            if !cachedResults.isEmpty {
                selectedIndex = (selectedIndex - 1 + cachedResults.count) % cachedResults.count
            }
            return .handled
        }
        .onKeyPress(.downArrow) {
            if !cachedResults.isEmpty {
                selectedIndex = (selectedIndex + 1) % cachedResults.count
            }
            return .handled
        }
        .onKeyPress(.escape) {
            workspace.isCommandPalettePresented = false
            return .handled
        }
    }

    @ViewBuilder
    private func itemLeadingBadge(for item: CommandPaletteItem, isSelected: Bool) -> some View {
        switch item.kind {
        case .connectHost(let host), .openSFTP(let host):
            TermiusHostBadgeView(host: host, size: 30, cornerRadius: 8)
        default:
            ZStack {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(isSelected ? palette.accentSoft : palette.surfaceBg)
                    .frame(width: 30, height: 30)
                Image(systemName: item.icon)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(isSelected ? palette.accent : palette.textSecondary)
            }
        }
    }

    private func actionHint(for item: CommandPaletteItem) -> (label: String, foreground: Color, background: Color) {
        switch item.kind {
        case .connectHost:
            return ("↵ 连接", palette.connectedAccentBright, palette.connectedSoft)
        case .runSnippet:
            return ("↵ 运行", palette.connectedAccentBright, palette.connectedSoft)
        case .openSFTP:
            return ("↵ 打开 SFTP", palette.accent, palette.accentSoft)
        case .newLocalShell:
            return ("↵ 打开", palette.connectedAccentBright, palette.connectedSoft)
        case .togglePortForward:
            return ("↵ 切换", palette.accent, palette.accentSoft)
        case .navigate:
            return ("↵ 前往", palette.accent, palette.accentSoft)
        }
    }

    private func footerKeyHint(keys: String, label: String) -> some View {
        HStack(spacing: 4) {
            Text(keys)
                .font(.system(size: 10, weight: .semibold, design: .monospaced))
                .foregroundStyle(palette.textSecondary)
                .padding(.horizontal, 5)
                .padding(.vertical, 1.5)
                .background(palette.surfaceBg, in: RoundedRectangle(cornerRadius: 4, style: .continuous))
            Text(label)
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(palette.textTertiary)
        }
    }

    private func executeSelected() {
        guard !cachedResults.isEmpty else { return }
        let idx = min(selectedIndex, cachedResults.count - 1)
        workspace.executeCommandPaletteItem(cachedResults[idx])
    }
}
