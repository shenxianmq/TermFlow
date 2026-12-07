import SwiftUI
import TermFlowCore

// MARK: - Cursor-Anchored Inline Snippet Popover

public struct InlineSnippetPopoverView: View {
    @ObservedObject public var overlay: InlineSnippetOverlayState
    public let enterBehavior: SnippetEnterBehavior
    public let palette: AppChromePalette
    public let onSelect: (Int, Bool) -> Void
    public let onHover: (Int) -> Void

    @State private var hoveredIndex: Int?

    public static let popoverWidth: CGFloat = 328
    public static let rowHeight: CGFloat = 28
    public static let footerHeight: CGFloat = 0
    public static let maxVisibleRows: Int = 7
    public static let verticalPadding: CGFloat = 10

    public init(
        overlay: InlineSnippetOverlayState,
        enterBehavior: SnippetEnterBehavior,
        palette: AppChromePalette,
        onSelect: @escaping (Int, Bool) -> Void,
        onHover: @escaping (Int) -> Void = { _ in }
    ) {
        self.overlay = overlay
        self.enterBehavior = enterBehavior
        self.palette = palette
        self.onSelect = onSelect
        self.onHover = onHover
    }

    public var estimatedHeight: CGFloat {
        let count = overlay.completions.count
        guard count > 0 else { return 0 }
        let visibleCount = min(count, Self.maxVisibleRows)
        let rowSpacing = CGFloat(max(0, visibleCount - 1))
        return CGFloat(visibleCount) * Self.rowHeight + rowSpacing + Self.verticalPadding
    }

