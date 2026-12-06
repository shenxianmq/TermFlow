import SwiftUI
import AppKit
import UniformTypeIdentifiers
import TermFlowCore

public struct HostsView: View {
    @ObservedObject public var workspace: AppWorkspaceViewModel
    public let palette: AppChromePalette

    @State private var selectedGroupFilter: GroupFilter = .all
    @State private var viewMode: HostViewMode = .grid
    @State private var selectedHostId: UUID?
    @State private var isLocalTerminalSelected: Bool = false
    @State private var isSelectionMode: Bool = false
    @State private var selectedHostIds: Set<UUID> = []
    @State private var selectionAnchorHostId: UUID?
    @State private var isBatchDeleteConfirmPresented: Bool = false
    @State private var moveSelectedHostsToNewGroup: Bool = false
    @State private var draggingEntryId: VaultDisplayItemID?
    @State private var editingHost: TermFlowCore.Host?
    @State private var isCreatingHost: Bool = false
    @State private var isImportSheetPresented: Bool = false
    @State private var isNewGroupSheetPresented: Bool = false
    @State private var newGroupName: String = ""
    @State private var isHoveringMoreMenu: Bool = false
    @State private var toastMessage: String?
    @State private var toastIsError: Bool = false
    @State private var toastDismissTask: Task<Void, Never>?

    private enum GroupFilter: Hashable {
        case all
        case favorites
        case group(UUID)
    }

    private enum HostViewMode: String {
        case grid
        case list
    }

    private var localShellName: String {
        let trimmed = workspace.vault.settings.defaultShell.trimmingCharacters(in: .whitespacesAndNewlines)
        let name = URL(fileURLWithPath: trimmed).lastPathComponent
        return name.isEmpty ? "zsh" : name
    }

    private var shouldShowLocalTerminalCard: Bool {
        workspace.vault.settings.showLocalTerminalCard && selectedGroupFilter == .all
    }

    private var filteredHosts: [TermFlowCore.Host] {
        var list = workspace.vault.hosts
        switch selectedGroupFilter {
        case .all:
            break
        case .favorites:
            list = list.filter(\.isFavorite)
        case .group(let groupId):
            list = list.filter { $0.groupId == groupId }
        }
        return list.sorted(by: TermFlowCore.Host.displaySort)
    }

