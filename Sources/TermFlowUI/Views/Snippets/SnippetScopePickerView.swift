import SwiftUI
import TermFlowCore

// MARK: - Snippet Scope Picker (Global / Selected + Group/Host/Local Reverse Exclusion)

public struct SnippetScopePickerView: View {
    @Binding public var scope: SnippetScope
    public let groups: [HostGroup]
    public let hosts: [TermFlowCore.Host]
    public let palette: AppChromePalette

    @State private var filterQuery: String = ""
    @State private var expandedGroupIds: Set<UUID> = []
    @State private var didInitializeExpansion: Bool = false

    public init(
        scope: Binding<SnippetScope>,
        groups: [HostGroup],
        hosts: [TermFlowCore.Host],
        palette: AppChromePalette
    ) {
        self._scope = scope
        self.groups = groups
        self.hosts = hosts
        self.palette = palette
    }

    private var sortedGroups: [HostGroup] {
        groups.sorted {
            if $0.sortOrder != $1.sortOrder { return $0.sortOrder < $1.sortOrder }
            return $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
        }
    }

    private var sortedHosts: [TermFlowCore.Host] {
        hosts.sorted(by: TermFlowCore.Host.displaySort)
    }

    private var normalizedQuery: String {
        filterQuery.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var ungroupedHosts: [TermFlowCore.Host] {
        let validGroupIds = Set(groups.map(\.id))
        let base = sortedHosts.filter { host in
            guard let gid = host.groupId else { return true }
            return !validGroupIds.contains(gid)
        }
        return filterHosts(base)
    }

    private func memberHosts(in group: HostGroup) -> [TermFlowCore.Host] {
        sortedHosts.filter { $0.groupId == group.id }
    }

    private func filterHosts(_ list: [TermFlowCore.Host]) -> [TermFlowCore.Host] {
        guard !normalizedQuery.isEmpty else { return list }
        return list.filter { host in
            host.label.localizedCaseInsensitiveContains(normalizedQuery)
                || host.hostname.localizedCaseInsensitiveContains(normalizedQuery)
                || host.tags.contains(where: { $0.localizedCaseInsensitiveContains(normalizedQuery) })
        }
    }

    private var visibleGroups: [(group: HostGroup, allMembers: [TermFlowCore.Host], visibleMembers: [TermFlowCore.Host])] {
        sortedGroups.compactMap { group in
            let allMembers = memberHosts(in: group)
            guard !normalizedQuery.isEmpty else {
                return (group, allMembers, allMembers)
            }
            let groupMatches = group.name.localizedCaseInsensitiveContains(normalizedQuery)
            let matchedMembers = groupMatches ? allMembers : filterHosts(allMembers)
            if groupMatches || !matchedMembers.isEmpty {
                return (group, allMembers, matchedMembers)
            }
            return nil
        }
    }

    private var showLocalRow: Bool {
        normalizedQuery.isEmpty
            || "本地终端 local shell".localizedCaseInsensitiveContains(normalizedQuery)
    }

    private var statusSummary: String {
        if let badge = scope.summaryBadgeText(hosts: hosts, groups: groups) {
            return badge
        }
        return "全部主机与本地终端"
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            // Mode segmented control + concise status
            HStack(spacing: 10) {
                HStack(spacing: 3) {
                    modeSegmentButton(
                        title: "所有主机",
                        icon: "globe",
                        isActive: scope.mode == .all
                    ) {
                        scope.switchMode(to: .all)
                    }
                    modeSegmentButton(
                        title: "指定范围",
                        icon: "checklist",
                        isActive: scope.mode == .selected
                    ) {
                        scope.switchMode(to: .selected)
                    }
                }
                .padding(3)
                .background(palette.inputBg, in: RoundedRectangle(cornerRadius: 8, style: .continuous))

                Spacer(minLength: 6)

                TermFlowBadge(
                    statusSummary,
                    tint: scope.isUnboundSelected
                        ? palette.warning
                        : (scope.mode == .selected ? palette.accent : palette.textSecondary)
                )
            }

            if hosts.count + groups.count > 4 {
                TermFlowTextField(
                    "筛选主机或分组…",
                    text: $filterQuery,
                    palette: palette,
                    leadingIcon: "magnifyingglass"
                )
            }

            // Tree list: Local Terminal + Groups (tri-state) + Ungrouped Hosts
            ScrollView {
                VStack(alignment: .leading, spacing: 4) {
                    if showLocalRow {
                        localTerminalRow
                    }

                    ForEach(visibleGroups, id: \.group.id) { entry in
                        groupSection(
                            group: entry.group,
                            allMembers: entry.allMembers,
                            visibleMembers: entry.visibleMembers
                        )
                    }

                    if !ungroupedHosts.isEmpty {
                        if !visibleGroups.isEmpty {
                            Text("未分组主机")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(palette.textTertiary)
                                .padding(.horizontal, 6)
                                .padding(.top, 6)
                                .padding(.bottom, 2)
                        }
                        ForEach(ungroupedHosts) { host in
                            hostRow(host: host, indented: false)
                        }
                    }

                    if !showLocalRow && visibleGroups.isEmpty && ungroupedHosts.isEmpty {
                        Text("未找到匹配的主机或分组")
                            .font(.system(size: 12))
                            .foregroundStyle(palette.textTertiary)
                            .frame(maxWidth: .infinity, alignment: .center)
                            .padding(.vertical, 16)
                    }
                }
                .padding(6)
            }
            .frame(minHeight: 116, maxHeight: 210)
            .background(palette.inputBg, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(palette.border, lineWidth: 1)
            )
        }
        .onAppear {
            guard !didInitializeExpansion else { return }
            didInitializeExpansion = true
            // Auto-expand groups with partial selection or when host count is small.
            var initial: Set<UUID> = []
            for group in groups {
                let memberIds = hosts.filter { $0.groupId == group.id }.map(\.id)
                let state = scope.groupSelectionState(groupId: group.id, memberHostIds: memberIds)
                if state == .partial || hosts.count <= 10 {
                    initial.insert(group.id)
                }
            }
            expandedGroupIds = initial
        }
    }

