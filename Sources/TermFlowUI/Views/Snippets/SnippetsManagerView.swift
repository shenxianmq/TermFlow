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
    @State private var selectedCategory: String = SnippetPickerFilter.allCategory
    @State private var selectedSubCategory: SnippetSubCategoryFilter = .all
    @State private var selectedScopeFilter: ScopeFilter = .all
    @State private var isSelectionMode: Bool = false
    @State private var selectedSnippetIds: Set<UUID> = []
    @State private var selectionAnchorSnippetId: UUID?
    @State private var isBatchDeleteConfirmPresented: Bool = false
    @State private var isBatchCategorySheetPresented: Bool = false
    @State private var batchCategoryName: String = ""
    @State private var batchSubCategoryName: String = ""
    @State private var isNewSubFolderSheetPresented: Bool = false
    @State private var newSubFolderName: String = ""
    @State private var newSubFolderPickedSnippetIds: Set<UUID> = []
    @State private var renamingSubFolderName: String?
    @State private var renameSubFolderDraft: String = ""
    @State private var editingSnippet: Snippet?
    @State private var isCreatingSnippet: Bool = false
    @State private var createInitialCategory: String?
    @State private var createInitialSubCategory: String?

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

    private var categoryOptions: [SnippetCategoryOption] {
        SnippetPickerFilter.categories(for: scopeFilteredSnippets)
    }

    private var effectiveCategory: String {
        if categoryOptions.contains(where: { $0.name == selectedCategory }) {
            return selectedCategory
        }
        return SnippetPickerFilter.allCategory
    }

    private var subCategoryOptions: [SnippetSubCategoryOption] {
        SnippetPickerFilter.subCategories(for: scopeFilteredSnippets, in: effectiveCategory)
    }

    private var effectiveSubCategory: SnippetSubCategoryFilter {
        guard !subCategoryOptions.isEmpty else { return .all }
        if subCategoryOptions.contains(where: { $0.filter == selectedSubCategory }) {
            return selectedSubCategory
        }
        return .all
    }

    private var currentCategorySnippets: [Snippet] {
        guard effectiveCategory != SnippetPickerFilter.allCategory else { return [] }
        return scopeFilteredSnippets
            .filter { SnippetPickerFilter.normalizedCategory($0.category) == effectiveCategory }
            .sorted { lhs, rhs in
                if lhs.usageCount != rhs.usageCount { return lhs.usageCount > rhs.usageCount }
                return lhs.label.localizedCaseInsensitiveCompare(rhs.label) == .orderedAscending
            }
    }

    private var filteredSnippets: [Snippet] {
        let targetContext: SnippetTargetContext? = {
            switch effectiveScopeFilter {
            case .localTerminal: return .local
            case .host(let id): return workspace.snippetContext(for: id)
            case .all, .globalOnly, .group: return nil
            }
        }()

        return SnippetPickerFilter.filter(
            snippets: scopeFilteredSnippets,
            category: effectiveCategory,
            subCategory: effectiveSubCategory,
            query: searchQuery,
            context: targetContext,
            includeAllScopes: true
        )
    }

    public var body: some View {
        let allCategoryOptions = categoryOptions
        let activeCategory = effectiveCategory
        let allSubCategoryOptions = subCategoryOptions
        let activeSubCategory = effectiveSubCategory
        let snippets = filteredSnippets
        let visibleSnippetIds = snippets.map(\.id)
        let activeSelectedIds = selectedSnippetIds.intersection(Set(visibleSnippetIds))
        let allVisibleSelected = BatchSelectionReducer.isAllSelected(
            visibleIds: visibleSnippetIds,
            selectedIds: activeSelectedIds
        )
        let existingCategories = SnippetPickerFilter.categories(for: workspace.vault.snippets)
            .map(\.name)
            .filter { $0 != SnippetPickerFilter.allCategory }
        let isShortcutSuspended = workspace.isCommandPalettePresented
            || isCreatingSnippet
            || editingSnippet != nil
            || isBatchCategorySheetPresented
            || isBatchDeleteConfirmPresented
            || isNewSubFolderSheetPresented
            || renamingSubFolderName != nil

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
                    openCreateSnippet(
                        category: activeCategory == SnippetPickerFilter.allCategory ? nil : activeCategory,
                        subCategory: {
                            if case .folder(let name) = activeSubCategory { return name }
                            return nil
                        }()
                    )
                }
            }
            .padding(.horizontal, 20)
            .padding(.top, 16)
            .padding(.bottom, 10)

            // Primary category filter pills
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(allCategoryOptions) { option in
                        TermFlowPillButton(
                            title: option.name == SnippetPickerFilter.allCategory
                                ? "全部 (\(option.count))"
                                : option.name,
                            icon: option.name == SnippetPickerFilter.allCategory ? "tray.full" : "tag",
                            isActive: activeCategory == option.name,
                            palette: palette
                        ) {
                            if selectedCategory != option.name {
                                selectedCategory = option.name
                                selectedSubCategory = .all
                            }
                        }
                    }

                    if activeCategory != SnippetPickerFilter.allCategory && allSubCategoryOptions.isEmpty {
                        ManagerSubFolderActionButton(
                            title: "子文件夹",
                            icon: "folder.badge.plus",
                            palette: palette
                        ) {
                            presentNewSubFolderSheet()
                        }
                    }
                }
                .padding(.horizontal, 20)
                .padding(.bottom, allSubCategoryOptions.isEmpty ? 12 : 8)
            }

            // Secondary sub-folder pills (1-level nested under active category)
            if !allSubCategoryOptions.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(allSubCategoryOptions) { option in
                            ManagerSubFolderPillButton(
                                title: option.title,
                                count: option.count,
                                icon: subFolderIcon(for: option.filter),
                                isActive: activeSubCategory == option.filter,
                                palette: palette
                            ) {
                                selectedSubCategory = option.filter
                            }
                            .contextMenu {
                                if case .folder(let folderName) = option.filter {
                                    Button {
                                        openCreateSnippet(category: activeCategory, subCategory: folderName)
                                    } label: {
                                        Label("在此新建代码片段", systemImage: "plus")
                                    }

                                    Button {
                                        renameSubFolderDraft = folderName
                                        renamingSubFolderName = folderName
                                    } label: {
                                        Label("重命名子文件夹…", systemImage: "pencil")
                                    }

                                    Divider()

                                    Button {
                                        workspace.vault.dissolveSnippetSubCategory(
                                            inCategory: activeCategory,
                                            name: folderName
                                        )
                                        if selectedSubCategory == .folder(folderName) {
                                            selectedSubCategory = .all
                                        }
                                    } label: {
                                        Label("移出到上级分组", systemImage: "folder.badge.minus")
                                    }
                                }
                            }
                        }

                        ManagerSubFolderActionButton(
                            title: "子文件夹",
                            icon: "folder.badge.plus",
                            palette: palette
                        ) {
                            presentNewSubFolderSheet()
                        }
                    }
                    .padding(.horizontal, 20)
                    .padding(.bottom, 12)
                }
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
                                let categoryBadge: String? = {
                                    if activeCategory == SnippetPickerFilter.allCategory {
                                        return snippet.categoryDisplayPath
                                    }
                                    if activeSubCategory == .all {
                                        return snippet.normalizedSubCategory
                                    }
                                    return nil
                                }()
                                SnippetRowView(
                                    snippet: snippet,
                                    categoryBadgeText: categoryBadge,
                                    isSubFolderBadge: activeCategory != SnippetPickerFilter.allCategory && snippet.normalizedSubCategory != nil,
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
                            title: "更改分组",
                            icon: "folder",
                            isDisabled: activeSelectedIds.isEmpty,
                            palette: palette
                        ) {
                            if !existingCategories.isEmpty {
                                ForEach(existingCategories, id: \.self) { category in
                                    let subFolders = SnippetPickerFilter.existingSubCategories(
                                        for: workspace.vault.snippets,
                                        in: category
                                    )
                                    if subFolders.isEmpty {
                                        Button {
                                            workspace.vault.updateSnippetsCategory(
                                                ids: activeSelectedIds,
                                                category: category,
                                                subCategory: nil
                                            )
                                        } label: {
                                            Label(category, systemImage: "tag")
                                        }
                                    } else {
                                        Menu {
                                            Button {
                                                workspace.vault.updateSnippetsCategory(
                                                    ids: activeSelectedIds,
                                                    category: category,
                                                    subCategory: nil
                                                )
                                            } label: {
                                                Label("移至「\(category)」根目录", systemImage: "tray")
                                            }
                                            Divider()
                                            ForEach(subFolders, id: \.self) { sub in
                                                Button {
                                                    workspace.vault.updateSnippetsCategory(
                                                        ids: activeSelectedIds,
                                                        category: category,
                                                        subCategory: sub
                                                    )
                                                } label: {
                                                    Label(sub, systemImage: "folder")
                                                }
                                            }
                                        } label: {
                                            Label(category, systemImage: "tag")
                                        }
                                    }
                                }
                                Divider()
                            }

                            Button {
                                batchCategoryName = activeCategory == SnippetPickerFilter.allCategory ? "" : activeCategory
                                batchSubCategoryName = {
                                    if case .folder(let name) = activeSubCategory { return name }
                                    return ""
                                }()
                                isBatchCategorySheetPresented = true
                            } label: {
                                Label("自定义分组 / 子文件夹…", systemImage: "plus.circle")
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
        .onChange(of: selectedSubCategory) { _, _ in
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
            if selectedCategory != SnippetPickerFilter.allCategory
                && !categoryOptions.contains(where: { $0.name == selectedCategory }) {
                selectedCategory = SnippetPickerFilter.allCategory
                selectedSubCategory = .all
            } else if selectedSubCategory != .all
                && !subCategoryOptions.contains(where: { $0.filter == selectedSubCategory }) {
                selectedSubCategory = .all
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
            SnippetEditorSheet(
                snippet: nil,
                initialCategory: createInitialCategory,
                initialSubCategory: createInitialSubCategory,
                workspace: workspace,
                palette: palette,
                onSaved: { saved in
                    let savedCategory = SnippetPickerFilter.normalizedCategory(saved.category)
                    if selectedCategory != SnippetPickerFilter.allCategory && selectedCategory == savedCategory {
                        if let savedSub = saved.normalizedSubCategory {
                            selectedSubCategory = .folder(savedSub)
                        }
                    }
                }
            )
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
        .sheet(isPresented: $isNewSubFolderSheetPresented) {
            newSubFolderSheet
                .dismissSheetOnOutsideClick()
        }
        .sheet(
            isPresented: Binding(
                get: { renamingSubFolderName != nil },
                set: { if !$0 { renamingSubFolderName = nil } }
            )
        ) {
            renameSubFolderSheet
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

    private func openCreateSnippet(category: String? = nil, subCategory: String? = nil) {
        createInitialCategory = category
        createInitialSubCategory = subCategory
        isCreatingSnippet = true
    }

    private func presentNewSubFolderSheet() {
        newSubFolderName = ""
        newSubFolderPickedSnippetIds.removeAll()
        isNewSubFolderSheetPresented = true
    }

    private func subFolderIcon(for filter: SnippetSubCategoryFilter) -> String? {
        switch filter {
        case .all: return nil
        case .folder: return "folder"
        case .ungrouped: return "tray"
        }
    }

    private var batchCategorySheet: some View {
        let existingCategories = SnippetPickerFilter.categories(for: workspace.vault.snippets)
            .map(\.name)
            .filter { $0 != SnippetPickerFilter.allCategory }
        let trimmedCat = batchCategoryName.trimmingCharacters(in: .whitespacesAndNewlines)
        let existingSubFolders = trimmedCat.isEmpty
            ? []
            : SnippetPickerFilter.existingSubCategories(for: workspace.vault.snippets, in: trimmedCat)

        return VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("更改所选代码片段分组")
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

            VStack(alignment: .leading, spacing: 12) {
                TermFlowSectionCard(palette: palette) {
                    VStack(alignment: .leading, spacing: 10) {
                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                Text("分组名称")
                                    .font(.system(size: 11.5, weight: .medium))
                                    .foregroundStyle(palette.textSecondary)
                                Spacer()
                                if !existingCategories.isEmpty {
                                    Menu {
                                        ForEach(existingCategories, id: \.self) { cat in
                                            Button(cat) {
                                                batchCategoryName = cat
                                            }
                                        }
                                    } label: {
                                        HStack(spacing: 3) {
                                            Text("选择已有")
                                                .font(.system(size: 11, weight: .medium))
                                            Image(systemName: "chevron.down")
                                                .font(.system(size: 8.5, weight: .semibold))
                                        }
                                        .foregroundStyle(palette.accent)
                                    }
                                    .menuStyle(.borderlessButton)
                                    .fixedSize()
                                }
                            }
                            TermFlowTextField("如：Docker、Kubernetes、日志排查", text: $batchCategoryName, palette: palette) {
                                applyBatchCategoryIfValid()
                            }
                        }

                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                Text("子文件夹（可选，留空移至根目录）")
                                    .font(.system(size: 11.5, weight: .medium))
                                    .foregroundStyle(palette.textSecondary)
                                Spacer()
                                if !existingSubFolders.isEmpty {
                                    Menu {
                                        Button("根目录（无子文件夹）") {
                                            batchSubCategoryName = ""
                                        }
                                        Divider()
                                        ForEach(existingSubFolders, id: \.self) { sub in
                                            Button(sub) {
                                                batchSubCategoryName = sub
                                            }
                                        }
                                    } label: {
                                        HStack(spacing: 3) {
                                            Text("选择已有")
                                                .font(.system(size: 11, weight: .medium))
                                            Image(systemName: "chevron.down")
                                                .font(.system(size: 8.5, weight: .semibold))
                                        }
                                        .foregroundStyle(palette.accent)
                                    }
                                    .menuStyle(.borderlessButton)
                                    .fixedSize()
                                }
                            }
                            TermFlowTextField("如：Compose、日志排查", text: $batchSubCategoryName, palette: palette) {
                                applyBatchCategoryIfValid()
                            }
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
                    isDisabled: trimmedCat.isEmpty
                ) {
                    applyBatchCategoryIfValid()
                }
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 16)
            .background(palette.chromeBar)
        }
        .frame(width: 400)
        .background(palette.canvasBg)
        .tint(palette.accent)
        .preferredColorScheme(palette.isDark ? .dark : .light)
    }

    private func applyBatchCategoryIfValid() {
        let trimmed = batchCategoryName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let normalizedSub = Snippet.normalizeSubCategory(batchSubCategoryName)
        let visibleSet = Set(filteredSnippets.map(\.id))
        let targets = selectedSnippetIds.intersection(visibleSet)
        if !targets.isEmpty {
            workspace.vault.updateSnippetsCategory(
                ids: targets,
                category: trimmed,
                subCategory: normalizedSub
            )
        }
        isBatchCategorySheetPresented = false
    }

    private var newSubFolderSheet: some View {
        let activeCategory = effectiveCategory
        let candidates = currentCategorySnippets
        let trimmedName = newSubFolderName.trimmingCharacters(in: .whitespacesAndNewlines)
        let pickedCount = newSubFolderPickedSnippetIds.intersection(Set(candidates.map(\.id))).count

        return VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("在「\(activeCategory)」下新建子文件夹")
                    .font(.system(size: 15, weight: .bold))
                    .foregroundStyle(palette.textPrimary)
                    .lineLimit(1)
                Spacer()
                TermFlowIconButton(icon: "xmark", size: 26, iconSize: 11, palette: palette) {
                    isNewSubFolderSheetPresented = false
                }
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 14)
            .background(palette.chromeBar)

            Rectangle().fill(palette.border).frame(height: 1)

            VStack(alignment: .leading, spacing: 12) {
                TermFlowSectionCard(palette: palette) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("子文件夹名称")
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(palette.textSecondary)
                        TermFlowTextField("如：Compose、日志排查、MySQL", text: $newSubFolderName, palette: palette) {
                            commitNewSubFolder()
                        }
                    }
                }

                if !candidates.isEmpty {
                    TermFlowSectionCard(title: "移入当前分组的片段（可选）", palette: palette) {
                        ScrollView {
                            LazyVStack(alignment: .leading, spacing: 4) {
                                ForEach(candidates) { snippet in
                                    let isPicked = newSubFolderPickedSnippetIds.contains(snippet.id)
                                    Button {
                                        if isPicked {
                                            newSubFolderPickedSnippetIds.remove(snippet.id)
                                        } else {
                                            newSubFolderPickedSnippetIds.insert(snippet.id)
                                        }
                                    } label: {
                                        HStack(spacing: 8) {
                                            TermFlowSelectionCheckbox(
                                                isSelected: isPicked,
                                                isParentHovered: false,
                                                size: 15,
                                                palette: palette
                                            )
                                            VStack(alignment: .leading, spacing: 1.5) {
                                                Text(snippet.label)
                                                    .font(.system(size: 12, weight: .medium))
                                                    .foregroundStyle(palette.textPrimary)
                                                    .lineLimit(1)
                                                Text(snippet.command)
                                                    .font(.system(size: 10.5, design: .monospaced))
                                                    .foregroundStyle(palette.textSecondary)
                                                    .lineLimit(1)
                                            }
                                            Spacer(minLength: 6)
                                            if let currentSub = snippet.normalizedSubCategory {
                                                TermFlowBadge(currentSub, tint: palette.textSecondary)
                                            }
                                        }
                                        .padding(.horizontal, 8)
                                        .padding(.vertical, 6)
                                        .contentShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                                        .background(
                                            (isPicked ? palette.accentSoft : palette.inputBg),
                                            in: RoundedRectangle(cornerRadius: 7, style: .continuous)
                                        )
                                    }
                                    .buttonStyle(.termFlowFlat)
                                }
                            }
                        }
                        .frame(maxHeight: 180)
                    }
                }
            }
            .padding(18)

            Rectangle().fill(palette.border).frame(height: 1)

            HStack(spacing: 10) {
                Spacer()
                TermFlowSecondaryButton("取消", palette: palette) {
                    isNewSubFolderSheetPresented = false
                }
                TermFlowPrimaryButton(
                    pickedCount > 0 ? "创建并移入 (\(pickedCount))" : "创建并新建片段",
                    palette: palette,
                    isDisabled: trimmedName.isEmpty
                ) {
                    commitNewSubFolder()
                }
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 16)
            .background(palette.chromeBar)
        }
        .frame(width: 440)
        .background(palette.canvasBg)
        .tint(palette.accent)
        .preferredColorScheme(palette.isDark ? .dark : .light)
    }

    private func commitNewSubFolder() {
        guard let normalizedSub = Snippet.normalizeSubCategory(newSubFolderName) else { return }
        let activeCategory = effectiveCategory
        guard activeCategory != SnippetPickerFilter.allCategory else { return }

        let validIds = Set(currentCategorySnippets.map(\.id))
        let targets = newSubFolderPickedSnippetIds.intersection(validIds)

        isNewSubFolderSheetPresented = false

        if !targets.isEmpty {
            workspace.vault.updateSnippetsCategory(
                ids: targets,
                category: activeCategory,
                subCategory: normalizedSub
            )
            selectedSubCategory = .folder(normalizedSub)
        } else {
            DispatchQueue.main.async {
                openCreateSnippet(category: activeCategory, subCategory: normalizedSub)
            }
        }
    }

    private var renameSubFolderSheet: some View {
        let oldName = renamingSubFolderName ?? ""
        let trimmedNew = renameSubFolderDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        let isValid = !trimmedNew.isEmpty && trimmedNew != oldName

        return VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("重命名子文件夹")
                    .font(.system(size: 15, weight: .bold))
                    .foregroundStyle(palette.textPrimary)
                Spacer()
                TermFlowIconButton(icon: "xmark", size: 26, iconSize: 11, palette: palette) {
                    renamingSubFolderName = nil
                }
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 14)
            .background(palette.chromeBar)

            Rectangle().fill(palette.border).frame(height: 1)

            VStack(alignment: .leading, spacing: 10) {
                TermFlowSectionCard(palette: palette) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("新名称")
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(palette.textSecondary)
                        TermFlowTextField("输入子文件夹名称", text: $renameSubFolderDraft, palette: palette) {
                            commitRenameSubFolder()
                        }
                    }
                }
            }
            .padding(18)

            Rectangle().fill(palette.border).frame(height: 1)

            HStack(spacing: 10) {
                Spacer()
                TermFlowSecondaryButton("取消", palette: palette) {
                    renamingSubFolderName = nil
                }
                TermFlowPrimaryButton(
                    "保存",
                    palette: palette,
                    isDisabled: !isValid
                ) {
                    commitRenameSubFolder()
                }
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 16)
            .background(palette.chromeBar)
        }
        .frame(width: 380)
        .background(palette.canvasBg)
        .tint(palette.accent)
        .preferredColorScheme(palette.isDark ? .dark : .light)
    }

    private func commitRenameSubFolder() {
        guard let oldName = renamingSubFolderName,
              let newName = Snippet.normalizeSubCategory(renameSubFolderDraft),
              newName != oldName else { return }
        let activeCategory = effectiveCategory
        workspace.vault.renameSnippetSubCategory(
            inCategory: activeCategory,
            from: oldName,
            to: newName
        )
        if selectedSubCategory == .folder(oldName) {
            selectedSubCategory = .folder(newName)
        }
        renamingSubFolderName = nil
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
                        openCreateSnippet(
                            category: effectiveCategory == SnippetPickerFilter.allCategory ? nil : effectiveCategory,
                            subCategory: {
                                if case .folder(let name) = effectiveSubCategory { return name }
                                return nil
                            }()
                        )
                    }
                }
                .padding(.top, 4)
            }
            Spacer()
        }
        .frame(maxWidth: .infinity)
    }
}

