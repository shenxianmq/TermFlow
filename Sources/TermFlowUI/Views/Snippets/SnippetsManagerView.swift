import SwiftUI
import AppKit
import TermFlowCore

public struct SnippetsManagerView: View {
    private enum ScopeFilter: Hashable {
        case all
        case globalOnly
        case localTerminal
        case group(UUID)
        case host(UUID)
    }

    @ObservedObject public var workspace: AppWorkspaceViewModel
    public let palette: AppChromePalette

    @State private var searchQuery: String = ""
    @State private var selectedCategory: String = "全部"
    @State private var selectedScopeFilter: ScopeFilter = .all
    @State private var isSelectionMode: Bool = false
    @State private var selectedSnippetIds: Set<UUID> = []
    @State private var selectionAnchorSnippetId: UUID?
    @State private var isBatchDeleteConfirmPresented: Bool = false
    @State private var isBatchCategorySheetPresented: Bool = false
    @State private var batchCategoryName: String = ""
    @State private var editingSnippet: Snippet?
    @State private var isCreatingSnippet: Bool = false

    private var effectiveScopeFilter: ScopeFilter {
        switch selectedScopeFilter {
        case .all, .globalOnly, .localTerminal:
            return selectedScopeFilter
        case .group(let id):
            return workspace.vault.groups.contains(where: { $0.id == id }) ? selectedScopeFilter : .all
        case .host(let id):
            return workspace.vault.hosts.contains(where: { $0.id == id }) ? selectedScopeFilter : .all
        }
    }

    private var scopeFilterLabel: String {
        switch effectiveScopeFilter {
        case .all:
            return "全部主机"
        case .globalOnly:
            return "仅全局通用"
        case .localTerminal:
            return "本地终端"
        case .group(let id):
            return workspace.vault.groups.first(where: { $0.id == id })?.name ?? "全部主机"
        case .host(let id):
            return workspace.vault.hosts.first(where: { $0.id == id })?.label ?? "全部主机"
        }
    }

    private var scopeFilteredSnippets: [Snippet] {
        switch effectiveScopeFilter {
        case .all:
            return workspace.vault.snippets
        case .globalOnly:
            return workspace.vault.snippets.filter { $0.scope.mode == .all }
        case .localTerminal:
            return workspace.vault.snippets.filter { $0.scope.isApplicable(to: .local) }
        case .group(let groupId):
            let memberIds = workspace.vault.hosts.filter { $0.groupId == groupId }.map(\.id)
            return workspace.vault.snippets.filter { snippet in
                if snippet.scope.includedGroupIds.contains(groupId) { return true }
                if memberIds.isEmpty {
                    return snippet.scope.mode == .all && !snippet.scope.excludedGroupIds.contains(groupId)
                }
                return memberIds.contains { snippet.scope.isApplicable(to: .host(id: $0, groupId: groupId)) }
            }
        case .host(let hostId):
            let context = workspace.snippetContext(for: hostId)
            return workspace.vault.snippets.filter { $0.scope.isApplicable(to: context) }
        }
    }

    private var categories: [String] {
        let unique = Set(scopeFilteredSnippets.map(\.category)).sorted()
        return ["全部"] + unique
    }