    private func modeSegmentButton(
        title: String,
        icon: String,
        isActive: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Image(systemName: icon)
                    .font(.system(size: 10.5, weight: .semibold))
                Text(title)
                    .font(.system(size: 12, weight: isActive ? .semibold : .medium))
            }
            .foregroundStyle(isActive ? palette.accent : palette.textSecondary)
            .padding(.horizontal, 11)
            .frame(height: 25)
            .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(isActive ? palette.accentSoft : .clear)
            )
        }
        .buttonStyle(.termFlowFlat)
    }

    private var localTerminalRow: some View {
        let isEnabled = scope.isApplicable(to: .local)
        return Button {
            scope.setLocalEnabled(!isEnabled)
        } label: {
            HStack(spacing: 8) {
                ScopeTriStateCheckbox(
                    state: isEnabled ? .all : .none,
                    palette: palette
                )
                Image(systemName: "terminal")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(isEnabled ? palette.accent : palette.textTertiary)
                    .frame(width: 16)
                Text("本地终端")
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(isEnabled ? palette.textPrimary : palette.textSecondary)
                Spacer(minLength: 6)
                if scope.mode == .all && !isEnabled {
                    TermFlowBadge("已排除", tint: palette.textTertiary)
                } else if scope.mode == .selected && isEnabled {
                    TermFlowBadge("专属", tint: palette.accent)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        }
        .buttonStyle(ScopeRowHoverButtonStyle(palette: palette))
    }

    @ViewBuilder
    private func groupSection(
        group: HostGroup,
        allMembers: [TermFlowCore.Host],
        visibleMembers: [TermFlowCore.Host]
    ) -> some View {
        let memberIds = allMembers.map(\.id)
        let selectionState = scope.groupSelectionState(groupId: group.id, memberHostIds: memberIds)
        let isExpanded = !normalizedQuery.isEmpty || expandedGroupIds.contains(group.id)
        let enabledCount = allMembers.filter { scope.isApplicable(to: .host(id: $0.id, groupId: group.id)) }.count

        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                Button {
                    let nextEnabled = (selectionState != .all)
                    scope.setGroupEnabled(nextEnabled, groupId: group.id, memberHostIds: memberIds)
                } label: {
                    ScopeTriStateCheckbox(state: selectionState, palette: palette)
                }
                .buttonStyle(.termFlowFlat)

                Button {
                    if !allMembers.isEmpty {
                        if expandedGroupIds.contains(group.id) {
                            expandedGroupIds.remove(group.id)
                        } else {
                            expandedGroupIds.insert(group.id)
                        }
                    } else {
                        let nextEnabled = (selectionState != .all)
                        scope.setGroupEnabled(nextEnabled, groupId: group.id, memberHostIds: memberIds)
                    }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: allMembers.isEmpty ? "folder" : (isExpanded ? "chevron.down" : "chevron.right"))
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(palette.textTertiary)
                            .frame(width: 12)

                        Image(systemName: group.icon.isEmpty ? "folder.fill" : group.icon)
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(selectionState == .none ? palette.textTertiary : palette.accent)
                            .frame(width: 15)

                        Text(group.name)
                            .font(.system(size: 12.5, weight: .semibold))
                            .foregroundStyle(selectionState == .none ? palette.textSecondary : palette.textPrimary)
                            .lineLimit(1)

                        Spacer(minLength: 4)

                        if allMembers.isEmpty {
                            Text(selectionState == .all ? "整组" : "空分组")
                                .font(.system(size: 10.5))
                                .foregroundStyle(palette.textTertiary)
                        } else {
                            Text("\(enabledCount)/\(allMembers.count)")
                                .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                                .foregroundStyle(
                                    selectionState == .partial
                                        ? palette.accent
                                        : palette.textTertiary
                                )
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.termFlowFlat)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5.5)
            .background(
                palette.surfaceBg.opacity(palette.isDark ? 0.45 : 0.65),
                in: RoundedRectangle(cornerRadius: 6, style: .continuous)
            )

            if isExpanded && !visibleMembers.isEmpty {
                ForEach(visibleMembers) { host in
                    hostRow(host: host, indented: true)
                }
            }
        }
    }

    private func hostRow(host: TermFlowCore.Host, indented: Bool) -> some View {
        let isEnabled = scope.isApplicable(to: .host(id: host.id, groupId: host.groupId))
        let bindingKind = scope.hostBindingKind(hostId: host.id, groupId: host.groupId)

        return Button {
            scope.setEnabled(!isEnabled, forHostId: host.id, groupId: host.groupId)
        } label: {
            HStack(spacing: 8) {
                ScopeTriStateCheckbox(
                    state: isEnabled ? .all : .none,
                    palette: palette
                )

                Text(host.label)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(isEnabled ? palette.textPrimary : palette.textSecondary)
                    .lineLimit(1)

                Text(verbatim: host.hostname)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(palette.textTertiary)
                    .lineLimit(1)
                    .truncationMode(.middle)

                Spacer(minLength: 4)

                if bindingKind == .excluded {
                    TermFlowBadge("已排除", tint: palette.textTertiary)
                }
            }
            .padding(.leading, indented ? 28 : 8)
            .padding(.trailing, 8)
            .padding(.vertical, 5)
            .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        }
        .buttonStyle(ScopeRowHoverButtonStyle(palette: palette))
    }
}