// MARK: - Sub-Folder Pill Controls

private struct ManagerSubFolderPillButton: View {
    let title: String
    let count: Int
    let icon: String?
    let isActive: Bool
    let palette: AppChromePalette
    let action: () -> Void

    @State private var isHovered: Bool = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                if let icon {
                    Image(systemName: icon)
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(
                            isActive
                                ? palette.accent
                                : (isHovered ? palette.textPrimary : palette.textTertiary)
                        )
                }
                Text(title)
                    .font(.system(size: 11.5, weight: isActive ? .semibold : .medium))
                    .foregroundStyle(
                        isActive
                            ? palette.accent
                            : (isHovered ? palette.textPrimary : palette.textSecondary)
                    )
                    .lineLimit(1)
                Text("\(count)")
                    .font(.system(size: 10, weight: .medium, design: .monospaced))
                    .foregroundStyle(isActive ? palette.accent.opacity(0.85) : palette.textTertiary)
            }
            .padding(.horizontal, 10)
            .frame(height: 24)
            .contentShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
            .background(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(
                        isActive
                            ? palette.accentSoft
                            : (isHovered ? palette.surfaceHover : Color.clear)
                    )
            )
            .overlay(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .strokeBorder(
                        isActive ? palette.accent.opacity(0.32) : palette.border.opacity(0.8),
                        lineWidth: 1
                    )
            )
        }
        .buttonStyle(.termFlowFlat)
        .onHover { isHovered = $0 }
    }
}