    private var filteredSnippets: [Snippet] {
        let base = selectedCategory == "全部"
            ? scopeFilteredSnippets
            : scopeFilteredSnippets.filter { $0.category == selectedCategory }

        let targetContext: SnippetTargetContext? = {
            switch effectiveScopeFilter {
            case .localTerminal: return .local
            case .host(let id): return workspace.snippetContext(for: id)
            case .all, .globalOnly, .group: return nil
            }
        }()

        let trimmed = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            return base.sorted { lhs, rhs in
                if let ctx = targetContext {
                    let lDed = lhs.scope.isDedicated(to: ctx)
                    let rDed = rhs.scope.isDedicated(to: ctx)
                    if lDed != rDed { return lDed && !rDed }
                }
                if lhs.usageCount != rhs.usageCount { return lhs.usageCount > rhs.usageCount }
                return lhs.label.localizedCaseInsensitiveCompare(rhs.label) == .orderedAscending
            }
        }
        let matched = SnippetMatcher().match(query: trimmed, in: base, limit: 100).map(\.snippet)
        guard let ctx = targetContext else { return matched }
        let dedicated = matched.filter { $0.scope.isDedicated(to: ctx) }
        let rest = matched.filter { !$0.scope.isDedicated(to: ctx) }
        return dedicated + rest
    }

    public var body: some View {
        let allCategories = categories
        let snippets = filteredSnippets
        let visibleSnippetIds = snippets.map(\.id)
        let activeSelectedIds = selectedSnippetIds.intersection(Set(visibleSnippetIds))
        let allVisibleSelected = BatchSelectionReducer.isAllSelected(
            visibleIds: visibleSnippetIds,
            selectedIds: activeSelectedIds
        )
        let existingCategories = allCategories.filter { $0 != "全部" }
        let isShortcutSuspended = workspace.isCommandPalettePresented
            || isCreatingSnippet
            || editingSnippet != nil
            || isBatchCategorySheetPresented
            || isBatchDeleteConfirmPresented

        VStack(alignment: .leading, spacing: 0) {
            // Compact Termius top toolbar
            HStack(spacing: 10) {
                TermFlowTextField(
                    "搜索代码片段或命令…",
                    text: $searchQuery,
                    palette: palette,
                    leadingIcon: "magnifyingglass"
                )
                .frame(width: 260)

                Menu {
                    Button {
                        selectedScopeFilter = .all
                    } label: {
                        Label("全部主机", systemImage: effectiveScopeFilter == .all ? "checkmark" : "globe")
                    }
                    Button {
                        selectedScopeFilter = .globalOnly
                    } label: {
                        Label("仅全局通用", systemImage: effectiveScopeFilter == .globalOnly ? "checkmark" : "sparkles")
                    }
                    Button {
                        selectedScopeFilter = .localTerminal
                    } label: {
                        Label("本地终端", systemImage: effectiveScopeFilter == .localTerminal ? "checkmark" : "terminal")
                    }

                    if !workspace.vault.groups.isEmpty {
                        Divider()
                        ForEach(workspace.vault.groups.sorted(by: { $0.sortOrder < $1.sortOrder })) { group in
                            Button {
                                selectedScopeFilter = .group(group.id)
                            } label: {
                                Label(
                                    group.name,
                                    systemImage: effectiveScopeFilter == .group(group.id) ? "checkmark" : "folder"
                                )
                            }
                        }
                    }

                    if !workspace.vault.hosts.isEmpty {
                        Divider()
                        ForEach(workspace.vault.hosts.sorted(by: TermFlowCore.Host.displaySort)) { host in
                            Button {
                                selectedScopeFilter = .host(host.id)
                            } label: {
                                Label(
                                    host.label,
                                    systemImage: effectiveScopeFilter == .host(host.id) ? "checkmark" : "server.rack"
                                )
                            }
                        }
                    }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: effectiveScopeFilter == .localTerminal ? "terminal" : "server.rack")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(effectiveScopeFilter == .all ? palette.textSecondary : palette.accent)
                        Text(scopeFilterLabel)
                            .font(.system(size: 12, weight: effectiveScopeFilter == .all ? .medium : .semibold))
                            .foregroundStyle(effectiveScopeFilter == .all ? palette.textPrimary : palette.accent)
                            .lineLimit(1)
                        Image(systemName: "chevron.down")
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(palette.textTertiary)
                    }
                    .padding(.horizontal, 10)
                    .frame(height: 30)
                    .background(
                        (effectiveScopeFilter == .all ? palette.surfaceBg : palette.accentSoft),
                        in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .strokeBorder(
                                effectiveScopeFilter == .all ? palette.border : palette.accent.opacity(0.35),
                                lineWidth: 1
                            )
                    )
                }
                .menuStyle(.borderlessButton)
                .fixedSize()

                Spacer(minLength: 12)

                if !workspace.vault.snippets.isEmpty || isSelectionMode {
                    TermFlowIconButton(
                        icon: "checklist",
                        size: 28,
                        iconSize: 12.5,
                        cornerRadius: 7,
                        foreground: isSelectionMode ? .white : palette.textSecondary,
                        hoverForeground: isSelectionMode ? .white : palette.textPrimary,
                        background: isSelectionMode ? palette.accent : palette.surfaceBg,
                        hoverBackground: isSelectionMode ? palette.accentHover : palette.surfaceHover,
                        palette: palette,
                        help: isSelectionMode ? "退出批量管理 (Esc)" : "批量选择代码片段"
                    ) {
                        if isSelectionMode {
                            exitSelectionMode()
                        } else {
                            enterSelectionMode()
                        }
                    }
                }

                TermFlowPrimaryButton("新建代码片段", icon: "plus", palette: palette) {
                    isCreatingSnippet = true
                }
            }
            .padding(.horizontal, 20)
            .padding(.top, 16)
            .padding(.bottom, 10)

            // Category filter pills
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(allCategories, id: \.self) { category in
                        TermFlowPillButton(
                            title: category == "全部" ? "全部 (\(scopeFilteredSnippets.count))" : category,
                            icon: category == "全部" ? "tray.full" : "tag",
                            isActive: selectedCategory == category,
                            palette: palette
                        ) {
                            selectedCategory = category
                        }
                    }
                }
                .padding(.horizontal, 20)
                .padding(.bottom, 12)
            }

            Rectangle()
                .fill(palette.border)
                .frame(height: 1)

            ZStack(alignment: .bottom) {
                if snippets.isEmpty {
                    emptyState
                } else {
                    ScrollView {
                        LazyVStack(spacing: 8) {
                            ForEach(snippets) { snippet in
                                SnippetRowView(
                                    snippet: snippet,
                                    scopeBadgeText: snippet.scope.summaryBadgeText(
                                        hosts: workspace.vault.hosts,
                                        groups: workspace.vault.groups
                                    ),
                                    isUnboundScope: snippet.scope.isUnboundSelected,
                                    isSelectionMode: isSelectionMode,
                                    isBatchSelected: activeSelectedIds.contains(snippet.id),
                                    palette: palette,
                                    onSelect: { handleSnippetClick(snippet.id, visibleSnippetIds: visibleSnippetIds) },
                                    onRun: { workspace.runSnippetInActiveTerminal(snippet, execute: true) },
                                    onEdit: { editingSnippet = snippet },
                                    onStartBatchSelect: { enterSelectionMode(preselecting: snippet.id) },
                                    onDelete: {
                                        selectedSnippetIds.remove(snippet.id)
                                        workspace.vault.deleteSnippet(id: snippet.id)
                                    }
                                )
                            }
                        }
                        .padding(.horizontal, 20)
                        .padding(.top, 20)
                        .padding(.bottom, isSelectionMode ? 84 : 20)
                    }
                }

                if isSelectionMode {
                    BatchSelectionActionBar(
                        selectedCount: activeSelectedIds.count,
                        totalCount: visibleSnippetIds.count,
                        isAllSelected: allVisibleSelected,
                        palette: palette,
                        onToggleSelectAll: {
                            BatchSelectionReducer.toggleSelectAll(
                                visibleIds: visibleSnippetIds,
                                selectedIds: &selectedSnippetIds,
                                anchorId: &selectionAnchorSnippetId
                            )
                        },
                        onDelete: {
                            guard !activeSelectedIds.isEmpty else { return }
                            isBatchDeleteConfirmPresented = true
                        },
                        onDone: {
                            exitSelectionMode()
                        }
                    ) {
                        BatchSelectionPillMenu(
                            title: "更改分类",
                            icon: "tag",
                            isDisabled: activeSelectedIds.isEmpty,
                            palette: palette
                        ) {
                            if !existingCategories.isEmpty {
                                ForEach(existingCategories, id: \.self) { category in
                                    Button {
                                        workspace.vault.updateSnippetsCategory(ids: activeSelectedIds, category: category)
                                    } label: {
                                        Label(category, systemImage: "tag")
                                    }
                                }
                                Divider()
                            }

                            Button {
                                batchCategoryName = ""
                                isBatchCategorySheetPresented = true
                            } label: {
                                Label("新建分类…", systemImage: "plus.circle")
                            }
                        }
                    }
                    .padding(.horizontal, 20)
                    .padding(.bottom, 18)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
            .animation(.snappy(duration: 0.2), value: isSelectionMode)
        }
        .background(palette.canvasBg)
        .batchSelectionShortcuts(
            isSelectionMode: isSelectionMode,
            hasSelection: !activeSelectedIds.isEmpty,
            isSuspended: isShortcutSuspended,
            onSelectAll: {
                guard !visibleSnippetIds.isEmpty else { return false }
                withAnimation(.snappy(duration: 0.2)) {
                    isSelectionMode = true
                }
                BatchSelectionReducer.selectAll(
                    visibleIds: visibleSnippetIds,
                    selectedIds: &selectedSnippetIds,
                    anchorId: &selectionAnchorSnippetId
                )
                return true
            },
            onExitSelection: {
                exitSelectionMode()
            },
            onRequestDelete: {
                guard !activeSelectedIds.isEmpty else { return }
                isBatchDeleteConfirmPresented = true
            }
        )
        .onChange(of: selectedCategory) { _, _ in
            BatchSelectionReducer.reconcile(
                visibleIds: filteredSnippets.map(\.id),
                selectedIds: &selectedSnippetIds,
                anchorId: &selectionAnchorSnippetId
            )
        }
        .onChange(of: searchQuery) { _, _ in
            BatchSelectionReducer.reconcile(
                visibleIds: filteredSnippets.map(\.id),
                selectedIds: &selectedSnippetIds,
                anchorId: &selectionAnchorSnippetId
            )
        }
        .onChange(of: workspace.vault.snippets) { _, _ in
            if selectedCategory != "全部" && !categories.contains(selectedCategory) {
                selectedCategory = "全部"
            }
            BatchSelectionReducer.reconcile(
                visibleIds: filteredSnippets.map(\.id),
                selectedIds: &selectedSnippetIds,
                anchorId: &selectionAnchorSnippetId
            )
            if workspace.vault.snippets.isEmpty && isSelectionMode {
                exitSelectionMode()
            }
        }
        .alert(
            "确定删除已选的 \(activeSelectedIds.count) 个代码片段？",
            isPresented: $isBatchDeleteConfirmPresented
        ) {
            Button("取消", role: .cancel) {}
            Button("删除", role: .destructive) {
                batchDeleteSnippets(ids: activeSelectedIds)
            }
        } message: {
            Text("删除后无法恢复。")
        }
        .sheet(isPresented: $isCreatingSnippet) {
            SnippetEditorSheet(snippet: nil, workspace: workspace, palette: palette)
                .dismissSheetOnOutsideClick()
        }
        .sheet(item: $editingSnippet) { snippet in
            SnippetEditorSheet(snippet: snippet, workspace: workspace, palette: palette)
                .dismissSheetOnOutsideClick()
        }
        .sheet(isPresented: $isBatchCategorySheetPresented) {
            batchCategorySheet
                .dismissSheetOnOutsideClick()
        }
    }

    // MARK: - Selection Actions

    private func enterSelectionMode(preselecting snippetId: UUID? = nil) {
        withAnimation(.snappy(duration: 0.2)) {
            isSelectionMode = true
        }
        if let snippetId {
            selectedSnippetIds.insert(snippetId)
            selectionAnchorSnippetId = snippetId
        }
    }

    private func exitSelectionMode() {
        withAnimation(.snappy(duration: 0.2)) {
            isSelectionMode = false
        }
        selectedSnippetIds.removeAll()
        selectionAnchorSnippetId = nil
    }

    private func handleSnippetClick(_ snippetId: UUID, visibleSnippetIds: [UUID]) {
        let modifiers = NSEvent.modifierFlags.intersection([.command, .shift])

        if isSelectionMode {
            BatchSelectionReducer.applyClick(
                id: snippetId,
                in: visibleSnippetIds,
                selectedIds: &selectedSnippetIds,
                anchorId: &selectionAnchorSnippetId,
                shiftPressed: modifiers.contains(.shift)
            )
            return
        }

        if modifiers.contains(.command) || modifiers.contains(.shift) {
            withAnimation(.snappy(duration: 0.2)) {
                isSelectionMode = true
            }
            BatchSelectionReducer.applyClick(
                id: snippetId,
                in: visibleSnippetIds,
                selectedIds: &selectedSnippetIds,
                anchorId: &selectionAnchorSnippetId,
                shiftPressed: modifiers.contains(.shift)
            )
        }
    }

    private func batchDeleteSnippets(ids: Set<UUID>) {
        guard !ids.isEmpty else { return }
        workspace.vault.deleteSnippets(ids: ids)
        selectedSnippetIds.subtract(ids)
        if selectionAnchorSnippetId.map({ ids.contains($0) }) == true {
            selectionAnchorSnippetId = nil
        }
        if filteredSnippets.isEmpty {
            exitSelectionMode()
        }
    }

    private var batchCategorySheet: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("更改所选代码片段分类")
                    .font(.system(size: 15, weight: .bold))
                    .foregroundStyle(palette.textPrimary)
                Spacer()
                TermFlowIconButton(icon: "xmark", size: 26, iconSize: 11, palette: palette) {
                    isBatchCategorySheetPresented = false
                }
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 14)
            .background(palette.chromeBar)

            Rectangle().fill(palette.border).frame(height: 1)

            VStack(alignment: .leading, spacing: 10) {
                TermFlowSectionCard(palette: palette) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("分类名称")
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(palette.textSecondary)
                        TermFlowTextField("如：Docker、Kubernetes、日志排查", text: $batchCategoryName, palette: palette) {
                            applyBatchCategoryIfValid()
                        }
                    }
                }
            }
            .padding(18)

            Rectangle().fill(palette.border).frame(height: 1)

            HStack(spacing: 10) {
                Spacer()
                TermFlowSecondaryButton("取消", palette: palette) {
                    isBatchCategorySheetPresented = false
                }
                TermFlowPrimaryButton(
                    "应用",
                    palette: palette,
                    isDisabled: batchCategoryName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ) {
                    applyBatchCategoryIfValid()
                }
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 12)
            .background(palette.chromeBar)
        }
        .frame(width: 380)
        .background(palette.canvasBg)
        .tint(palette.accent)
        .preferredColorScheme(palette.isDark ? .dark : .light)
    }

    private func applyBatchCategoryIfValid() {
        let trimmed = batchCategoryName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let visibleSet = Set(filteredSnippets.map(\.id))
        let targets = selectedSnippetIds.intersection(visibleSet)
        if !targets.isEmpty {
            workspace.vault.updateSnippetsCategory(ids: targets, category: trimmed)
        }
        isBatchCategorySheetPresented = false
    }

    private var emptyState: some View {
        let isSearching = !searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        return VStack(spacing: 14) {
            Spacer()
            ZStack {
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(palette.surfaceBg)
                    .frame(width: 56, height: 56)
                Image(systemName: isSearching ? "magnifyingglass" : "chevron.left.forwardslash.chevron.right")
                    .font(.system(size: 22, weight: .medium))
                    .foregroundStyle(palette.textSecondary)
            }
            VStack(spacing: 4) {
                Text(isSearching ? "未找到匹配的代码片段" : "暂无代码片段")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(palette.textPrimary)
                Text(isSearching ? "尝试更换搜索关键词或切换分类" : "保存常用运维命令，支持变量占位符与终端行内快速补全")
                    .font(.system(size: 12.5))
                    .foregroundStyle(palette.textSecondary)
            }
            if !isSearching {
                HStack(spacing: 10) {
                    TermFlowSecondaryButton("载入示例数据", icon: "sparkles", palette: palette) {
                        Task { _ = try? await workspace.loadSampleData() }
                    }
                    TermFlowPrimaryButton("新建代码片段", icon: "plus", palette: palette) {
                        isCreatingSnippet = true
                    }
                }
                .padding(.top, 4)
            }
            Spacer()
        }
        .frame(maxWidth: .infinity)
    }
}