    public var body: some View {
        let hosts = filteredHosts
        let showLocalTerminal = shouldShowLocalTerminalCard
        let entries = workspace.vault.orderedVaultEntries(hosts: hosts, includeLocalTerminal: showLocalTerminal)
        let visibleHostIds = entries.compactMap { entry -> UUID? in
            if case .host(let host) = entry { return host.id }
            return nil
        }
        let activeSelectedIds = selectedHostIds.intersection(Set(visibleHostIds))
        let allVisibleSelected = BatchSelectionReducer.isAllSelected(
            visibleIds: visibleHostIds,
            selectedIds: activeSelectedIds
        )
        let deletionImpact = workspace.vault.hostDeletionImpact(for: activeSelectedIds)
        let shellName = localShellName
        let groupNamesById = Dictionary(uniqueKeysWithValues: workspace.vault.groups.map { ($0.id, $0.name) })
        let isShortcutSuspended = workspace.isCommandPalettePresented
            || isCreatingHost
            || editingHost != nil
            || isImportSheetPresented
            || isNewGroupSheetPresented
            || isBatchDeleteConfirmPresented

        VStack(alignment: .leading, spacing: 0) {
            singleRowHeaderBar(hasHosts: !workspace.vault.hosts.isEmpty)
            Rectangle()
                .fill(palette.border)
                .frame(height: 1)

            ZStack(alignment: .bottom) {
                if entries.isEmpty {
                    emptyState
                } else {
                    ScrollView {
                        Group {
                            if viewMode == .grid {
                                LazyVGrid(
                                    columns: [GridItem(.adaptive(minimum: 270, maximum: 350), spacing: 12)],
                                    spacing: 12
                                ) {
                                    ForEach(entries) { entry in
                                        switch entry {
                                        case .localTerminal:
                                            reorderableEntry(.localTerminal) {
                                                LocalTerminalTileView(
                                                    shellName: shellName,
                                                    isSelected: !isSelectionMode && isLocalTerminalSelected,
                                                    isSelectionMode: isSelectionMode,
                                                    palette: palette,
                                                    onSelect: selectLocalTerminal,
                                                    onOpen: openLocalTerminal,
                                                    onHide: hideLocalTerminalCard
                                                )
                                            }

                                        case .host(let host):
                                            let entryId = VaultDisplayItemID.host(host.id)
                                            reorderableEntry(entryId) {
                                                HostTileView(
                                                    host: host,
                                                    groupName: host.groupId.flatMap { groupNamesById[$0] },
                                                    showAddress: workspace.vault.settings.showHostAddress,
                                                    isSelected: !isSelectionMode && selectedHostId == host.id,
                                                    isSelectionMode: isSelectionMode,
                                                    isBatchSelected: activeSelectedIds.contains(host.id),
                                                    palette: palette,
                                                    onSelect: { handleHostClick(host.id, visibleHostIds: visibleHostIds) },
                                                    onToggleFavorite: { toggleFavorite(host) },
                                                    onConnect: { connect(host) },
                                                    onOpenSFTP: { openSFTP(host) },
                                                    onEdit: { edit(host) },
                                                    onCopyPassword: canCopyPassword(for: host) ? { copyPassword(for: host) } : nil,
                                                    onStartBatchSelect: { enterSelectionMode(preselecting: host.id) },
                                                    onDelete: { delete(host) }
                                                )
                                            }
                                        }
                                    }
                                }
                            } else {
                                LazyVStack(spacing: 5) {
                                    ForEach(entries) { entry in
                                        switch entry {
                                        case .localTerminal:
                                            reorderableEntry(.localTerminal) {
                                                LocalTerminalListRowView(
                                                    shellName: shellName,
                                                    isSelected: !isSelectionMode && isLocalTerminalSelected,
                                                    isSelectionMode: isSelectionMode,
                                                    palette: palette,
                                                    onSelect: selectLocalTerminal,
                                                    onOpen: openLocalTerminal,
                                                    onHide: hideLocalTerminalCard
                                                )
                                            }

                                        case .host(let host):
                                            let entryId = VaultDisplayItemID.host(host.id)
                                            reorderableEntry(entryId) {
                                                HostListRowView(
                                                    host: host,
                                                    groupName: host.groupId.flatMap { groupNamesById[$0] },
                                                    showAddress: workspace.vault.settings.showHostAddress,
                                                    isSelected: !isSelectionMode && selectedHostId == host.id,
                                                    isSelectionMode: isSelectionMode,
                                                    isBatchSelected: activeSelectedIds.contains(host.id),
                                                    palette: palette,
                                                    onSelect: { handleHostClick(host.id, visibleHostIds: visibleHostIds) },
                                                    onToggleFavorite: { toggleFavorite(host) },
                                                    onConnect: { connect(host) },
                                                    onOpenSFTP: { openSFTP(host) },
                                                    onEdit: { edit(host) },
                                                    onCopyPassword: canCopyPassword(for: host) ? { copyPassword(for: host) } : nil,
                                                    onStartBatchSelect: { enterSelectionMode(preselecting: host.id) },
                                                    onDelete: { delete(host) }
                                                )
                                            }
                                        }
                                    }
                                }
                            }
                        }
                        .padding(.horizontal, 20)
                        .padding(.top, 20)
                        .padding(.bottom, isSelectionMode ? 84 : 20)
                    }
                    .background(
                        Color.clear
                            .contentShape(Rectangle())
                            .onTapGesture {
                                guard !isSelectionMode else { return }
                                selectedHostId = nil
                                isLocalTerminalSelected = false
                                draggingEntryId = nil
                            }
                    )
                }

                if isSelectionMode {
                    BatchSelectionActionBar(
                        selectedCount: activeSelectedIds.count,
                        totalCount: visibleHostIds.count,
                        isAllSelected: allVisibleSelected,
                        palette: palette,
                        onToggleSelectAll: {
                            BatchSelectionReducer.toggleSelectAll(
                                visibleIds: visibleHostIds,
                                selectedIds: &selectedHostIds,
                                anchorId: &selectionAnchorHostId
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
                            title: "移至分组",
                            icon: "folder",
                            isDisabled: activeSelectedIds.isEmpty,
                            palette: palette
                        ) {
                            Button {
                                workspace.vault.moveHosts(ids: activeSelectedIds, toGroupId: nil)
                            } label: {
                                Label("移出分组（无分组）", systemImage: "folder.badge.minus")
                            }

                            let sortedGroups = workspace.vault.groups.sorted(by: { $0.sortOrder < $1.sortOrder })
                            if !sortedGroups.isEmpty {
                                Divider()
                                ForEach(sortedGroups) { group in
                                    Button {
                                        workspace.vault.moveHosts(ids: activeSelectedIds, toGroupId: group.id)
                                    } label: {
                                        Label(group.name, systemImage: group.icon)
                                    }
                                }
                            }

                            Divider()

                            Button {
                                newGroupName = ""
                                moveSelectedHostsToNewGroup = true
                                isNewGroupSheetPresented = true
                            } label: {
                                Label("新建分组并移入…", systemImage: "folder.badge.plus")
                            }
                        }
                    }
                    .padding(.horizontal, 20)
                    .padding(.bottom, 18)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                }
                if let toastMessage {
                    HStack(spacing: 7) {
                        Image(systemName: toastIsError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(toastIsError ? palette.danger : palette.connectedAccent)
                        Text(toastMessage)
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(palette.textPrimary)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .background(palette.popoverBg, in: Capsule())
                    .overlay(
                        Capsule()
                            .strokeBorder(palette.borderStrong, lineWidth: 1)
                    )
                    .shadow(color: Color.black.opacity(palette.isDark ? 0.35 : 0.12), radius: 10, y: 4)
                    .padding(.bottom, isSelectionMode ? 76 : 18)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                    .onTapGesture {
                        toastDismissTask?.cancel()
                        toastDismissTask = nil
                        self.toastMessage = nil
                    }
                }
            }
            .animation(.snappy(duration: 0.2), value: isSelectionMode)
            .animation(.snappy(duration: 0.2), value: toastMessage)
        }
        .batchSelectionShortcuts(
            isSelectionMode: isSelectionMode,
            hasSelection: !activeSelectedIds.isEmpty,
            isSuspended: isShortcutSuspended,
            onSelectAll: {
                guard !visibleHostIds.isEmpty else { return false }
                withAnimation(.snappy(duration: 0.2)) {
                    isSelectionMode = true
                }
                selectedHostId = nil
                isLocalTerminalSelected = false
                draggingEntryId = nil
                BatchSelectionReducer.selectAll(
                    visibleIds: visibleHostIds,
                    selectedIds: &selectedHostIds,
                    anchorId: &selectionAnchorHostId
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
        .onChange(of: selectedGroupFilter) { _, newFilter in
            draggingEntryId = nil
            if newFilter != .all {
                isLocalTerminalSelected = false
            }
            if let currentId = selectedHostId, !filteredHosts.contains(where: { $0.id == currentId }) {
                selectedHostId = nil
            }
            let nextVisibleIds = filteredHosts.map(\.id)
            BatchSelectionReducer.reconcile(
                visibleIds: nextVisibleIds,
                selectedIds: &selectedHostIds,
                anchorId: &selectionAnchorHostId
            )
        }
        .onChange(of: workspace.vault.hosts.map(\.id)) { _, _ in
            let nextVisibleIds = filteredHosts.map(\.id)
            BatchSelectionReducer.reconcile(
                visibleIds: nextVisibleIds,
                selectedIds: &selectedHostIds,
                anchorId: &selectionAnchorHostId
            )
            if workspace.vault.hosts.isEmpty && isSelectionMode {
                exitSelectionMode()
            }
        }
        .onChange(of: viewMode) { _, _ in
            draggingEntryId = nil
        }
        .onDisappear {
            draggingEntryId = nil
            toastDismissTask?.cancel()
            toastDismissTask = nil
        }
        .alert(
            "确定删除已选的 \(deletionImpact.hostCount) 台主机？",
            isPresented: $isBatchDeleteConfirmPresented
        ) {
            Button("取消", role: .cancel) {}
            Button("删除", role: .destructive) {
                let idsToDelete = activeSelectedIds
                Task { await batchDeleteHosts(ids: idsToDelete) }
            }
        } message: {
            Text(batchDeleteWarningMessage(for: deletionImpact))
        }
        .sheet(isPresented: $isCreatingHost) {
            HostEditorSheet(
                host: nil,
                workspace: workspace,
                palette: palette
            )
            .dismissSheetOnOutsideClick()
        }
        .sheet(item: $editingHost) { host in
            HostEditorSheet(
                host: host,
                workspace: workspace,
                palette: palette
            )
            .dismissSheetOnOutsideClick()
        }
        .sheet(isPresented: $isImportSheetPresented) {
            SSHConfigImportSheet(workspace: workspace, palette: palette)
                .dismissSheetOnOutsideClick()
        }
        .sheet(isPresented: $isNewGroupSheetPresented) {
            newGroupSheet
                .dismissSheetOnOutsideClick()
        }
    }

    @ViewBuilder
    private func reorderableEntry<Content: View>(
        _ entryId: VaultDisplayItemID,
        @ViewBuilder content: () -> Content
    ) -> some View {
        if isSelectionMode {
            content()
        } else {
            content()
                .opacity(draggingEntryId == entryId ? 0.45 : 1.0)
                .onDrag {
                    draggingEntryId = entryId
                    return NSItemProvider(object: entryId.dragPayload as NSString)
                }
                .onDrop(
                    of: [.text],
                    delegate: VaultEntryReorderDropDelegate(
                        targetEntryId: entryId,
                        draggingEntryId: $draggingEntryId,
                        vault: workspace.vault
                    )
                )
        }
    }

    // MARK: - Actions

    private func enterSelectionMode(preselecting hostId: UUID? = nil) {
        draggingEntryId = nil
        isLocalTerminalSelected = false
        selectedHostId = nil
        withAnimation(.snappy(duration: 0.2)) {
            isSelectionMode = true
        }
        if let hostId {
            selectedHostIds.insert(hostId)
            selectionAnchorHostId = hostId
        }
    }

    private func exitSelectionMode() {
        withAnimation(.snappy(duration: 0.2)) {
            isSelectionMode = false
        }
        selectedHostIds.removeAll()
        selectionAnchorHostId = nil
        moveSelectedHostsToNewGroup = false
    }

    private func handleHostClick(_ hostId: UUID, visibleHostIds: [UUID]) {
        draggingEntryId = nil
        isLocalTerminalSelected = false
        let modifiers = NSEvent.modifierFlags.intersection([.command, .shift])

        if isSelectionMode {
            BatchSelectionReducer.applyClick(
                id: hostId,
                in: visibleHostIds,
                selectedIds: &selectedHostIds,
                anchorId: &selectionAnchorHostId,
                shiftPressed: modifiers.contains(.shift)
            )
            return
        }

        if modifiers.contains(.command) || modifiers.contains(.shift) {
            if let previousId = selectedHostId, visibleHostIds.contains(previousId) {
                selectedHostIds.insert(previousId)
                selectionAnchorHostId = previousId
            }
            selectedHostId = nil
            withAnimation(.snappy(duration: 0.2)) {
                isSelectionMode = true
            }
            BatchSelectionReducer.applyClick(
                id: hostId,
                in: visibleHostIds,
                selectedIds: &selectedHostIds,
                anchorId: &selectionAnchorHostId,
                shiftPressed: modifiers.contains(.shift)
            )
            return
        }

        selectedHostId = hostId
    }

    private func selectHost(_ hostId: UUID) {
        draggingEntryId = nil
        isLocalTerminalSelected = false
        selectedHostId = hostId
    }

    private func selectLocalTerminal() {
        guard !isSelectionMode else { return }
        draggingEntryId = nil
        selectedHostId = nil
        isLocalTerminalSelected = true
    }

    private func openLocalTerminal() {
        guard !isSelectionMode else { return }
        selectLocalTerminal()
        workspace.openLocalShell()
    }

    private func hideLocalTerminalCard() {
        isLocalTerminalSelected = false
        workspace.vault.settings.showLocalTerminalCard = false
        try? workspace.vault.saveNow()
    }

    private func toggleFavorite(_ host: TermFlowCore.Host) {
        var updated = host
        updated.isFavorite.toggle()
        workspace.vault.upsertHost(updated)
    }

    private func connect(_ host: TermFlowCore.Host) {
        guard !isSelectionMode else { return }
        selectHost(host.id)
        workspace.connectToHost(host)
    }

    private func openSFTP(_ host: TermFlowCore.Host) {
        selectHost(host.id)
        workspace.openSFTP(for: host)
    }

    private func edit(_ host: TermFlowCore.Host) {
        selectHost(host.id)
        editingHost = host
    }

    private func canCopyPassword(for host: TermFlowCore.Host) -> Bool {
        host.authMethod == .password && !(host.passwordSecretId?.isEmpty ?? true)
    }

    private func copyPassword(for host: TermFlowCore.Host) {
        switch HostEditorSheet.loadExistingPassword(for: host, secrets: workspace.vault.secrets) {
        case .loaded(let password):
            let pasteboard = NSPasteboard.general
            pasteboard.clearContents()
            pasteboard.setString(password, forType: .string)
            showToast("已复制「\(host.label)」的密码")
        case .unavailable, .none:
            showToast("未能读取「\(host.label)」的密码", isError: true)
        }
    }

    private func showToast(_ message: String, isError: Bool = false) {
        toastDismissTask?.cancel()
        toastIsError = isError
        toastMessage = message
        toastDismissTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 2_200_000_000)
            guard !Task.isCancelled else { return }
            toastMessage = nil
        }
    }

    private func delete(_ host: TermFlowCore.Host) {
        if selectedHostId == host.id {
            selectedHostId = nil
        }
        selectedHostIds.remove(host.id)
        Task { await workspace.deleteHost(id: host.id) }
    }

    private func batchDeleteHosts(ids: Set<UUID>) async {
        guard !ids.isEmpty else { return }
        if let selectedHostId, ids.contains(selectedHostId) {
            self.selectedHostId = nil
        }
        await workspace.deleteHosts(ids: ids)
        selectedHostIds.subtract(ids)
        if selectionAnchorHostId.map({ ids.contains($0) }) == true {
            selectionAnchorHostId = nil
        }
        if filteredHosts.isEmpty {
            exitSelectionMode()
        }
    }

    private func batchDeleteWarningMessage(for impact: VaultStore.HostDeletionImpact) -> String {
        var details: [String] = []
        if impact.affectedPortForwardCount > 0 {
            details.append("将同时停止并移除 \(impact.affectedPortForwardCount) 条关联端口转发")
        }
        if impact.affectedJumpHostDependentCount > 0 {
            details.append("清除 \(impact.affectedJumpHostDependentCount) 台其他主机的跳板机引用")
        }
        if details.isEmpty {
            return "删除后无法恢复。"
        }
        return details.joined(separator: "，并") + "。删除后无法恢复。"
    }

    // MARK: - Compact Single-Row Header Bar

    private func singleRowHeaderBar(hasHosts: Bool) -> some View {
        HStack(spacing: 12) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    TermFlowPillButton(
                        title: "全部 (\(workspace.vault.hosts.count))",
                        icon: "tray.full",
                        isActive: selectedGroupFilter == .all,
                        palette: palette
                    ) {
                        selectedGroupFilter = .all
                    }

                    TermFlowPillButton(
                        title: "收藏",
                        icon: "star.fill",
                        isActive: selectedGroupFilter == .favorites,
                        palette: palette
                    ) {
                        selectedGroupFilter = .favorites
                    }

                    ForEach(workspace.vault.groups.sorted(by: { $0.sortOrder < $1.sortOrder })) { group in
                        TermFlowPillButton(
                            title: group.name,
                            icon: group.icon,
                            isActive: selectedGroupFilter == .group(group.id),
                            palette: palette
                        ) {
                            selectedGroupFilter = .group(group.id)
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            HStack(spacing: 8) {
                if hasHosts || isSelectionMode {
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
                        help: isSelectionMode ? "退出批量管理 (Esc)" : "批量选择主机"
                    ) {
                        if isSelectionMode {
                            exitSelectionMode()
                        } else {
                            enterSelectionMode()
                        }
                    }
                }

                viewModeToggle

                moreActionsMenu

                TermFlowIconButton(
                    icon: "plus",
                    size: 28,
                    iconSize: 12.5,
                    cornerRadius: 7,
                    foreground: palette.textSecondary,
                    hoverForeground: palette.textPrimary,
                    background: palette.surfaceBg,
                    hoverBackground: palette.surfaceHover,
                    palette: palette,
                    help: "新建主机"
                ) {
                    isCreatingHost = true
                }
            }
            .fixedSize()
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
    }

    private var viewModeToggle: some View {
        HStack(spacing: 2) {
            viewModeSegment(mode: .grid, icon: "square.grid.2x2", help: "网格视图")
            viewModeSegment(mode: .list, icon: "list.bullet", help: "列表视图")
        }
        .padding(3)
        .background(palette.inputBg, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    private func viewModeSegment(mode: HostViewMode, icon: String, help: String) -> some View {
        let isActive = viewMode == mode
        return Button {
            viewMode = mode
        } label: {
            Image(systemName: icon)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(isActive ? palette.textPrimary : palette.textSecondary)
                .frame(width: 26, height: 22)
                .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                .background(
                    (isActive ? palette.surfaceBg : Color.clear),
                    in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                )
        }
        .buttonStyle(.termFlowFlat)
        .help(help)
    }

    private var moreActionsMenu: some View {
        Menu {
            Button {
                newGroupName = ""
                moveSelectedHostsToNewGroup = false
                isNewGroupSheetPresented = true
            } label: {
                Label("新建分组", systemImage: "folder.badge.plus")
            }

            Button {
                isImportSheetPresented = true
            } label: {
                Label("导入 ~/.ssh/config", systemImage: "square.and.arrow.down")
            }

            Divider()

            Button {
                workspace.vault.settings.showHostAddress.toggle()
                workspace.vault.scheduleSave()
            } label: {
                Label(
                    workspace.vault.settings.showHostAddress ? "隐藏主机 IP 地址" : "显示主机 IP 地址",
                    systemImage: workspace.vault.settings.showHostAddress ? "eye.slash" : "eye"
                )
            }

            Button {
                workspace.vault.settings.showLocalTerminalCard.toggle()
                workspace.vault.scheduleSave()
            } label: {
                Label(
                    workspace.vault.settings.showLocalTerminalCard ? "隐藏本地终端卡片" : "显示本地终端卡片",
                    systemImage: "terminal"
                )
            }
        } label: {
            Image(systemName: "ellipsis")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(isHoveringMoreMenu ? palette.textPrimary : palette.textSecondary)
                .frame(width: 28, height: 28)
                .contentShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
        }
        .menuStyle(.button)
        .buttonStyle(.termFlowFlat)
        .menuIndicator(.hidden)
        .frame(width: 28, height: 28)
        .background(
            (isHoveringMoreMenu ? palette.surfaceHover : palette.surfaceBg),
            in: RoundedRectangle(cornerRadius: 7, style: .continuous)
        )
        .onHover { isHoveringMoreMenu = $0 }
        .help("更多操作（新建分组、导入配置、显示选项）")
    }

    // MARK: - Empty State & New Group Sheet

    private var emptyState: some View {
        let isFiltered = selectedGroupFilter != .all
        return VStack(spacing: 14) {
            Spacer()
            ZStack {
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(palette.surfaceBg)
                    .frame(width: 56, height: 56)
                Image(systemName: isFiltered ? "tray" : "server.rack")
                    .font(.system(size: 24, weight: .medium))
                    .foregroundStyle(palette.textSecondary)
            }
            VStack(spacing: 4) {
                Text(isFiltered ? "当前分组暂无主机" : "还没有 SSH 主机")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(palette.textPrimary)
                Text(isFiltered ? "切换分组筛选，或新建主机加入该分组" : "添加你的第一台服务器，或直接从 ~/.ssh/config 一键导入")
                    .font(.system(size: 12.5))
                    .foregroundStyle(palette.textSecondary)
            }
            HStack(spacing: 10) {
                TermFlowSecondaryButton("导入 ~/.ssh/config", icon: "square.and.arrow.down", palette: palette) {
                    isImportSheetPresented = true
                }
                if !isFiltered {
                    TermFlowSecondaryButton("载入示例数据", icon: "sparkles", palette: palette) {
                        Task { _ = try? await workspace.loadSampleData() }
                    }
                }
                TermFlowPrimaryButton("新建主机", icon: "plus", palette: palette) {
                    isCreatingHost = true
                }
            }
            .padding(.top, 4)
            Spacer()
        }
        .frame(maxWidth: .infinity)
    }

    private var newGroupSheet: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(moveSelectedHostsToNewGroup ? "新建分组并移入所选主机" : "新建分组")
                    .font(.system(size: 15, weight: .bold))
                    .foregroundStyle(palette.textPrimary)
                Spacer()
                TermFlowIconButton(icon: "xmark", size: 26, iconSize: 11, palette: palette) {
                    moveSelectedHostsToNewGroup = false
                    isNewGroupSheetPresented = false
                }
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 14)
            .background(palette.chromeBar)

            Rectangle().fill(palette.border).frame(height: 1)

            VStack(alignment: .leading, spacing: 10) {
                TermFlowSectionCard(palette: palette) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("分组名称")
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(palette.textSecondary)
                        TermFlowTextField("如：生产环境、家庭 NAS", text: $newGroupName, palette: palette) {
                            createGroupIfValid()
                        }
                    }
                }
            }
            .padding(18)

            Rectangle().fill(palette.border).frame(height: 1)

            HStack(spacing: 10) {
                Spacer()
                TermFlowSecondaryButton("取消", palette: palette) {
                    moveSelectedHostsToNewGroup = false
                    isNewGroupSheetPresented = false
                }
                TermFlowPrimaryButton(
                    moveSelectedHostsToNewGroup ? "创建并移入" : "创建",
                    palette: palette,
                    isDisabled: newGroupName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ) {
                    createGroupIfValid()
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

    private func createGroupIfValid() {
        let trimmed = newGroupName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let group = HostGroup(name: trimmed, sortOrder: workspace.vault.groups.count)
        workspace.vault.upsertGroup(group)
        if moveSelectedHostsToNewGroup {
            let visibleSet = Set(filteredHosts.map(\.id))
            let targets = selectedHostIds.intersection(visibleSet)
            if !targets.isEmpty {
                workspace.vault.moveHosts(ids: targets, toGroupId: group.id)
            }
        }
        moveSelectedHostsToNewGroup = false
        isNewGroupSheetPresented = false
    }
}

// MARK: - Termius Compact Horizontal Host Tile (Grid Mode)

private struct HostTileView: View {
    let host: TermFlowCore.Host
    let groupName: String?
    let showAddress: Bool
    let isSelected: Bool
    let isSelectionMode: Bool
    let isBatchSelected: Bool
    let palette: AppChromePalette
    let onSelect: () -> Void
    let onToggleFavorite: () -> Void
    let onConnect: () -> Void
    let onOpenSFTP: () -> Void
    let onEdit: () -> Void
    let onCopyPassword: (() -> Void)?
    let onStartBatchSelect: () -> Void
    let onDelete: () -> Void

    @State private var isHovered: Bool = false

    private var tileBackground: Color {
        if isSelectionMode && isBatchSelected {
            return palette.accentSoft
        }
        return (isHovered || isSelected) ? palette.surfaceHover : palette.surfaceBg
    }

    private var borderColor: Color {
        (isSelectionMode ? isBatchSelected : isSelected) ? palette.accent : Color.clear
    }

    var body: some View {
        HStack(spacing: 12) {
            TermiusHostBadgeView(host: host, size: 38, cornerRadius: 10)

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 5) {
                    Text(host.label)
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundStyle(palette.textPrimary)
                        .lineLimit(1)

                    if host.isFavorite {
                        Image(systemName: "star.fill")
                            .font(.system(size: 9.5))
                            .foregroundStyle(palette.warning)
                    }

                    if let groupName {
                        Text(groupName)
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(palette.textSecondary)
                            .lineLimit(1)
                            .padding(.horizontal, 5.5)
                            .padding(.vertical, 1.5)
                            .background(
                                palette.canvasBg.opacity(palette.isDark ? 0.65 : 0.85),
                                in: RoundedRectangle(cornerRadius: 4, style: .continuous)
                            )
                    }
                }

                Text(verbatim: TermFlowFormatting.hostSubtitle(host, showAddress: showAddress))
                    .font(.system(size: 11.5, design: .monospaced))
                    .foregroundStyle(palette.textSecondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }

            Spacer(minLength: 4)

            if isSelectionMode {
                TermFlowSelectionCheckbox(
                    isSelected: isBatchSelected,
                    isParentHovered: isHovered,
                    size: 18,
                    palette: palette
                )
            } else if isHovered || isSelected {
                HStack(spacing: 4) {
                    TermFlowIconButton(
                        icon: "folder",
                        size: 26,
                        iconSize: 11.5,
                        hoverBackground: palette.canvasBg.opacity(0.65),
                        palette: palette,
                        help: "打开 SFTP",
                        action: onOpenSFTP
                    )
                    TermFlowIconButton(
                        icon: "pencil",
                        size: 26,
                        iconSize: 11.5,
                        hoverBackground: palette.canvasBg.opacity(0.65),
                        palette: palette,
                        help: "编辑主机",
                        action: onEdit
                    )
                }
                .fixedSize()
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 12)
        .frame(minHeight: 68, alignment: .leading)
        .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(tileBackground)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(borderColor, lineWidth: 1.5)
        )
        .onHover { isHovered = $0 }
        .onInstantClick(single: onSelect, double: {
            if !isSelectionMode {
                onConnect()
            }
        })
        .contextMenu {
            HostContextMenuItems(
                host: host,
                isSelectionMode: isSelectionMode,
                onConnect: onConnect,
                onOpenSFTP: onOpenSFTP,
                onEdit: onEdit,
                onCopyPassword: onCopyPassword,
                onToggleFavorite: onToggleFavorite,
                onStartBatchSelect: onStartBatchSelect,
                onDelete: onDelete
            )
        }
    }
}

// MARK: - High-Density Compact List Row (List Mode)

private struct HostListRowView: View {
    let host: TermFlowCore.Host
    let groupName: String?
    let showAddress: Bool
    let isSelected: Bool
    let isSelectionMode: Bool
    let isBatchSelected: Bool
    let palette: AppChromePalette
    let onSelect: () -> Void
    let onToggleFavorite: () -> Void
    let onConnect: () -> Void
    let onOpenSFTP: () -> Void
    let onEdit: () -> Void
    let onCopyPassword: (() -> Void)?
    let onStartBatchSelect: () -> Void
    let onDelete: () -> Void

    @State private var isHovered: Bool = false

    private var rowBackground: Color {
        if isSelectionMode && isBatchSelected {
            return palette.accentSoft
        }
        return (isHovered || isSelected) ? palette.surfaceHover : palette.surfaceBg
    }

    private var borderColor: Color {
        (isSelectionMode ? isBatchSelected : isSelected) ? palette.accent : Color.clear
    }

    var body: some View {
        HStack(spacing: 12) {
            if isSelectionMode {
                TermFlowSelectionCheckbox(
                    isSelected: isBatchSelected,
                    isParentHovered: isHovered,
                    size: 17,
                    palette: palette
                )
            }

            TermiusHostBadgeView(host: host, size: 30, cornerRadius: 8)

            HStack(spacing: 6) {
                Text(host.label)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(palette.textPrimary)
                    .lineLimit(1)

                if host.isFavorite {
                    Image(systemName: "star.fill")
                        .font(.system(size: 9.5))
                        .foregroundStyle(palette.warning)
                }

                if let groupName {
                    Text(groupName)
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(palette.textSecondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1.5)
                        .background(
                            palette.canvasBg.opacity(palette.isDark ? 0.65 : 0.85),
                            in: RoundedRectangle(cornerRadius: 4, style: .continuous)
                        )
                }
            }
            .frame(minWidth: 150, alignment: .leading)

            Text(verbatim: TermFlowFormatting.hostSubtitle(host, showAddress: showAddress))
                .font(.system(size: 11.5, design: .monospaced))
                .foregroundStyle(palette.textSecondary)
                .lineLimit(1)
                .truncationMode(.middle)

            if !host.tags.isEmpty {
                HStack(spacing: 5) {
                    ForEach(host.tags.prefix(2), id: \.self) { tag in
                        Text(verbatim: "#\(tag)")
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundStyle(palette.textTertiary)
                            .lineLimit(1)
                    }
                }
            }

            Spacer(minLength: 8)

            if !isSelectionMode && (isHovered || isSelected) {
                HostHoverActionsBar(
                    host: host,
                    palette: palette,
                    onConnect: onConnect,
                    onOpenSFTP: onOpenSFTP,
                    onEdit: onEdit,
                    onToggleFavorite: onToggleFavorite,
                    onDelete: onDelete
                )
            }
        }
        .padding(.horizontal, 12)
        .frame(height: 48)
        .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(rowBackground)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(borderColor, lineWidth: 1.5)
        )
        .onHover { isHovered = $0 }
        .onInstantClick(single: onSelect, double: {
            if !isSelectionMode {
                onConnect()
            }
        })
        .contextMenu {
            HostContextMenuItems(
                host: host,
                isSelectionMode: isSelectionMode,
                onConnect: onConnect,
                onOpenSFTP: onOpenSFTP,
                onEdit: onEdit,
                onCopyPassword: onCopyPassword,
                onToggleFavorite: onToggleFavorite,
                onStartBatchSelect: onStartBatchSelect,
                onDelete: onDelete
            )
        }
    }
}

// MARK: - Shared Hover Actions & Context Menu

private struct HostHoverActionsBar: View {
    let host: TermFlowCore.Host
    let palette: AppChromePalette
    let onConnect: () -> Void
    let onOpenSFTP: () -> Void
    let onEdit: () -> Void
    let onToggleFavorite: () -> Void
    let onDelete: () -> Void

    @State private var isConnectHovered: Bool = false

    var body: some View {
        HStack(spacing: 3) {
            Button(action: onConnect) {
                Image(systemName: "play.fill")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(.white)
                    .frame(width: 26, height: 26)
                    .contentShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                    .background(
                        (isConnectHovered ? palette.connectedAccentBright : palette.connectedAccent),
                        in: RoundedRectangle(cornerRadius: 7, style: .continuous)
                    )
            }
            .buttonStyle(.termFlowFlat)
            .onHover { isConnectHovered = $0 }
            .help("连接 SSH 终端")

            TermFlowIconButton(
                icon: "folder",
                size: 26,
                iconSize: 11.5,
                hoverBackground: palette.canvasBg.opacity(0.65),
                palette: palette,
                help: "打开 SFTP"
            ) {
                onOpenSFTP()
            }

            TermFlowIconButton(
                icon: "pencil",
                size: 26,
                iconSize: 11.5,
                hoverBackground: palette.canvasBg.opacity(0.65),
                palette: palette,
                help: "编辑主机"
            ) {
                onEdit()
            }

            TermFlowIconButton(
                icon: host.isFavorite ? "star.fill" : "star",
                size: 26,
                iconSize: 11.5,
                foreground: host.isFavorite ? palette.warning : palette.textSecondary,
                hoverForeground: palette.warning,
                hoverBackground: palette.canvasBg.opacity(0.65),
                palette: palette,
                help: host.isFavorite ? "取消收藏" : "设为收藏"
            ) {
                onToggleFavorite()
            }

            TermFlowIconButton(
                icon: "trash",
                size: 26,
                iconSize: 11.5,
                foreground: palette.textSecondary,
                hoverForeground: palette.danger,
                hoverBackground: palette.danger.opacity(0.15),
                palette: palette,
                help: "删除主机"
            ) {
                onDelete()
            }
        }
    }
}

private struct HostContextMenuItems: View {
    let host: TermFlowCore.Host
    let isSelectionMode: Bool
    let onConnect: () -> Void
    let onOpenSFTP: () -> Void
    let onEdit: () -> Void
    let onCopyPassword: (() -> Void)?
    let onToggleFavorite: () -> Void
    let onStartBatchSelect: () -> Void
    let onDelete: () -> Void

    var body: some View {
        if !isSelectionMode {
            Button {
                onConnect()
            } label: {
                Label("连接终端", systemImage: "terminal")
            }

            Button {
                onOpenSFTP()
            } label: {
                Label("打开 SFTP", systemImage: "folder")
            }

            Divider()
        }

        Button {
            onEdit()
        } label: {
            Label("编辑主机", systemImage: "pencil")
        }

        if let onCopyPassword {
            Button {
                onCopyPassword()
            } label: {
                Label("复制密码", systemImage: "key")
            }
        }

        Button {
            onToggleFavorite()
        } label: {
            Label(host.isFavorite ? "取消收藏" : "设为收藏", systemImage: host.isFavorite ? "star.slash" : "star")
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
            Label("删除主机", systemImage: "trash")
        }
    }
}

// MARK: - Local Terminal Entry (Grid Tile & List Row)

private struct LocalTerminalTileView: View {
    let shellName: String
    let isSelected: Bool
    let isSelectionMode: Bool
    let palette: AppChromePalette
    let onSelect: () -> Void
    let onOpen: () -> Void
    let onHide: () -> Void

    @State private var isHovered: Bool = false

    private var tileBackground: Color {
        (!isSelectionMode && (isHovered || isSelected)) ? palette.surfaceHover : palette.surfaceBg
    }

    var body: some View {
        HStack(spacing: 12) {
            TermiusHostBadgeView(
                style: TermiusHostBadgeStyle(symbol: "terminal.fill", backgroundHex: "#21B568"),
                size: 38,
                cornerRadius: 10
            )

            VStack(alignment: .leading, spacing: 4) {
                Text("本地终端")
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(palette.textPrimary)
                    .lineLimit(1)

                Text(verbatim: "local, \(shellName)")
                    .font(.system(size: 11.5, design: .monospaced))
                    .foregroundStyle(palette.textSecondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }

            Spacer(minLength: 4)

            HStack(spacing: 6) {
                if !isSelectionMode && isHovered {
                    TermFlowIconButton(
                        icon: "eye.slash",
                        size: 24,
                        iconSize: 11,
                        hoverBackground: palette.canvasBg.opacity(0.65),
                        palette: palette,
                        help: "隐藏本地终端",
                        action: onHide
                    )
                }

                Text("⌘T")
                    .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                    .foregroundStyle(palette.textSecondary)
                    .padding(.horizontal, 6.5)
                    .padding(.vertical, 3)
                    .background(
                        palette.canvasBg.opacity(palette.isDark ? 0.65 : 0.85),
                        in: RoundedRectangle(cornerRadius: 5, style: .continuous)
                    )
            }
            .fixedSize()
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 12)
        .frame(minHeight: 68, alignment: .leading)
        .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(tileBackground)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(isSelected ? palette.accent : Color.clear, lineWidth: 1.5)
        )
        .opacity(isSelectionMode ? 0.45 : 1.0)
        .allowsHitTesting(!isSelectionMode)
        .onHover { isHovered = $0 }
        .onInstantClick(single: onSelect, double: onOpen)
        .contextMenu {
            LocalTerminalContextMenuItems(onOpen: onOpen, onHide: onHide)
        }
    }
}

private struct LocalTerminalListRowView: View {
    let shellName: String
    let isSelected: Bool
    let isSelectionMode: Bool
    let palette: AppChromePalette
    let onSelect: () -> Void
    let onOpen: () -> Void
    let onHide: () -> Void

    @State private var isHovered: Bool = false

    private var rowBackground: Color {
        (!isSelectionMode && (isHovered || isSelected)) ? palette.surfaceHover : palette.surfaceBg
    }

    var body: some View {
        HStack(spacing: 12) {
            TermiusHostBadgeView(
                style: TermiusHostBadgeStyle(symbol: "terminal.fill", backgroundHex: "#21B568"),
                size: 30,
                cornerRadius: 8
            )

            Text("本地终端")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(palette.textPrimary)
                .lineLimit(1)
                .frame(minWidth: 150, alignment: .leading)

            Text(verbatim: "local, \(shellName)")
                .font(.system(size: 11.5, design: .monospaced))
                .foregroundStyle(palette.textSecondary)
                .lineLimit(1)
                .truncationMode(.tail)

            Spacer(minLength: 8)

            HStack(spacing: 6) {
                if !isSelectionMode && isHovered {
                    TermFlowIconButton(
                        icon: "eye.slash",
                        size: 24,
                        iconSize: 11,
                        hoverBackground: palette.canvasBg.opacity(0.65),
                        palette: palette,
                        help: "隐藏本地终端",
                        action: onHide
                    )
                }

                Text("⌘T")
                    .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                    .foregroundStyle(palette.textSecondary)
                    .padding(.horizontal, 6.5)
                    .padding(.vertical, 3)
                    .background(
                        palette.canvasBg.opacity(palette.isDark ? 0.65 : 0.85),
                        in: RoundedRectangle(cornerRadius: 5, style: .continuous)
                    )
            }
            .fixedSize()
        }
        .padding(.horizontal, 12)
        .frame(height: 48)
        .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(rowBackground)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(isSelected ? palette.accent : Color.clear, lineWidth: 1.5)
        )
        .opacity(isSelectionMode ? 0.45 : 1.0)
        .allowsHitTesting(!isSelectionMode)
        .onHover { isHovered = $0 }
        .onInstantClick(single: onSelect, double: onOpen)
        .contextMenu {
            LocalTerminalContextMenuItems(onOpen: onOpen, onHide: onHide)
        }
    }
}

private struct LocalTerminalContextMenuItems: View {
    let onOpen: () -> Void
    let onHide: () -> Void

    var body: some View {
        Button {
            onOpen()
        } label: {
            Label("打开本地终端", systemImage: "terminal")
        }

        Divider()

        Button {
            onHide()
        } label: {
            Label("隐藏本地终端", systemImage: "eye.slash")
        }
    }
}

// MARK: - Vault Entry Drag-and-Drop Reordering

private struct VaultEntryReorderDropDelegate: DropDelegate {
    let targetEntryId: VaultDisplayItemID
    @Binding var draggingEntryId: VaultDisplayItemID?
    let vault: VaultStore

    func dropEntered(info: DropInfo) {
        guard let draggedId = draggingEntryId, draggedId != targetEntryId else { return }
        withAnimation(.snappy(duration: 0.2)) {
            vault.moveVaultEntry(draggedId, toTargetId: targetEntryId)
        }
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        DropProposal(operation: .move)
    }

    func performDrop(info: DropInfo) -> Bool {
        draggingEntryId = nil
        try? vault.saveNow()
        return true
    }
}
