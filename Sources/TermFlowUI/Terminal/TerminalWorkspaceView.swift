import SwiftUI
import AppKit
import TermFlowCore

public struct TerminalWorkspaceView: View {
    public let tab: TerminalTab
    @ObservedObject public var workspace: AppWorkspaceViewModel
    public let palette: AppChromePalette
    public let isTabVisible: Bool

    @State private var isHoveringSFTP: Bool = false
    @State private var isHoveringSnippets: Bool = false

    public init(
        tab: TerminalTab,
        workspace: AppWorkspaceViewModel,
        palette: AppChromePalette,
        isTabVisible: Bool = true
    ) {
        self.tab = tab
        self.workspace = workspace
        self.palette = palette
        self.isTabVisible = isTabVisible
    }

    public var body: some View {
        ZStack {
            HStack(spacing: 0) {
                VStack(spacing: 0) {
                    terminalSubToolbar
                    Rectangle().fill(palette.border).frame(height: 1)
                    ZStack(alignment: .topTrailing) {
                        SplitNodeContainerView(
                            tabId: tab.id,
                            node: tab.rootNode,
                            activePaneId: tab.activePaneId,
                            isMultiPane: tab.rootNode.allPaneIds.count > 1,
                            isTabVisible: isTabVisible,
                            workspace: workspace,
                            palette: palette
                        )

                        if isTabVisible && workspace.isSnippetPickerOpen {
                            Color.clear
                                .contentShape(Rectangle())
                                .onTapGesture {
                                    closeSnippetPicker()
                                }
                                .zIndex(39)

                            TerminalSnippetPickerPopoverView(
                                workspace: workspace,
                                context: activeSnippetContext,
                                targetDisplayName: activeHost?.label ?? "本地终端",
                                palette: palette,
                                onSelectSnippet: { snippet, execute in
                                    workspace.isSnippetPickerOpen = false
                                    workspace.runSnippetInActiveTerminal(snippet, execute: execute)
                                    DispatchQueue.main.async {
                                        if workspace.activePaneController?.pendingVariablePrompt == nil {
                                            workspace.activePaneController?.requestFocus()
                                        }
                                    }
                                },
                                onClose: {
                                    closeSnippetPicker()
                                }
                            )
                            .background(ArrowCursorOverlay())
                            .padding(.top, 8)
                            .padding(.trailing, 12)
                            .zIndex(40)
                        }
                    }
                    .onChange(of: isTabVisible) { _, visible in
                        if !visible && workspace.isSnippetPickerOpen {
                            workspace.isSnippetPickerOpen = false
                        }
                    }
                    .onChange(of: workspace.isCommandPalettePresented) { _, presented in
                        if presented && workspace.isSnippetPickerOpen {
                            workspace.isSnippetPickerOpen = false
                        }
                    }
                }

                if workspace.isSnippetsDrawerOpen {
                    Rectangle().fill(palette.border).frame(width: 1)
                    SnippetsInspectorDrawerView(
                        workspace: workspace,
                        activeHost: activeHost,
                        activeContext: activeSnippetContext,
                        palette: palette
                    )
                    .frame(width: 300)
                }
            }
            .background(Color(hex: workspace.activeTheme.backgroundHex))

            if isTabVisible {
                ForEach(tab.rootNode.allPaneIds, id: \.self) { paneId in
                    if let controller = workspace.paneControllers[paneId] {
                        TerminalVariablePromptOverlayHostView(
                            controller: controller,
                            workspace: workspace,
                            palette: palette
                        )
                        .zIndex(50)
                    }
                }
            }
        }
    }

    private var activePaneHostId: UUID? {
        workspace.paneControllers[tab.activePaneId]?.hostId ?? tab.hostId
    }

    private var activeHost: TermFlowCore.Host? {
        guard let hostId = activePaneHostId else { return nil }
        return workspace.vault.hosts.first(where: { $0.id == hostId })
    }

    private var activeSnippetContext: SnippetTargetContext {
        workspace.snippetContext(for: activePaneHostId)
    }

    private func closeSnippetPicker() {
        workspace.isSnippetPickerOpen = false
        DispatchQueue.main.async {
            workspace.activePaneController?.requestFocus()
        }
    }