// MARK: - Tri-State Checkbox & Hover Style

internal struct ScopeTriStateCheckbox: View {
    let state: SnippetGroupSelectionState
    let palette: AppChromePalette
    var size: CGFloat = 15

    var body: some View {
        let isFilled = (state != .none)
        ZStack {
            RoundedRectangle(cornerRadius: 4, style: .continuous)
                .fill(isFilled ? palette.accent : Color.clear)
                .frame(width: size, height: size)
            RoundedRectangle(cornerRadius: 4, style: .continuous)
                .strokeBorder(
                    isFilled ? palette.accent : palette.borderStrong,
                    lineWidth: 1.2
                )
                .frame(width: size, height: size)
            if state == .all {
                Image(systemName: "checkmark")
                    .font(.system(size: size * 0.56, weight: .bold))
                    .foregroundStyle(.white)
            } else if state == .partial {
                Image(systemName: "minus")
                    .font(.system(size: size * 0.58, weight: .bold))
                    .foregroundStyle(.white)
            }
        }
        .frame(width: size, height: size)
    }
}

internal struct ScopeRowHoverButtonStyle: ButtonStyle {
    let palette: AppChromePalette

    func makeBody(configuration: Configuration) -> some View {
        ScopeRowHoverContainer(
            configuration: configuration,
            palette: palette
        )
    }

    private struct ScopeRowHoverContainer: View {
        let configuration: Configuration
        let palette: AppChromePalette
        @State private var isHovered: Bool = false

        var body: some View {
            configuration.label
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(
                            configuration.isPressed
                                ? palette.surfaceHover
                                : (isHovered ? palette.surfaceHover.opacity(0.7) : .clear)
                        )
                )
                .onHover { isHovered = $0 }
        }
    }
}