// MARK: - Snippet Row

private struct SnippetRowView: View {
    let snippet: Snippet
    let scopeBadgeText: String?
    let isUnboundScope: Bool
    let isSelectionMode: Bool
    let isBatchSelected: Bool
    let palette: AppChromePalette
    let onSelect: () -> Void
    let onRun: () -> Void
    let onEdit: () -> Void
    let onStartBatchSelect: () -> Void
    let onDelete: () -> Void

    @State private var isHovered: Bool = false
    @State private var isRunHovered: Bool = false

    private var rowBackground: Color {
        if isSelectionMode && isBatchSelected {
            return palette.accentSoft
        }
        return isHovered ? palette.surfaceHover : palette.surfaceBg
    }

    var body: some View {
        let vars = SnippetMatcher.extractVariables(from: snippet.command)

        HStack(spacing: 14) {
            if isSelectionMode {
                TermFlowSelectionCheckbox(
                    isSelected: isBatchSelected,
                    isParentHovered: isHovered,
                    size: 17,
                    palette: palette
                )
            }

            // 36pt rounded semantic badge (#2091F6)
            ZStack {
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .fill(Color(hex: "#2091F6"))
                    .frame(width: 36, height: 36)
                Text("{}")
                    .font(.system(size: 13.5, weight: .bold, design: .monospaced))
                    .foregroundStyle(.white)
            }

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 7) {
                    Text(snippet.label)
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundStyle(palette.textPrimary)
                        .lineLimit(1)
                    TermFlowBadge(snippet.category, tint: palette.accent)
                    if let scopeBadgeText {
                        TermFlowBadge(
                            scopeBadgeText,
                            tint: isUnboundScope
                                ? palette.warning
                                : (snippet.scope.mode == .selected ? palette.connectedAccent : palette.textSecondary)
                        )
                    }
                    if snippet.usageCount > 0 {
                        TermFlowBadge("\(snippet.usageCount)×", tint: palette.textSecondary)
                    }
                    if !vars.isEmpty {
                        TermFlowBadge("\(vars.count) 个变量", tint: palette.warning)
                    }
                }

                Text(snippet.command)
                    .font(.system(size: 12, design: .monospaced))
                    .foregroundStyle(palette.textSecondary)
                    .lineLimit(2)
            }