    private var terminalSubToolbar: some View {
        HStack(spacing: 8) {
            Spacer(minLength: 8)

            if let host = activeHost {
                Button {
                    workspace.openSFTP(for: host)
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "folder.fill")
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(isHoveringSFTP ? palette.accent : palette.textSecondary)
                        Text("打开 SFTP")
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(isHoveringSFTP ? palette.textPrimary : palette.textSecondary)
                    }
                    .padding(.horizontal, 9)
                    .frame(height: 24)
                    .contentShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                    .background(
                        (isHoveringSFTP ? palette.surfaceHover : palette.surfaceBg.opacity(palette.isDark ? 0.65 : 0.85)),
                        in: RoundedRectangle(cornerRadius: 7, style: .continuous)
                    )
                }
                .buttonStyle(.termFlowFlat)
                .onHover { isHoveringSFTP = $0 }
                .help("在双栏 SFTP 中打开此主机")
            }

            let isSnippetPickerActive = isTabVisible && workspace.isSnippetPickerOpen
            Button {
                if workspace.isSnippetPickerOpen {
                    closeSnippetPicker()
                } else {
                    workspace.activePaneController?.hidePopover()
                    workspace.isSnippetPickerOpen = true
                }
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "curlybraces")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(
                            isSnippetPickerActive || isHoveringSnippets
                                ? palette.accent
                                : palette.textSecondary
                        )
                    Text("代码片段")
                        .font(.system(size: 11.5, weight: isSnippetPickerActive ? .semibold : .medium))
                        .foregroundStyle(
                            isSnippetPickerActive
                                ? palette.accent
                                : (isHoveringSnippets ? palette.textPrimary : palette.textSecondary)
                        )
                }
                .padding(.horizontal, 9)
                .frame(height: 24)
                .contentShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                .background(
                    (isSnippetPickerActive
                        ? palette.accentSoft
                        : (isHoveringSnippets ? palette.surfaceHover : palette.surfaceBg.opacity(palette.isDark ? 0.65 : 0.85))),
                    in: RoundedRectangle(cornerRadius: 7, style: .continuous)
                )
            }
            .buttonStyle(.termFlowFlat)
            .onHover { isHoveringSnippets = $0 }
            .help("选择代码片段并直接上屏")

            TermFlowIconButton(
                icon: "rectangle.split.2x1",
                size: 26,
                iconSize: 11.5,
                cornerRadius: 7,
                palette: palette,
                help: "水平分屏 (⌘D)"
            ) {
                workspace.splitActivePane(axis: .horizontal)
            }

            TermFlowIconButton(
                icon: "rectangle.split.1x2",
                size: 26,
                iconSize: 11.5,
                cornerRadius: 7,
                palette: palette,
                help: "垂直分屏 (⇧⌘D)"
            ) {
                workspace.splitActivePane(axis: .vertical)
            }

            TermFlowIconButton(
                icon: "magnifyingglass",
                size: 26,
                iconSize: 11.5,
                cornerRadius: 7,
                palette: palette,
                help: "终端搜索 (⌘F)"
            ) {
                workspace.toggleFindInActiveTerminal()
            }
        }
        .padding(.horizontal, 12)
        .frame(height: 32)
        .background(palette.chromeBar)
    }
}

// MARK: - Recursive Split Pane Layout

private struct SplitNodeContainerView: View {
    let tabId: UUID
    let node: SplitPaneNode
    let activePaneId: UUID
    let isMultiPane: Bool
    let isTabVisible: Bool
    @ObservedObject var workspace: AppWorkspaceViewModel
    let palette: AppChromePalette

    var body: some View {
        switch node {
        case .leaf(let paneId):
            if let controller = workspace.paneControllers[paneId] {
                TerminalPaneView(
                    tabId: tabId,
                    controller: controller,
                    isActive: paneId == activePaneId,
                    isMultiPane: isMultiPane,
                    isTabVisible: isTabVisible,
                    workspace: workspace,
                    palette: palette
                )
            } else {
                Color(hex: workspace.activeTheme.backgroundHex)
            }

        case .split(let splitId, let axis, let first, let second, let ratio):
            SplitDividerContainerView(
                tabId: tabId,
                splitId: splitId,
                axis: axis,
                first: first,
                second: second,
                ratio: ratio,
                activePaneId: activePaneId,
                isTabVisible: isTabVisible,
                workspace: workspace,
                palette: palette
            )
        }
    }
}

private struct SplitDividerContainerView: View {
    let tabId: UUID
    let splitId: UUID
    let axis: SplitAxis
    let first: SplitPaneNode
    let second: SplitPaneNode
    let ratio: CGFloat
    let activePaneId: UUID
    let isTabVisible: Bool
    @ObservedObject var workspace: AppWorkspaceViewModel
    let palette: AppChromePalette

    @State private var draggingRatio: CGFloat?
    @State private var dragStartRatio: CGFloat?