    public var body: some View {
        let items = overlay.completions
        let selectedIndex = overlay.selectedMatchIndex
        let hasExplicitSelection = overlay.hasExplicitSelection

        Group {
            if items.count > Self.maxVisibleRows {
                ScrollViewReader { proxy in
                    ScrollView(.vertical, showsIndicators: false) {
                        rowsContent(items: items, selectedIndex: selectedIndex, hasExplicitSelection: hasExplicitSelection)
                    }
                    .frame(height: max(0, estimatedHeight - Self.verticalPadding))
                    .onChange(of: overlay.selectedMatchIndex) { _, newIdx in
                        if overlay.hasExplicitSelection, newIdx >= 0, newIdx < items.count {
                            proxy.scrollTo(items[newIdx].id, anchor: .center)
                        }
                    }
                }
            } else {
                rowsContent(items: items, selectedIndex: selectedIndex, hasExplicitSelection: hasExplicitSelection)
            }
        }
        .padding(5)
        .frame(width: Self.popoverWidth)
        .background(palette.popoverBg)
        .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .strokeBorder(palette.borderStrong, lineWidth: 1)
        )
        .shadow(color: Color.black.opacity(palette.isDark ? 0.45 : 0.14), radius: 16, x: 0, y: 6)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(TermFlowAccessibilityID.snippetPopover)
    }

    @ViewBuilder
    private func rowsContent(
        items: [TerminalCompletionItem],
        selectedIndex: Int,
        hasExplicitSelection: Bool
    ) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                let isSelected = hasExplicitSelection && index == selectedIndex
                let isHovered = !isSelected && hoveredIndex == index
                Button {
                    onSelect(index, false)
                } label: {
                    HStack(spacing: 8) {
                        iconView(for: item.kind)
                            .frame(width: 15, height: 15, alignment: .center)

                        let isNamedSnippet: Bool = {
                            if case .snippet(let snippet) = item.kind {
                                return !snippet.label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                            }
                            return false
                        }()
                        let fontDesign: Font.Design = isNamedSnippet ? .default : .monospaced

                        Text(highlightedText(item.displayText, ranges: item.matchRanges, design: fontDesign))
                            .font(.system(size: 12.5, weight: .regular, design: fontDesign))
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .frame(maxWidth: .infinity, alignment: .leading)

                        if case .snippet = item.kind {
                            EmptyView()
                        } else if let secondary = item.secondaryText, !secondary.isEmpty {
                            Text(verbatim: secondary)
                                .font(.system(size: 10.5, weight: .regular))
                                .foregroundStyle(palette.textTertiary)
                                .lineLimit(1)
                                .truncationMode(.tail)
                                .frame(maxWidth: 96, alignment: .trailing)
                        }
                    }
                    .padding(.horizontal, 8)
                    .frame(height: Self.rowHeight)
                    .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                    .background(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(
                                isSelected
                                    ? palette.surfaceHover
                                    : (isHovered ? palette.surfaceHover.opacity(0.55) : Color.clear)
                            )
                    )
                }
                .id(item.id)
                .buttonStyle(.termFlowFlat)
                .onHover { hovering in
                    if hovering {
                        hoveredIndex = index
                        onHover(index)
                    } else if hoveredIndex == index {
                        hoveredIndex = nil
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func iconView(for kind: TerminalCompletionKind) -> some View {
        switch kind {
        case .directory:
            Image(systemName: "folder")
                .font(.system(size: 12, weight: .regular))
                .foregroundStyle(palette.textSecondary)
        case .file:
            Image(systemName: "doc")
                .font(.system(size: 11.5, weight: .regular))
                .foregroundStyle(palette.textSecondary)
        case .history:
            Image(systemName: "clock")
                .font(.system(size: 11.5, weight: .regular))
                .foregroundStyle(palette.textSecondary)
        case .snippet:
            Image(systemName: "curlybraces")
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(palette.textSecondary)
        }
    }

    private func highlightedText(
        _ source: String,
        ranges: [MatchRange],
        design: Font.Design = .monospaced
    ) -> AttributedString {
        var attributed = AttributedString(source)
        attributed.foregroundColor = palette.textPrimary.opacity(palette.isDark ? 0.88 : 0.92)

        let highlightBg = palette.isDark
            ? Color.white.opacity(0.14)
            : Color.black.opacity(0.08)

        let utf16View = source.utf16
        for range in ranges {
            guard range.start >= 0,
                  range.length > 0,
                  range.start + range.length <= utf16View.count else { continue }
            let startUTF16 = utf16View.index(utf16View.startIndex, offsetBy: range.start)
            let endUTF16 = utf16View.index(startUTF16, offsetBy: range.length)
            if let strStart = String.Index(startUTF16, within: source),
               let strEnd = String.Index(endUTF16, within: source),
               let attrStart = AttributedString.Index(strStart, within: attributed),
               let attrEnd = AttributedString.Index(strEnd, within: attributed) {
                attributed[attrStart..<attrEnd].backgroundColor = highlightBg
                attributed[attrStart..<attrEnd].foregroundColor = palette.textPrimary
                attributed[attrStart..<attrEnd].font = .system(size: 12.5, weight: .medium, design: design)
            }
        }
        return attributed
    }
}

// MARK: - Inline Variable Expansion Prompt

public struct InlineVariablePromptView: View {
    public let prompt: PendingSnippetVariables
    public let palette: AppChromePalette
    public let maxWidth: CGFloat
    public let maxHeight: CGFloat?
    public let onValueChange: (String, String) -> Void
    public let onSubmit: (Bool) -> Void
    public let onCancel: () -> Void

    public init(
        prompt: PendingSnippetVariables,
        palette: AppChromePalette,
        maxWidth: CGFloat = 480,
        maxHeight: CGFloat? = nil,
        onValueChange: @escaping (String, String) -> Void,
        onSubmit: @escaping (Bool) -> Void,
        onCancel: @escaping () -> Void
    ) {
        self.prompt = prompt
        self.palette = palette
        self.maxWidth = maxWidth
        self.maxHeight = maxHeight
        self.onValueChange = onValueChange
        self.onSubmit = onSubmit
        self.onCancel = onCancel
    }

    private var resolvedWidth: CGFloat {
        min(480, max(280, maxWidth))
    }

    private var variableFieldsCard: some View {
        TermFlowSectionCard(palette: palette, padding: 12) {
            VStack(spacing: 10) {
                ForEach(prompt.variables, id: \.name) { variable in
                    HStack(spacing: 10) {
                        Text("{{\(variable.name)}}")
                            .font(.system(size: 12, weight: .medium, design: .monospaced))
                            .foregroundStyle(palette.accent)
                            .frame(width: min(118, resolvedWidth * 0.28), alignment: .trailing)
                            .lineLimit(1)
                            .truncationMode(.tail)

                        TermFlowTextField(
                            variable.defaultValue ?? "输入 \(variable.name)",
                            text: Binding(
                                get: { prompt.values[variable.name] ?? "" },
                                set: { onValueChange(variable.name, $0) }
                            ),
                            palette: palette,
                            isMonospaced: true,
                            onSubmit: { onSubmit(prompt.shouldExecute) }
                        )
                    }
                }
            }
        }
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "curlybraces")
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(palette.accent)
                Text("填写变量参数 — \(prompt.snippet.label)")
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(palette.textPrimary)
                    .lineLimit(1)
                Spacer()
                TermFlowIconButton(icon: "xmark", size: 24, iconSize: 10.5, palette: palette, action: onCancel)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .background(palette.chromeBar)

            Rectangle().fill(palette.border).frame(height: 1)

            VStack(alignment: .leading, spacing: 12) {
                ViewThatFits(in: .vertical) {
                    variableFieldsCard
                    ScrollView(.vertical) {
                        variableFieldsCard
                    }
                }

                HStack(spacing: 8) {
                    Text("$")
                        .font(.system(size: 11.5, weight: .bold, design: .monospaced))
                        .foregroundStyle(palette.connectedAccent)
                    Text(prompt.expandedCommand)
                        .font(.system(size: 12, design: .monospaced))
                        .foregroundStyle(palette.textSecondary)
                        .lineLimit(2)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(palette.inputBg, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(palette.border, lineWidth: 1)
                )
            }
            .padding(16)

            Rectangle().fill(palette.border).frame(height: 1)

            HStack(spacing: 8) {
                Spacer()
                TermFlowSecondaryButton("取消", palette: palette, action: onCancel)
                TermFlowSecondaryButton("仅填入", palette: palette) {
                    onSubmit(false)
                }
                TermFlowPrimaryButton(
                    "执行 ↵",
                    tint: palette.connectedAccent,
                    hoverTint: palette.connectedAccentBright,
                    palette: palette
                ) {
                    onSubmit(true)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .background(palette.chromeBar)
        }
        .frame(width: resolvedWidth)
        .frame(maxHeight: maxHeight)
        .background(palette.canvasBg)
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(palette.borderStrong, lineWidth: 1)
        )
        .shadow(color: Color.black.opacity(palette.isDark ? 0.55 : 0.18), radius: 24, x: 0, y: 12)
        .preferredColorScheme(palette.isDark ? .dark : .light)
        .onExitCommand(perform: onCancel)
    }
}

// MARK: - Terminal Search Bar (Cmd+F)

public struct TerminalSearchBarView: View {
    @ObservedObject public var controller: TerminalPaneController
    public let palette: AppChromePalette

    public var body: some View {
        HStack(spacing: 6) {
            TermFlowTextField(
                "终端搜索…",
                text: $controller.searchQuery,
                palette: palette,
                isMonospaced: true,
                leadingIcon: "magnifyingglass",
                onSubmit: { controller.findNext() }
            )
            .frame(width: 220)

            if let found = controller.searchMatchFound {
                TermFlowBadge(
                    found ? "已匹配" : "无匹配",
                    tint: found ? palette.connectedAccent : palette.danger
                )
            }

            TermFlowIconButton(
                icon: "chevron.up",
                size: 26,
                iconSize: 11,
                cornerRadius: 7,
                palette: palette,
                help: "上一个匹配"
            ) {
                controller.findPrevious()
            }

            TermFlowIconButton(
                icon: "chevron.down",
                size: 26,
                iconSize: 11,
                cornerRadius: 7,
                palette: palette,
                help: "下一个匹配"
            ) {
                controller.findNext()
            }

            TermFlowIconButton(
                icon: "xmark",
                size: 26,
                iconSize: 10.5,
                cornerRadius: 7,
                palette: palette,
                help: "关闭搜索 (Esc)"
            ) {
                controller.closeSearchBar()
            }
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 7)
        .background(palette.popoverBg, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(palette.borderStrong, lineWidth: 1)
        )
        .shadow(color: Color.black.opacity(palette.isDark ? 0.42 : 0.14), radius: 14, x: 0, y: 6)
    }
}