private struct ManagerSubFolderActionButton: View {
    let title: String
    let icon: String
    let palette: AppChromePalette
    let action: () -> Void

    @State private var isHovered: Bool = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: icon)
                    .font(.system(size: 10.5, weight: .medium))
                Text(title)
                    .font(.system(size: 11.5, weight: .medium))
                    .lineLimit(1)
            }
            .foregroundStyle(isHovered ? palette.accent : palette.textSecondary)
            .padding(.horizontal, 9)
            .frame(height: 24)
            .contentShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
            .background(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(isHovered ? palette.accentSoft : Color.clear)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .strokeBorder(
                        isHovered ? palette.accent.opacity(0.35) : palette.border.opacity(0.75),
                        style: StrokeStyle(lineWidth: 1, dash: [3, 2])
                    )
            )
        }
        .buttonStyle(.termFlowFlat)
        .onHover { isHovered = $0 }
        .help("在当前分组下新建子文件夹")
    }
}

// MARK: - Snippet Row

private struct SnippetRowView: View {
    let snippet: Snippet
    let categoryBadgeText: String?
    let isSubFolderBadge: Bool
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
                    if let categoryBadgeText {
                        if isSubFolderBadge {
                            HStack(spacing: 3.5) {
                                Image(systemName: "folder")
                                    .font(.system(size: 9.5, weight: .semibold))
                                Text(categoryBadgeText)
                                    .font(.system(size: 10.5, weight: .semibold))
                            }
                            .foregroundStyle(palette.accent)
                            .padding(.horizontal, 6.5)
                            .padding(.vertical, 2.5)
                            .background(palette.accent.opacity(0.14), in: Capsule())
                        } else {
                            TermFlowBadge(categoryBadgeText, tint: palette.accent)
                        }
                    }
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
    let initialCategory: String?
    let initialSubCategory: String?
    let onSaved: ((Snippet) -> Void)?
    @ObservedObject var workspace: AppWorkspaceViewModel
    let palette: AppChromePalette
    @Environment(\.dismiss) private var dismiss