    var body: some View {
        let effectiveRatio = draggingRatio ?? ratio

        GeometryReader { geo in
            if axis == .horizontal {
                let dividerWidth: CGFloat = 4
                let availableWidth = max(1, geo.size.width - dividerWidth)
                let firstWidth = max(140, min(availableWidth - 140, availableWidth * effectiveRatio))
                HStack(spacing: 0) {
                    SplitNodeContainerView(
                        tabId: tabId,
                        node: first,
                        activePaneId: activePaneId,
                        isMultiPane: true,
                        isTabVisible: isTabVisible,
                        workspace: workspace,
                        palette: palette
                    )
                    .frame(width: firstWidth)

                    Rectangle()
                        .fill(palette.borderStrong)
                        .frame(width: dividerWidth)
                        .contentShape(Rectangle())
                        .gesture(
                            DragGesture(minimumDistance: 2, coordinateSpace: .named(splitId))
                                .onChanged { value in
                                    let base = dragStartRatio ?? ratio
                                    if dragStartRatio == nil {
                                        dragStartRatio = base
                                    }
                                    let proposed = base + (value.translation.width / availableWidth)
                                    draggingRatio = min(max(proposed, 0.2), 0.8)
                                }
                                .onEnded { value in
                                    let base = dragStartRatio ?? ratio
                                    let proposed = base + (value.translation.width / availableWidth)
                                    let finalRatio = min(max(proposed, 0.2), 0.8)
                                    draggingRatio = nil
                                    dragStartRatio = nil
                                    workspace.updateSplitRatio(tabId: tabId, splitId: splitId, ratio: finalRatio)
                                }
                        )

                    SplitNodeContainerView(
                        tabId: tabId,
                        node: second,
                        activePaneId: activePaneId,
                        isMultiPane: true,
                        isTabVisible: isTabVisible,
                        workspace: workspace,
                        palette: palette
                    )
                }
            } else {
                let dividerHeight: CGFloat = 4
                let availableHeight = max(1, geo.size.height - dividerHeight)
                let firstHeight = max(100, min(availableHeight - 100, availableHeight * effectiveRatio))
                VStack(spacing: 0) {
                    SplitNodeContainerView(
                        tabId: tabId,
                        node: first,
                        activePaneId: activePaneId,
                        isMultiPane: true,
                        isTabVisible: isTabVisible,
                        workspace: workspace,
                        palette: palette
                    )
                    .frame(height: firstHeight)

                    Rectangle()
                        .fill(palette.borderStrong)
                        .frame(height: dividerHeight)
                        .contentShape(Rectangle())
                        .gesture(
                            DragGesture(minimumDistance: 2, coordinateSpace: .named(splitId))
                                .onChanged { value in
                                    let base = dragStartRatio ?? ratio
                                    if dragStartRatio == nil {
                                        dragStartRatio = base
                                    }
                                    let proposed = base + (value.translation.height / availableHeight)
                                    draggingRatio = min(max(proposed, 0.2), 0.8)
                                }
                                .onEnded { value in
                                    let base = dragStartRatio ?? ratio
                                    let proposed = base + (value.translation.height / availableHeight)
                                    let finalRatio = min(max(proposed, 0.2), 0.8)
                                    draggingRatio = nil
                                    dragStartRatio = nil
                                    workspace.updateSplitRatio(tabId: tabId, splitId: splitId, ratio: finalRatio)
                                }
                        )

                    SplitNodeContainerView(
                        tabId: tabId,
                        node: second,
                        activePaneId: activePaneId,
                        isMultiPane: true,
                        isTabVisible: isTabVisible,
                        workspace: workspace,
                        palette: palette
                    )
                }
            }
        }
        .coordinateSpace(name: splitId)
    }
}

// MARK: - Single Terminal Pane with Overlays