            Spacer(minLength: 10)

            if !isSelectionMode {
                HStack(spacing: 6) {
                    // Emerald green Termius Run button
                    Button(action: onRun) {
                        HStack(spacing: 5) {
                            Image(systemName: "play.fill")
                                .font(.system(size: 9.5, weight: .bold))
                            Text("执行")
                                .font(.system(size: 12, weight: .semibold))
                        }
                        .foregroundStyle(.white)
                        .padding(.horizontal, 11)
                        .frame(height: 28)
                        .contentShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                        .background(
                            (isRunHovered ? palette.connectedAccentBright : palette.connectedAccent),
                            in: RoundedRectangle(cornerRadius: 7, style: .continuous)
                        )
                    }
                    .buttonStyle(.termFlowFlat)
                    .onHover { isRunHovered = $0 }
                    .help("在当前活动终端中执行")

                    TermFlowIconButton(
                        icon: "pencil",
                        size: 28,
                        iconSize: 12,
                        hoverBackground: palette.canvasBg.opacity(0.65),
                        palette: palette,
                        help: "编辑代码片段"
                    ) {
                        onEdit()
                    }

                    TermFlowIconButton(
                        icon: "trash",
                        size: 28,
                        iconSize: 12,
                        foreground: palette.textSecondary,
                        hoverForeground: palette.danger,
                        hoverBackground: palette.danger.opacity(0.15),
                        palette: palette,
                        help: "删除代码片段"
                    ) {
                        onDelete()
                    }
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .background(
            rowBackground,
            in: RoundedRectangle(cornerRadius: 12, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(isSelectionMode && isBatchSelected ? palette.accent : Color.clear, lineWidth: 1.5)
        )
        .onHover { isHovered = $0 }
        .onTapGesture {
            onSelect()
        }
        .contextMenu {
            if !isSelectionMode {
                Button {
                    onRun()
                } label: {
                    Label("执行代码片段", systemImage: "play.fill")
                }

                Divider()
            }

            Button {
                onEdit()
            } label: {
                Label("编辑代码片段", systemImage: "pencil")
            }

            if !isSelectionMode {
                Button {
                    onStartBatchSelect()
                } label: {
                    Label("批量选择", systemImage: "checklist")
                }
            }

            Divider()

            Button(role: .destructive) {
                onDelete()
            } label: {
                Label("删除代码片段", systemImage: "trash")
            }
        }
    }
}

// MARK: - Snippet Editor Sheet (Deep Navy Termius Structure)

public struct SnippetEditorSheet: View {
    let existingSnippet: Snippet?
    let initialScope: SnippetScope
    @ObservedObject var workspace: AppWorkspaceViewModel
    let palette: AppChromePalette
    @Environment(\.dismiss) private var dismiss

    @State private var label: String = ""
    @State private var command: String = ""
    @State private var category: String = "Docker"
    @State private var tagsText: String = ""
    @State private var autoExecute: Bool = true
    @State private var scope: SnippetScope = .all

    public init(
        snippet: Snippet?,
        initialScope: SnippetScope = .all,
        workspace: AppWorkspaceViewModel,
        palette: AppChromePalette
    ) {
        self.existingSnippet = snippet
        self.initialScope = initialScope
        self.workspace = workspace
        self.palette = palette
    }

    private var detectedVariables: [SnippetVariable] {
        SnippetMatcher.extractVariables(from: command)
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // Deep navy header
            HStack(spacing: 12) {
                ZStack {
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .fill(Color(hex: "#2091F6"))
                        .frame(width: 36, height: 36)
                    Text("{}")
                        .font(.system(size: 13.5, weight: .bold, design: .monospaced))
                        .foregroundStyle(.white)
                }

                VStack(alignment: .leading, spacing: 2) {
                    Text(existingSnippet == nil ? "新建代码片段" : "编辑代码片段")
                        .font(.system(size: 15.5, weight: .bold))
                        .foregroundStyle(palette.textPrimary)
                    Text("配置可复用命令模板与 {{var}} 参数占位符")
                        .font(.system(size: 11.5))
                        .foregroundStyle(palette.textSecondary)
                        .lineLimit(1)
                }

                Spacer()

                TermFlowIconButton(icon: "xmark", size: 28, iconSize: 11.5, palette: palette) {
                    dismiss()
                }
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 14)
            .background(palette.chromeBar)

            Rectangle().fill(palette.border).frame(height: 1)

            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    TermFlowSectionCard(title: "基本信息", palette: palette) {
                        HStack(spacing: 12) {
                            labeledField("名称") {
                                TermFlowTextField("查看 Docker 实时日志", text: $label, palette: palette)
                            }
                            labeledField("分类") {
                                TermFlowTextField("Docker", text: $category, palette: palette)
                            }
                            .frame(width: 150)
                        }

                        labeledField("标签（逗号分隔）") {
                            TermFlowTextField("docker, logs", text: $tagsText, palette: palette)
                        }
                    }

                    TermFlowSectionCard(title: "命令模板", palette: palette) {
                        labeledField("命令内容（支持 {{var}} 与 {{var:默认值}} 变量占位符）") {
                            TermFlowTextField(
                                "docker compose logs -f --tail={{lines:100}} {{service}}",
                                text: $command,
                                palette: palette,
                                isMonospaced: true
                            )
                        }

                        if !detectedVariables.isEmpty {
                            VStack(alignment: .leading, spacing: 6) {
                                Text("识别到的变量")
                                    .font(.system(size: 11, weight: .semibold))
                                    .foregroundStyle(palette.textSecondary)
                                HStack(spacing: 6) {
                                    ForEach(detectedVariables, id: \.name) { variable in
                                        let text = variable.defaultValue.map { "{{\(variable.name)=\($0)}}" } ?? "{{\(variable.name)}}"
                                        TermFlowBadge(text, tint: palette.warning)
                                    }
                                }
                            }
                        }

                        Toggle("在行内补全按回车时自动执行", isOn: $autoExecute)
                            .toggleStyle(.checkbox)
                            .font(.system(size: 12.5))
                            .foregroundStyle(palette.textPrimary)
                            .padding(.top, 2)
                    }

                    TermFlowSectionCard(title: "适用主机", palette: palette) {
                        SnippetScopePickerView(
                            scope: $scope,
                            groups: workspace.vault.groups,
                            hosts: workspace.vault.hosts,
                            palette: palette
                        )
                    }
                }
                .padding(18)
            }

            Rectangle().fill(palette.border).frame(height: 1)

            // Deep navy footer
            HStack(spacing: 10) {
                Spacer()
                TermFlowSecondaryButton("取消", palette: palette) {
                    dismiss()
                }
                TermFlowPrimaryButton(
                    "保存",
                    palette: palette,
                    isDisabled: command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ) {
                    save()
                }
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 16)
            .background(palette.chromeBar)
        }
        .frame(width: 560, height: 600)
        .background(palette.canvasBg)
        .tint(palette.accent)
        .preferredColorScheme(palette.isDark ? .dark : .light)
        .onAppear {
            if let existing = existingSnippet {
                label = existing.label
                command = existing.command
                category = existing.category
                tagsText = existing.tags.joined(separator: ", ")
                autoExecute = existing.autoExecute
                scope = existing.scope
            } else {
                scope = initialScope
            }
        }
    }

    private func labeledField<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(palette.textSecondary)
            content()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func save() {
        let trimmedCmd = command.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedCmd.isEmpty else { return }
        let trimmedLabel = label.trimmingCharacters(in: .whitespacesAndNewlines)
        let tags = tagsText
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        let snippet = Snippet(
            id: existingSnippet?.id ?? UUID(),
            label: trimmedLabel.isEmpty ? trimmedCmd : trimmedLabel,
            command: trimmedCmd,
            category: category.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "通用" : category.trimmingCharacters(in: .whitespacesAndNewlines),
            tags: tags,
            autoExecute: autoExecute,
            scope: scope,
            usageCount: existingSnippet?.usageCount ?? 0,
            lastUsedAt: existingSnippet?.lastUsedAt,
            createdAt: existingSnippet?.createdAt ?? Date(),
            updatedAt: Date()
        )
        workspace.vault.upsertSnippet(snippet)
        dismiss()
    }
}