    @State private var label: String = ""
    @State private var command: String = ""
    @State private var category: String = "Docker"
    @State private var subCategory: String = ""
    @State private var tagsText: String = ""
    @State private var autoExecute: Bool = true
    @State private var scope: SnippetScope = .all

    public init(
        snippet: Snippet?,
        initialScope: SnippetScope = .all,
        initialCategory: String? = nil,
        initialSubCategory: String? = nil,
        workspace: AppWorkspaceViewModel,
        palette: AppChromePalette,
        onSaved: ((Snippet) -> Void)? = nil
    ) {
        self.existingSnippet = snippet
        self.initialScope = initialScope
        self.initialCategory = initialCategory
        self.initialSubCategory = initialSubCategory
        self.workspace = workspace
        self.palette = palette
        self.onSaved = onSaved
    }

    private var detectedVariables: [SnippetVariable] {
        SnippetMatcher.extractVariables(from: command)
    }

    private var existingCategories: [String] {
        SnippetPickerFilter.categories(for: workspace.vault.snippets)
            .map(\.name)
            .filter { $0 != SnippetPickerFilter.allCategory }
    }

    private var existingSubCategoriesForCurrentCategory: [String] {
        let trimmed = category.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        return SnippetPickerFilter.existingSubCategories(for: workspace.vault.snippets, in: trimmed)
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
                        labeledField("名称") {
                            TermFlowTextField("查看 Docker 实时日志", text: $label, palette: palette)
                        }

                        HStack(spacing: 12) {
                            VStack(alignment: .leading, spacing: 5) {
                                HStack {
                                    Text("分组")
                                        .font(.system(size: 11.5, weight: .medium))
                                        .foregroundStyle(palette.textSecondary)
                                    Spacer()
                                    if !existingCategories.isEmpty {
                                        Menu {
                                            ForEach(existingCategories, id: \.self) { cat in
                                                Button(cat) {
                                                    if category != cat {
                                                        category = cat
                                                    }
                                                }
                                            }
                                        } label: {
                                            HStack(spacing: 3) {
                                                Text("已有分组")
                                                    .font(.system(size: 10.5, weight: .medium))
                                                Image(systemName: "chevron.down")
                                                    .font(.system(size: 8, weight: .semibold))
                                            }
                                            .foregroundStyle(palette.accent)
                                        }
                                        .menuStyle(.borderlessButton)
                                        .fixedSize()
                                    }
                                }
                                TermFlowTextField("Docker", text: $category, palette: palette)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)

                            VStack(alignment: .leading, spacing: 5) {
                                HStack {
                                    Text("子文件夹（可选）")
                                        .font(.system(size: 11.5, weight: .medium))
                                        .foregroundStyle(palette.textSecondary)
                                    Spacer()
                                    if !existingSubCategoriesForCurrentCategory.isEmpty {
                                        Menu {
                                            Button("无（放分组根目录）") {
                                                subCategory = ""
                                            }
                                            Divider()
                                            ForEach(existingSubCategoriesForCurrentCategory, id: \.self) { sub in
                                                Button(sub) {
                                                    subCategory = sub
                                                }
                                            }
                                        } label: {
                                            HStack(spacing: 3) {
                                                Text("已有子文件夹")
                                                    .font(.system(size: 10.5, weight: .medium))
                                                Image(systemName: "chevron.down")
                                                    .font(.system(size: 8, weight: .semibold))
                                            }
                                            .foregroundStyle(palette.accent)
                                        }
                                        .menuStyle(.borderlessButton)
                                        .fixedSize()
                                    }
                                }
                                TermFlowTextField("如：Compose、日志排查", text: $subCategory, palette: palette)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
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
        .frame(width: 560, height: 640)
        .background(palette.canvasBg)
        .tint(palette.accent)
        .preferredColorScheme(palette.isDark ? .dark : .light)
        .onAppear {
            if let existing = existingSnippet {
                label = existing.label
                command = existing.command
                category = existing.category
                subCategory = existing.normalizedSubCategory ?? ""
                tagsText = existing.tags.joined(separator: ", ")
                autoExecute = existing.autoExecute
                scope = existing.scope
            } else {
                scope = initialScope
                if let initialCategory, !initialCategory.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    category = initialCategory
                }
                if let initialSubCategory = Snippet.normalizeSubCategory(initialSubCategory) {
                    subCategory = initialSubCategory
                }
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
            category: Snippet.normalizeCategory(category),
            subCategory: Snippet.normalizeSubCategory(subCategory),
            tags: tags,
            autoExecute: autoExecute,
            scope: scope,
            usageCount: existingSnippet?.usageCount ?? 0,
            lastUsedAt: existingSnippet?.lastUsedAt,
            createdAt: existingSnippet?.createdAt ?? Date(),
            updatedAt: Date()
        )
        workspace.vault.upsertSnippet(snippet)
        onSaved?(snippet)
        dismiss()
    }
}