private struct TerminalPaneView: View {
    let tabId: UUID
    @ObservedObject var controller: TerminalPaneController
    let isActive: Bool
    let isMultiPane: Bool
    let isTabVisible: Bool
    @ObservedObject var workspace: AppWorkspaceViewModel
    let palette: AppChromePalette

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .topLeading) {
                TermFlowTerminalRepresentable(
                    controller: controller,
                    workspace: workspace,
                    theme: workspace.activeTheme,
                    isPaneVisible: isTabVisible
                )
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .background(Color(hex: workspace.activeTheme.backgroundHex))
                .simultaneousGesture(
                    TapGesture().onEnded {
                        workspace.focusPane(tabId: tabId, paneId: controller.id)
                    }
                )

                // Disconnect / Error Banner
                if case .disconnected(let code) = controller.sessionStatus {
                    if let mismatch = controller.hostKeyMismatch {
                        hostKeyMismatchBanner(mismatch)
                            .padding(14)
                    } else {
                        disconnectBanner(
                            title: "连接已断开",
                            detail: code.map { "进程已退出（退出码 \($0)）" } ?? "会话已关闭",
                            isError: false
                        )
                        .padding(14)
                    }
                } else if case .failed(let message) = controller.sessionStatus {
                    disconnectBanner(title: "连接失败", detail: message, isError: true)
                        .padding(14)
                }

                // Multi-pane close pill in top-right
                if isMultiPane {
                    HStack {
                        Spacer()
                        TermFlowIconButton(
                            icon: "xmark",
                            size: 22,
                            iconSize: 9.5,
                            cornerRadius: 11,
                            foreground: palette.textSecondary,
                            hoverForeground: palette.textPrimary,
                            background: palette.surfaceBg.opacity(0.88),
                            hoverBackground: palette.surfaceHover,
                            palette: palette,
                            help: "关闭窗格"
                        ) {
                            workspace.closePane(tabId: tabId, paneId: controller.id)
                        }
                        .background(ArrowCursorOverlay())
                        .padding(8)
                    }
                }

                // Search bar (Cmd+F)
                if controller.isSearchBarVisible {
                    HStack {
                        Spacer()
                        TerminalSearchBarView(controller: controller, palette: palette)
                            .background(ArrowCursorOverlay())
                            .padding(.top, 10)
                            .padding(.trailing, isMultiPane ? 38 : 14)
                    }
                }

                // Cursor-Anchored Inline Snippet Autocomplete Popover (isolated overlay state)
                TerminalInlineSnippetOverlayHostView(
                    overlay: controller.overlayState,
                    controller: controller,
                    workspace: workspace,
                    palette: palette,
                    containerSize: geo.size
                )
                .zIndex(20)
                .onChange(of: isActive) { _, active in
                    if !active {
                        controller.hidePopover()
                    }
                }
                .onChange(of: isTabVisible) { _, visible in
                    if !visible {
                        controller.hidePopover()
                    }
                }
            }
            .sheet(
                isPresented: Binding(
                    get: {
                        isTabVisible
                            && controller.isHostKeyMismatchPromptPresented
                            && controller.hostKeyMismatch != nil
                    },
                    set: { presented in
                        if !presented {
                            controller.isHostKeyMismatchPromptPresented = false
                            controller.hostKeyMismatchErrorText = nil
                        }
                    }
                )
            ) {
                if let mismatch = controller.hostKeyMismatch {
                    SSHHostKeyMismatchSheet(
                        mismatch: mismatch,
                        errorText: controller.hostKeyMismatchErrorText,
                        palette: palette,
                        onCancel: {
                            controller.isHostKeyMismatchPromptPresented = false
                            controller.hostKeyMismatchErrorText = nil
                        },
                        onConfirmReplace: {
                            _ = controller.resolveHostKeyMismatchAndReconnect(
                                using: workspace.services.knownHosts
                            )
                        }
                    )
                    .dismissSheetOnOutsideClick()
                }
            }
        }
    }

    private func hostKeyMismatchBanner(_ mismatch: SSHHostKeyMismatch) -> some View {
        let statusTint = palette.warning
        return HStack(spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(statusTint.opacity(0.16))
                    .frame(width: 30, height: 30)
                Image(systemName: "exclamationmark.shield.fill")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(statusTint)
            }

            VStack(alignment: .leading, spacing: 2) {
                Text("主机指纹已变更")
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(palette.textPrimary)
                Text("\(mismatch.displayHost) 的 SSH 公钥与本机记录不一致，需更新指纹后重连")
                    .font(.system(size: 11.5))
                    .foregroundStyle(palette.textSecondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 10)

            TermFlowSecondaryButton("重新连接", icon: "arrow.clockwise", palette: palette) {
                controller.reconnect()
            }

            TermFlowPrimaryButton(
                "更新指纹并重连",
                icon: "checkmark.shield",
                tint: palette.accent,
                hoverTint: palette.accentHover,
                palette: palette
            ) {
                controller.hostKeyMismatchErrorText = nil
                controller.isHostKeyMismatchPromptPresented = true
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(
            palette.popoverBg.opacity(palette.isDark ? 0.94 : 0.97),
            in: RoundedRectangle(cornerRadius: 11, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .strokeBorder(palette.borderStrong, lineWidth: 1)
        )
        .shadow(color: Color.black.opacity(palette.isDark ? 0.42 : 0.14), radius: 16, x: 0, y: 8)
        .background(ArrowCursorOverlay())
    }

    private func disconnectBanner(title: String, detail: String, isError: Bool) -> some View {
        let statusTint = isError ? palette.danger : palette.warning
        return HStack(spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(statusTint.opacity(0.16))
                    .frame(width: 30, height: 30)
                Image(systemName: isError ? "exclamationmark.triangle.fill" : "wifi.slash")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(statusTint)
            }

            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(palette.textPrimary)
                Text(detail)
                    .font(.system(size: 11.5))
                    .foregroundStyle(palette.textSecondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 10)

            TermFlowPrimaryButton(
                "重新连接",
                icon: "arrow.clockwise",
                tint: palette.connectedAccent,
                hoverTint: palette.connectedAccentBright,
                palette: palette
            ) {
                controller.reconnect()
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(
            palette.popoverBg.opacity(palette.isDark ? 0.94 : 0.97),
            in: RoundedRectangle(cornerRadius: 11, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .strokeBorder(palette.borderStrong, lineWidth: 1)
        )
        .shadow(color: Color.black.opacity(palette.isDark ? 0.42 : 0.14), radius: 16, x: 0, y: 8)
        .background(ArrowCursorOverlay())
    }
}

private struct ArrowCursorOverlay: NSViewRepresentable {
    func makeNSView(context: Context) -> ArrowCursorNSView {
        ArrowCursorNSView()
    }

    func updateNSView(_ nsView: ArrowCursorNSView, context: Context) {
        nsView.window?.invalidateCursorRects(for: nsView)
    }

    final class ArrowCursorNSView: NSView {
        private var cursorTrackingArea: NSTrackingArea?

        override func hitTest(_ point: NSPoint) -> NSView? {
            nil
        }

        override func resetCursorRects() {
            super.resetCursorRects()
            addCursorRect(bounds, cursor: .arrow)
        }

        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            if let existing = cursorTrackingArea {
                removeTrackingArea(existing)
            }
            let area = NSTrackingArea(
                rect: bounds,
                options: [.cursorUpdate, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
                owner: self,
                userInfo: nil
            )
            addTrackingArea(area)
            cursorTrackingArea = area
        }

        override func cursorUpdate(with event: NSEvent) {
            if NSCursor.current != .arrow {
                NSCursor.arrow.set()
            }
        }

        override func mouseEntered(with event: NSEvent) {
            if NSCursor.current != .arrow {
                NSCursor.arrow.set()
            }
        }
    }
}

private struct TerminalVariablePromptOverlayHostView: View {
    @ObservedObject var controller: TerminalPaneController
    let workspace: AppWorkspaceViewModel
    let palette: AppChromePalette

    var body: some View {
        if let prompt = controller.pendingVariablePrompt {
            GeometryReader { geo in
                ZStack {
                    Color.black.opacity(0.36)
                        .contentShape(Rectangle())
                        .background(ArrowCursorOverlay())
                        .onTapGesture {
                            controller.cancelVariablePrompt()
                        }

                    InlineVariablePromptView(
                        prompt: prompt,
                        palette: palette,
                        maxWidth: max(280, geo.size.width - 32),
                        maxHeight: max(220, geo.size.height - 32),
                        onValueChange: { name, value in
                            controller.updateVariablePromptValue(for: name, value: value)
                        },
                        onSubmit: { execute in
                            controller.submitVariablePrompt(executeOverride: execute) { snippetId in
                                workspace.vault.recordSnippetUsage(id: snippetId)
                            }
                        },
                        onCancel: {
                            controller.cancelVariablePrompt()
                        }
                    )
                    .background(ArrowCursorOverlay())
                }
                .frame(width: geo.size.width, height: geo.size.height)
            }
        }
    }
}

private struct TerminalInlineSnippetOverlayHostView: View {
    @ObservedObject var overlay: InlineSnippetOverlayState
    let controller: TerminalPaneController
    let workspace: AppWorkspaceViewModel
    let palette: AppChromePalette
    let containerSize: CGSize

    var body: some View {
        if overlay.isPopoverVisible && !overlay.completions.isEmpty {
            let popover = InlineSnippetPopoverView(
                overlay: overlay,
                enterBehavior: workspace.vault.settings.snippetEnterBehavior,
                palette: palette,
                onSelect: { index, execute in
                    controller.selectMatch(at: index, execute: execute) { snippetId in
                        workspace.vault.recordSnippetUsage(id: snippetId)
                    }
                    controller.requestFocus()
                }
            )
            let pos = computePopoverOrigin(
                cursorAnchor: overlay.cursorAnchorPoint,
                cellHeight: overlay.cursorCellHeight,
                popoverSize: CGSize(
                    width: InlineSnippetPopoverView.popoverWidth,
                    height: popover.estimatedHeight
                ),
                containerSize: containerSize
            )
            popover
                .offset(x: pos.x, y: pos.y)
                .transaction { $0.animation = nil }
        }
    }

    private func computePopoverOrigin(
        cursorAnchor: CGPoint,
        cellHeight: CGFloat,
        popoverSize: CGSize,
        containerSize: CGSize
    ) -> CGPoint {
        let padding: CGFloat = 12
        let adjustedX = cursorAnchor.x + 10
        let adjustedY = cursorAnchor.y + 8

        let maxX = max(padding, containerSize.width - popoverSize.width - padding)
        let x = min(max(padding, adjustedX), maxX)

        let spaceBelow = containerSize.height - (adjustedY + 6)
        let y: CGFloat
        if spaceBelow >= popoverSize.height + padding {
            y = adjustedY + 6
        } else {
            let aboveY = adjustedY - cellHeight - popoverSize.height - 6
            y = max(padding, aboveY)
        }
        return CGPoint(x: x, y: y)
    }
}

// MARK: - Right-Side Collapsible Snippets & Host Inspector Drawer

public struct SnippetsInspectorDrawerView: View {
    @ObservedObject public var workspace: AppWorkspaceViewModel
    public let activeHost: TermFlowCore.Host?
    public let activeContext: SnippetTargetContext
    public let palette: AppChromePalette

    @State private var searchQuery: String = ""
    @State private var selectedCategory: String = SnippetPickerFilter.allCategory
    @State private var selectedSubCategory: SnippetSubCategoryFilter = .all
    @State private var showAllScopes: Bool = false
    @State private var isCreatingSnippet: Bool = false

    public init(
        workspace: AppWorkspaceViewModel,
        activeHost: TermFlowCore.Host?,
        activeContext: SnippetTargetContext? = nil,
        palette: AppChromePalette
    ) {
        self.workspace = workspace
        self.activeHost = activeHost
        self.activeContext = activeContext ?? SnippetTargetContext(host: activeHost)
        self.palette = palette
    }

    private var scopedBaseSnippets: [Snippet] {
        SnippetPickerFilter.scopedSnippets(
            workspace.vault.snippets,
            context: activeContext,
            includeAllScopes: showAllScopes
        )
    }

    private var applicableCount: Int {
        workspace.vault.snippets.filter { $0.scope.isApplicable(to: activeContext) }.count
    }

    private var categoryOptions: [SnippetCategoryOption] {
        SnippetPickerFilter.categories(for: scopedBaseSnippets)
    }

    private var effectiveCategory: String {
        if categoryOptions.contains(where: { $0.name == selectedCategory }) {
            return selectedCategory
        }
        return SnippetPickerFilter.allCategory
    }

    private var subCategoryOptions: [SnippetSubCategoryOption] {
        SnippetPickerFilter.subCategories(for: scopedBaseSnippets, in: effectiveCategory)
    }

    private var effectiveSubCategory: SnippetSubCategoryFilter {
        guard !subCategoryOptions.isEmpty else { return .all }
        if subCategoryOptions.contains(where: { $0.filter == selectedSubCategory }) {
            return selectedSubCategory
        }
        return .all
    }

    private var filteredSnippets: [Snippet] {
        SnippetPickerFilter.filter(
            snippets: workspace.vault.snippets,
            category: effectiveCategory,
            subCategory: effectiveSubCategory,
            query: searchQuery,
            context: activeContext,
            includeAllScopes: showAllScopes
        )
    }

    public var body: some View {
        let allCategories = categoryOptions
        let currentCategory = effectiveCategory
        let subCategories = subCategoryOptions
        let currentSubCategory = effectiveSubCategory
        let snippets = filteredSnippets

        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "curlybraces")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(palette.accent)
                Text("快捷代码片段")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(palette.textPrimary)
                Spacer()
                TermFlowIconButton(
                    icon: "plus",
                    size: 24,
                    iconSize: 11,
                    cornerRadius: 6,
                    palette: palette,
                    help: "为当前终端新建专属代码片段"
                ) {
                    isCreatingSnippet = true
                }
                TermFlowIconButton(
                    icon: "xmark",
                    size: 24,
                    iconSize: 10.5,
                    cornerRadius: 6,
                    palette: palette,
                    help: "关闭抽屉"
                ) {
                    workspace.isSnippetsDrawerOpen = false
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(palette.chromeBar)

            Rectangle().fill(palette.border).frame(height: 1)

            TermFlowTextField(
                "搜索代码片段…",
                text: $searchQuery,
                palette: palette,
                leadingIcon: "magnifyingglass"
            )
            .padding(.horizontal, 12)
            .padding(.top, 10)
            .padding(.bottom, 8)

            // Scope switcher (Current applicable vs All)
            HStack(spacing: 4) {
                drawerScopeButton(title: "当前适用", count: applicableCount, isActive: !showAllScopes) {
                    showAllScopes = false
                }
                drawerScopeButton(title: "全部", count: workspace.vault.snippets.count, isActive: showAllScopes) {
                    showAllScopes = true
                }
            }
            .padding(2)
            .background(palette.inputBg, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
            .padding(.horizontal, 12)
            .padding(.bottom, 8)

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(allCategories) { option in
                        TermFlowPillButton(
                            title: option.name,
                            isActive: currentCategory == option.name,
                            palette: palette
                        ) {
                            if selectedCategory != option.name {
                                selectedCategory = option.name
                                selectedSubCategory = .all
                            }
                        }
                    }
                }
                .padding(.horizontal, 12)
            }
            .padding(.bottom, subCategories.isEmpty ? 10 : 6)

            if !subCategories.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 5) {
                        ForEach(subCategories) { option in
                            drawerSubCategoryPill(
                                option: option,
                                isActive: currentSubCategory == option.filter
                            ) {
                                selectedSubCategory = option.filter
                            }
                        }
                    }
                    .padding(.horizontal, 12)
                }
                .padding(.bottom, 10)
            }

            Rectangle().fill(palette.border).frame(height: 1)

            if snippets.isEmpty {
                VStack(spacing: 10) {
                    Spacer()
                    Image(systemName: "curlybraces")
                        .font(.system(size: 18, weight: .medium))
                        .foregroundStyle(palette.textTertiary)
                    Text(showAllScopes ? "暂无匹配代码片段" : "当前终端暂无适用片段")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(palette.textSecondary)
                    HStack(spacing: 8) {
                        if !showAllScopes && !workspace.vault.snippets.isEmpty {
                            TermFlowSecondaryButton("查看全部", palette: palette) {
                                showAllScopes = true
                            }
                        }
                        TermFlowPrimaryButton("新建专属", icon: "plus", palette: palette) {
                            isCreatingSnippet = true
                        }
                    }
                    Spacer()
                }
                .frame(maxWidth: .infinity)
                .padding(16)
            } else {
                ScrollView {
                    LazyVStack(spacing: 8) {
                        ForEach(snippets) { snippet in
                            let isDedicated = snippet.scope.isDedicated(to: activeContext)
                            let isOtherScope = showAllScopes && !snippet.scope.isApplicable(to: activeContext)
                            let badgeText: String = {
                                if currentCategory == SnippetPickerFilter.allCategory {
                                    return snippet.categoryDisplayPath
                                }
                                return snippet.normalizedSubCategory ?? SnippetPickerFilter.normalizedCategory(snippet.category)
                            }()
                            SnippetDrawerTileView(
                                snippet: snippet,
                                badgeText: badgeText,
                                isDedicated: isDedicated,
                                isOtherScope: isOtherScope,
                                palette: palette,
                                onInsert: {
                                    workspace.runSnippetInActiveTerminal(snippet, execute: false)
                                },
                                onExecute: {
                                    workspace.runSnippetInActiveTerminal(snippet, execute: true)
                                }
                            )
                        }
                    }
                    .padding(12)
                }
            }

            Rectangle().fill(palette.border).frame(height: 1)
            if let host = activeHost {
                HStack(spacing: 10) {
                    TermiusHostBadgeView(host: host, size: 30, cornerRadius: 8)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(host.label)
                            .font(.system(size: 12.5, weight: .semibold))
                            .foregroundStyle(palette.textPrimary)
                            .lineLimit(1)
                        Text(verbatim: TermFlowFormatting.hostEndpoint(host))
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(palette.textSecondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    Spacer(minLength: 0)
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(palette.chromeBar)
            } else {
                HStack(spacing: 10) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(palette.accentSoft)
                            .frame(width: 30, height: 30)
                        Image(systemName: "terminal.fill")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(palette.accent)
                    }
                    VStack(alignment: .leading, spacing: 2) {
                        Text("本地终端")
                            .font(.system(size: 12.5, weight: .semibold))
                            .foregroundStyle(palette.textPrimary)
                            .lineLimit(1)
                        Text(workspace.vault.settings.defaultShell)
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(palette.textSecondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    Spacer(minLength: 0)
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(palette.chromeBar)
            }
        }
        .background(palette.canvasBg)
        .sheet(isPresented: $isCreatingSnippet) {
            let prefillCategory = effectiveCategory == SnippetPickerFilter.allCategory ? nil : effectiveCategory
            let prefillSubCategory: String? = {
                if case .folder(let name) = effectiveSubCategory {
                    return name
                }
                return nil
            }()
            SnippetEditorSheet(
                snippet: nil,
                initialScope: .dedicated(to: activeContext),
                initialCategory: prefillCategory,
                initialSubCategory: prefillSubCategory,
                workspace: workspace,
                palette: palette
            )
            .dismissSheetOnOutsideClick()
        }
    }

    private func drawerSubCategoryPill(
        option: SnippetSubCategoryOption,
        isActive: Bool,
        action: @escaping () -> Void
    ) -> some View {
        let icon: String? = {
            switch option.filter {
            case .all: return nil
            case .folder: return "folder"
            case .ungrouped: return "tray"
            }
        }()
        return Button(action: action) {
            HStack(spacing: 4) {
                if let icon {
                    Image(systemName: icon)
                        .font(.system(size: 9.5, weight: .medium))
                        .foregroundStyle(isActive ? palette.accent : palette.textTertiary)
                }
                Text(option.title)
                    .font(.system(size: 11, weight: isActive ? .semibold : .medium))
                    .foregroundStyle(isActive ? palette.accent : palette.textSecondary)
                    .lineLimit(1)
                Text("\(option.count)")
                    .font(.system(size: 9.5, weight: .medium, design: .monospaced))
                    .foregroundStyle(isActive ? palette.accent.opacity(0.85) : palette.textTertiary)
            }
            .padding(.horizontal, 8)
            .frame(height: 22)
            .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(isActive ? palette.accentSoft : .clear)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .strokeBorder(isActive ? palette.accent.opacity(0.32) : palette.border.opacity(0.75), lineWidth: 1)
            )
        }
        .buttonStyle(.termFlowFlat)
    }

    private func drawerScopeButton(
        title: String,
        count: Int,
        isActive: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Text(title)
                    .font(.system(size: 11.5, weight: isActive ? .semibold : .medium))
                    .foregroundStyle(isActive ? palette.accent : palette.textSecondary)
                Text("\(count)")
                    .font(.system(size: 10, weight: .medium, design: .monospaced))
                    .foregroundStyle(isActive ? palette.accent.opacity(0.85) : palette.textTertiary)
            }
            .frame(maxWidth: .infinity)
            .frame(height: 23)
            .contentShape(RoundedRectangle(cornerRadius: 5.5, style: .continuous))
            .background(
                RoundedRectangle(cornerRadius: 5.5, style: .continuous)
                    .fill(isActive ? palette.accentSoft : .clear)
            )
        }
        .buttonStyle(.termFlowFlat)
    }
}

private struct SnippetDrawerTileView: View {
    let snippet: Snippet
    let badgeText: String
    let isDedicated: Bool
    let isOtherScope: Bool
    let palette: AppChromePalette
    let onInsert: () -> Void
    let onExecute: () -> Void

    @State private var isHovered: Bool = false
    @State private var isRunHovered: Bool = false
    @State private var isInsertHovered: Bool = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text(snippet.label)
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(isOtherScope ? palette.textSecondary : palette.textPrimary)
                    .lineLimit(1)
                if isDedicated {
                    TermFlowBadge("专属", tint: palette.accent)
                } else if isOtherScope {
                    TermFlowBadge("其他", tint: palette.textTertiary)
                }
                Spacer(minLength: 4)
                TermFlowBadge(badgeText, tint: palette.textSecondary)
            }

            Text(snippet.command)
                .font(.system(size: 11.5, design: .monospaced))
                .foregroundStyle(isOtherScope ? palette.textTertiary : palette.textSecondary)
                .lineLimit(2)

            HStack(spacing: 6) {
                Spacer()
                Button("填入", action: onInsert)
                    .buttonStyle(.termFlowFlat)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(isInsertHovered ? palette.textPrimary : palette.textSecondary)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 4)
                    .background(
                        (isInsertHovered ? palette.canvasBg : palette.inputBg),
                        in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                    )
                    .onHover { isInsertHovered = $0 }

                Button(action: onExecute) {
                    HStack(spacing: 4) {
                        Image(systemName: "play.fill")
                            .font(.system(size: 8.5, weight: .bold))
                        Text("执行")
                            .font(.system(size: 11, weight: .semibold))
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 4)
                    .background(
                        (isRunHovered ? palette.connectedAccentBright : palette.connectedAccent),
                        in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                    )
                }
                .buttonStyle(.termFlowFlat)
                .onHover { isRunHovered = $0 }
            }
            .opacity(isHovered ? 1 : 0)
            .allowsHitTesting(isHovered)
        }
        .padding(11)
        .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .background(
            (isHovered ? palette.surfaceHover : palette.surfaceBg),
            in: RoundedRectangle(cornerRadius: 10, style: .continuous)
        )
        .onTapGesture {
            onInsert()
        }
        .onHover { isHovered = $0 }
    }
}
