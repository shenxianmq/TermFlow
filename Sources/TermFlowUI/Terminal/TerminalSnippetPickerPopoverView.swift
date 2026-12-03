import SwiftUI
import TermFlowCore

// MARK: - Pure Filtering & Grouping Helper

public struct SnippetCategoryOption: Identifiable, Hashable, Sendable {
    public var id: String { name }
    public let name: String
    public let count: Int

    public init(name: String, count: Int) {
        self.name = name
        self.count = count
    }
}

public enum SnippetSubCategoryFilter: Hashable, Sendable {
    case all
    case folder(String)
    case ungrouped
}

public struct SnippetSubCategoryOption: Identifiable, Hashable, Sendable {
    public var id: SnippetSubCategoryFilter { filter }
    public let filter: SnippetSubCategoryFilter
    public let title: String
    public let count: Int

    public init(filter: SnippetSubCategoryFilter, title: String, count: Int) {
        self.filter = filter
        self.title = title
        self.count = count
    }
}

public enum SnippetPickerFilter {
    public static let allCategory = "全部"
    public static let fallbackCategory = "未分组"
    public static let ungroupedSubCategoryTitle = "未归类"

    public static func normalizedCategory(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? fallbackCategory : trimmed
    }

    public static func normalizedSubCategory(_ raw: String?) -> String? {
        Snippet.normalizeSubCategory(raw)
    }

    public static func scopedSnippets(
        _ snippets: [Snippet],
        context: SnippetTargetContext?,
        includeAllScopes: Bool
    ) -> [Snippet] {
        guard let context, !includeAllScopes else {
            return snippets
        }
        return snippets.filter { $0.scope.isApplicable(to: context) }
    }

    public static func categories(for snippets: [Snippet]) -> [SnippetCategoryOption] {
        var counts: [String: Int] = [:]
        for snippet in snippets {
            let key = normalizedCategory(snippet.category)
            counts[key, default: 0] += 1
        }
        let sortedGroups = counts.keys
            .sorted { lhs, rhs in
                if lhs == fallbackCategory { return false }
                if rhs == fallbackCategory { return true }
                return lhs.localizedCaseInsensitiveCompare(rhs) == .orderedAscending
            }
            .map { SnippetCategoryOption(name: $0, count: counts[$0] ?? 0) }
        return [SnippetCategoryOption(name: allCategory, count: snippets.count)] + sortedGroups
    }

    public static func existingSubCategories(for snippets: [Snippet], in category: String) -> [String] {
        let target = normalizedCategory(category)
        var names = Set<String>()
        for snippet in snippets where normalizedCategory(snippet.category) == target {
            if let sub = normalizedSubCategory(snippet.subCategory) {
                names.insert(sub)
            }
        }
        return names.sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
    }

    public static func subCategories(for snippets: [Snippet], in category: String) -> [SnippetSubCategoryOption] {
        guard category != allCategory else { return [] }
        let target = normalizedCategory(category)
        let inCategory = snippets.filter { normalizedCategory($0.category) == target }
        guard !inCategory.isEmpty else { return [] }

        var folderCounts: [String: Int] = [:]
        var directCount = 0
        for snippet in inCategory {
            if let sub = normalizedSubCategory(snippet.subCategory) {
                folderCounts[sub, default: 0] += 1
            } else {
                directCount += 1
            }
        }
        guard !folderCounts.isEmpty else { return [] }

        var options: [SnippetSubCategoryOption] = [
            SnippetSubCategoryOption(filter: .all, title: allCategory, count: inCategory.count)
        ]
        let sortedFolders = folderCounts.keys.sorted {
            $0.localizedCaseInsensitiveCompare($1) == .orderedAscending
        }
        for name in sortedFolders {
            options.append(SnippetSubCategoryOption(
                filter: .folder(name),
                title: name,
                count: folderCounts[name] ?? 0
            ))
        }
        if directCount > 0 {
            options.append(SnippetSubCategoryOption(
                filter: .ungrouped,
                title: ungroupedSubCategoryTitle,
                count: directCount
            ))
        }
        return options
    }

    public static func filter(
        snippets: [Snippet],
        category: String,
        subCategory: SnippetSubCategoryFilter = .all,
        query: String,
        context: SnippetTargetContext? = nil,
        includeAllScopes: Bool = false,
        matcher: SnippetMatcher = SnippetMatcher()
    ) -> [Snippet] {
        let scoped = scopedSnippets(snippets, context: context, includeAllScopes: includeAllScopes)
        let categoryScoped: [Snippet]
        if category == allCategory {
            categoryScoped = scoped
        } else {
            categoryScoped = scoped.filter { normalizedCategory($0.category) == category }
        }

        let base: [Snippet]
        if category == allCategory {
            base = categoryScoped
        } else {
            switch subCategory {
            case .all:
                base = categoryScoped
            case .folder(let folderName):
                base = categoryScoped.filter { normalizedSubCategory($0.subCategory) == folderName }
            case .ungrouped:
                base = categoryScoped.filter { normalizedSubCategory($0.subCategory) == nil }
            }
        }

        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return base.sorted { lhs, rhs in
                if let context {
                    let lDed = lhs.scope.isDedicated(to: context)
                    let rDed = rhs.scope.isDedicated(to: context)
                    if lDed != rDed { return lDed && !rDed }
                    if includeAllScopes {
                        let lApp = lhs.scope.isApplicable(to: context)
                        let rApp = rhs.scope.isApplicable(to: context)
                        if lApp != rApp { return lApp && !rApp }
                    }
                }
                if lhs.usageCount != rhs.usageCount {
                    return lhs.usageCount > rhs.usageCount
                }
                return lhs.label.localizedCaseInsensitiveCompare(rhs.label) == .orderedAscending
            }
        }

        let matched = matcher.match(
            query: trimmed,
            in: base,
            limit: max(base.count, 100)
        ).map(\.snippet)

        var seen = Set(matched.map(\.id))
        let metadataMatches = base.filter { snippet in
            guard !seen.contains(snippet.id) else { return false }
            let categoryMatches = normalizedCategory(snippet.category).localizedCaseInsensitiveContains(trimmed)
            let subCategoryMatches = normalizedSubCategory(snippet.subCategory)?.localizedCaseInsensitiveContains(trimmed) ?? false
            let pathMatches = snippet.categoryDisplayPath.localizedCaseInsensitiveContains(trimmed)
            let tagMatches = snippet.tags.contains { $0.localizedCaseInsensitiveContains(trimmed) }
            if categoryMatches || subCategoryMatches || pathMatches || tagMatches {
                seen.insert(snippet.id)
                return true
            }
            return false
        }.sorted { lhs, rhs in
            if lhs.usageCount != rhs.usageCount {
                return lhs.usageCount > rhs.usageCount
            }
            return lhs.label.localizedCaseInsensitiveCompare(rhs.label) == .orderedAscending
        }

        let combined = matched + metadataMatches
        guard let context else { return combined }

        // 2.A: Prioritize dedicated snippets for current context while preserving match relevance order.
        let dedicated = combined.filter { $0.scope.isDedicated(to: context) }
        let applicableOthers = combined.filter { !$0.scope.isDedicated(to: context) && $0.scope.isApplicable(to: context) }
        let nonApplicable = combined.filter { !$0.scope.isApplicable(to: context) }
        return dedicated + applicableOthers + nonApplicable
    }
}

// MARK: - Terminal Toolbar Snippet Picker Popover

public struct TerminalSnippetPickerPopoverView: View {
    @ObservedObject public var workspace: AppWorkspaceViewModel
    public let context: SnippetTargetContext?
    public let targetDisplayName: String?
    public let palette: AppChromePalette
    public let onSelectSnippet: (Snippet, Bool) -> Void
    public let onClose: () -> Void

    @State private var searchQuery: String = ""
    @State private var selectedCategory: String = SnippetPickerFilter.allCategory
    @State private var selectedSubCategory: SnippetSubCategoryFilter = .all
    @State private var showAllScopes: Bool = false
    @State private var selectedIndex: Int = 0
    @State private var keyboardScrollToken: Int = 0
    @State private var hoveredSnippetId: UUID?
    @FocusState private var isSearchFocused: Bool

    public init(
        workspace: AppWorkspaceViewModel,
        context: SnippetTargetContext? = nil,
        targetDisplayName: String? = nil,
        palette: AppChromePalette,
        onSelectSnippet: @escaping (Snippet, Bool) -> Void,
        onClose: @escaping () -> Void
    ) {
        self.workspace = workspace
        self.context = context
        self.targetDisplayName = targetDisplayName
        self.palette = palette
        self.onSelectSnippet = onSelectSnippet
        self.onClose = onClose
    }

    private var effectiveContext: SnippetTargetContext? {
        context ?? workspace.activeTerminalSnippetContext
    }

    private var resolvedTargetName: String {
        if let targetDisplayName, !targetDisplayName.isEmpty {
            return targetDisplayName
        }
        guard let effectiveContext else { return "全部" }
        switch effectiveContext {
        case .local:
            return "本地终端"
        case .host(let id, _):
            return workspace.vault.hosts.first(where: { $0.id == id })?.label ?? "当前主机"
        }
    }

    private var scopedBaseSnippets: [Snippet] {
        SnippetPickerFilter.scopedSnippets(
            workspace.vault.snippets,
            context: effectiveContext,
            includeAllScopes: showAllScopes
        )
    }

    private var applicableCount: Int {
        guard let effectiveContext else { return workspace.vault.snippets.count }
        return workspace.vault.snippets.filter { $0.scope.isApplicable(to: effectiveContext) }.count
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
            context: effectiveContext,
            includeAllScopes: showAllScopes
        )
    }

    private var hasMatchesInCurrentCategory: Bool {
        guard effectiveCategory != SnippetPickerFilter.allCategory,
              effectiveSubCategory != .all else { return false }
        let trimmed = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        return !SnippetPickerFilter.filter(
            snippets: workspace.vault.snippets,
            category: effectiveCategory,
            subCategory: .all,
            query: trimmed,
            context: effectiveContext,
            includeAllScopes: showAllScopes
        ).isEmpty
    }

    private var hasMatchesInAllCategories: Bool {
        guard effectiveCategory != SnippetPickerFilter.allCategory else { return false }
        let trimmed = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        return !SnippetPickerFilter.filter(
            snippets: workspace.vault.snippets,
            category: SnippetPickerFilter.allCategory,
            subCategory: .all,
            query: trimmed,
            context: effectiveContext,
            includeAllScopes: showAllScopes
        ).isEmpty
    }

    private var hasMatchesInAllScopes: Bool {
        guard !showAllScopes, effectiveContext != nil else { return false }
        return !SnippetPickerFilter.filter(
            snippets: workspace.vault.snippets,
            category: SnippetPickerFilter.allCategory,
            subCategory: .all,
            query: searchQuery,
            context: effectiveContext,
            includeAllScopes: true
        ).isEmpty
    }

    public var body: some View {
        let categories = categoryOptions
        let activeCategory = effectiveCategory
        let subCategories = subCategoryOptions
        let activeSubCategory = effectiveSubCategory
        let snippets = filteredSnippets

        VStack(alignment: .leading, spacing: 0) {
            // Search bar
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(isSearchFocused ? palette.focusBorder : palette.textSecondary)

                TextField("搜索代码片段名称、命令或标签…", text: $searchQuery)
                    .textFieldStyle(.plain)
                    .focusEffectDisabled()
                    .focused($isSearchFocused)
                    .font(.system(size: 12.5))
                    .foregroundStyle(palette.textPrimary)
                    .onSubmit {
                        submitSelectedSnippet(from: snippets)
                    }

                if !searchQuery.isEmpty {
                    Button {
                        searchQuery = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 12))
                            .foregroundStyle(palette.textTertiary)
                    }
                    .buttonStyle(.termFlowFlat)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7.5)
            .background(palette.inputBg, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(
                        isSearchFocused ? palette.focusBorder : palette.border,
                        lineWidth: isSearchFocused ? 1.2 : 1
                    )
            )
            .padding(.horizontal, 12)
            .padding(.top, 12)
            .padding(.bottom, 8)

            // Scope filter bar (Current Host / Local vs All)
            if let ctx = effectiveContext {
                HStack(spacing: 6) {
                    HStack(spacing: 2) {
                        scopeModeButton(
                            title: "当前适用",
                            count: applicableCount,
                            isActive: !showAllScopes
                        ) {
                            showAllScopes = false
                            selectedIndex = 0
                        }
                        scopeModeButton(
                            title: "全部",
                            count: workspace.vault.snippets.count,
                            isActive: showAllScopes
                        ) {
                            showAllScopes = true
                            selectedIndex = 0
                        }
                    }
                    .padding(2)
                    .background(palette.inputBg, in: RoundedRectangle(cornerRadius: 7, style: .continuous))

                    Spacer(minLength: 6)

                    HStack(spacing: 4) {
                        Image(systemName: ctx == .local ? "terminal" : "server.rack")
                            .font(.system(size: 9.5, weight: .medium))
                        Text(resolvedTargetName)
                            .font(.system(size: 11, weight: .medium))
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                    .foregroundStyle(palette.textTertiary)
                }
                .padding(.horizontal, 12)
                .padding(.bottom, 8)
            }

            // Group filter pills ("全部" + categories)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(categories) { option in
                        SnippetCategoryChipView(
                            title: option.name,
                            count: option.count,
                            isActive: activeCategory == option.name,
                            palette: palette
                        ) {
                            if selectedCategory != option.name {
                                selectedCategory = option.name
                                selectedSubCategory = .all
                            }
                            selectedIndex = 0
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
                            SnippetSubCategoryChipView(
                                title: option.title,
                                count: option.count,
                                icon: subCategoryIcon(for: option.filter),
                                isActive: activeSubCategory == option.filter,
                                palette: palette
                            ) {
                                selectedSubCategory = option.filter
                                selectedIndex = 0
                            }
                        }
                    }
                    .padding(.horizontal, 12)
                }
                .padding(.bottom, 10)
            }

            Rectangle()
                .fill(palette.border)
                .frame(height: 1)

            // Snippet list or empty state
            if snippets.isEmpty {
                emptyStateView
            } else {
                ScrollViewReader { proxy in
                    ScrollView(.vertical, showsIndicators: true) {
                        LazyVStack(spacing: 4) {
                            ForEach(Array(snippets.enumerated()), id: \.element.id) { index, snippet in
                                let isDedicated = effectiveContext.map { snippet.scope.isDedicated(to: $0) } ?? false
                                let isOtherScope = showAllScopes && (effectiveContext.map { !snippet.scope.isApplicable(to: $0) } ?? false)
                                let badgeText: String? = {
                                    if activeCategory == SnippetPickerFilter.allCategory {
                                        return snippet.categoryDisplayPath
                                    }
                                    if activeSubCategory == .all {
                                        return snippet.normalizedSubCategory
                                    }
                                    return nil
                                }()
                                SnippetPickerRowView(
                                    snippet: snippet,
                                    isDedicated: isDedicated,
                                    isOtherScope: isOtherScope,
                                    categoryBadgeText: badgeText,
                                    isSelected: index == clampedSelectedIndex(for: snippets),
                                    isHovered: hoveredSnippetId == snippet.id,
                                    palette: palette,
                                    onInsert: {
                                        onSelectSnippet(snippet, false)
                                    },
                                    onExecute: {
                                        onSelectSnippet(snippet, true)
                                    },
                                    onHoverChange: { hovering in
                                        if hovering {
                                            hoveredSnippetId = snippet.id
                                            selectedIndex = index
                                        } else if hoveredSnippetId == snippet.id {
                                            hoveredSnippetId = nil
                                        }
                                    }
                                )
                                .id(snippet.id)
                            }
                        }
                        .padding(.horizontal, 8)
                        .padding(.top, 8)
                        .padding(.bottom, 10)
                    }
                    .frame(maxHeight: 316)
                    .onChange(of: keyboardScrollToken) { _, _ in
                        let idx = clampedSelectedIndex(for: snippets)
                        guard idx >= 0, idx < snippets.count else { return }
                        proxy.scrollTo(snippets[idx].id)
                    }
                }
            }
        }
        .frame(width: 380)
        .background(palette.popoverBg)
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(palette.borderStrong, lineWidth: 1)
        )
        .shadow(
            color: Color.black.opacity(palette.isDark ? 0.50 : 0.16),
            radius: 22,
            x: 0,
            y: 10
        )
        .onAppear {
            selectedIndex = 0
            DispatchQueue.main.async {
                isSearchFocused = true
            }
        }
        .onChange(of: searchQuery) { _, _ in
            selectedIndex = 0
        }
        .onKeyPress(.downArrow) {
            guard !snippets.isEmpty else { return .ignored }
            selectedIndex = (clampedSelectedIndex(for: snippets) + 1) % snippets.count
            keyboardScrollToken += 1
            return .handled
        }
        .onKeyPress(.upArrow) {
            guard !snippets.isEmpty else { return .ignored }
            let count = snippets.count
            selectedIndex = (clampedSelectedIndex(for: snippets) - 1 + count) % count
            keyboardScrollToken += 1
            return .handled
        }
        .onKeyPress(.escape) {
            onClose()
            return .handled
        }
    }

    private func clampedSelectedIndex(for snippets: [Snippet]) -> Int {
        guard !snippets.isEmpty else { return 0 }
        return min(max(0, selectedIndex), snippets.count - 1)
    }

    private func submitSelectedSnippet(from snippets: [Snippet]) {
        guard !snippets.isEmpty else { return }
        let idx = clampedSelectedIndex(for: snippets)
        onSelectSnippet(snippets[idx], false)
    }

    private func scopeModeButton(
        title: String,
        count: Int,
        isActive: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Text(title)
                    .font(.system(size: 11, weight: isActive ? .semibold : .medium))
                    .foregroundStyle(isActive ? palette.accent : palette.textSecondary)
                Text("\(count)")
                    .font(.system(size: 9.5, weight: .medium, design: .monospaced))
                    .foregroundStyle(isActive ? palette.accent.opacity(0.85) : palette.textTertiary)
            }
            .padding(.horizontal, 8)
            .frame(height: 21)
            .contentShape(RoundedRectangle(cornerRadius: 5.5, style: .continuous))
            .background(
                RoundedRectangle(cornerRadius: 5.5, style: .continuous)
                    .fill(isActive ? palette.accentSoft : .clear)
            )
        }
        .buttonStyle(.termFlowFlat)
    }

    private func subCategoryIcon(for filter: SnippetSubCategoryFilter) -> String? {
        switch filter {
        case .all: return nil
        case .folder: return "folder"
        case .ungrouped: return "tray"
        }
    }

    @ViewBuilder
    private var emptyStateView: some View {
        VStack(spacing: 10) {
            Image(systemName: workspace.vault.snippets.isEmpty ? "curlybraces" : "magnifyingglass")
                .font(.system(size: 18, weight: .medium))
                .foregroundStyle(palette.textTertiary)

            Text(
                workspace.vault.snippets.isEmpty
                    ? "暂无代码片段"
                    : (hasMatchesInCurrentCategory
                        ? "当前子文件夹无匹配片段"
                        : (hasMatchesInAllCategories
                            ? "当前分类无匹配片段"
                            : (hasMatchesInAllScopes ? "当前终端无适用片段" : "未找到匹配的代码片段")))
            )
            .font(.system(size: 12.5, weight: .medium))
            .foregroundStyle(palette.textSecondary)

            if workspace.vault.snippets.isEmpty {
                TermFlowSecondaryButton("管理代码片段", icon: "plus", palette: palette) {
                    onClose()
                    workspace.destination = .vaults
                    workspace.selectedVaultSection = .snippets
                }
            } else if hasMatchesInCurrentCategory {
                TermFlowSecondaryButton("查看当前分组全部", palette: palette) {
                    selectedSubCategory = .all
                    selectedIndex = 0
                }
            } else if hasMatchesInAllCategories {
                TermFlowSecondaryButton("在全部分类中查看", palette: palette) {
                    selectedCategory = SnippetPickerFilter.allCategory
                    selectedSubCategory = .all
                    selectedIndex = 0
                }
            } else if hasMatchesInAllScopes {
                TermFlowSecondaryButton("查看全部片段", palette: palette) {
                    showAllScopes = true
                    selectedCategory = SnippetPickerFilter.allCategory
                    selectedSubCategory = .all
                    selectedIndex = 0
                }
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 28)
        .padding(.horizontal, 16)
    }
}

// MARK: - Compact Group Filter Chip

private struct SnippetCategoryChipView: View {
    let title: String
    let count: Int
    let isActive: Bool
    let palette: AppChromePalette
    let action: () -> Void

    @State private var isHovered: Bool = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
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
                    .foregroundStyle(
                        isActive
                            ? palette.accent.opacity(0.85)
                            : palette.textTertiary
                    )
            }
            .padding(.horizontal, 9)
            .frame(height: 24)
            .contentShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
            .background(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(
                        isActive
                            ? palette.accentSoft
                            : (isHovered ? palette.surfaceHover : palette.surfaceBg.opacity(palette.isDark ? 0.65 : 0.9))
                    )
            )
        }
        .buttonStyle(.termFlowFlat)
        .onHover { isHovered = $0 }
    }
}

// MARK: - Compact Sub-Folder Chip

private struct SnippetSubCategoryChipView: View {
    let title: String
    let count: Int
    let icon: String?
    let isActive: Bool
    let palette: AppChromePalette
    let action: () -> Void

    @State private var isHovered: Bool = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                if let icon {
                    Image(systemName: icon)
                        .font(.system(size: 9.5, weight: .medium))
                        .foregroundStyle(
                            isActive
                                ? palette.accent
                                : (isHovered ? palette.textPrimary : palette.textTertiary)
                        )
                }
                Text(title)
                    .font(.system(size: 11, weight: isActive ? .semibold : .medium))
                    .foregroundStyle(
                        isActive
                            ? palette.accent
                            : (isHovered ? palette.textPrimary : palette.textSecondary)
                    )
                    .lineLimit(1)

                Text("\(count)")
                    .font(.system(size: 9.5, weight: .medium, design: .monospaced))
                    .foregroundStyle(
                        isActive
                            ? palette.accent.opacity(0.85)
                            : palette.textTertiary
                    )
            }
            .padding(.horizontal, 8)
            .frame(height: 22)
            .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(
                        isActive
                            ? palette.accentSoft
                            : (isHovered ? palette.surfaceHover : Color.clear)
                    )
            )
            .overlay(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .strokeBorder(
                        isActive ? palette.accent.opacity(0.32) : palette.border.opacity(0.75),
                        lineWidth: 1
                    )
            )
        }
        .buttonStyle(.termFlowFlat)
        .onHover { isHovered = $0 }
    }
}

// MARK: - Snippet Picker Row (Click to Insert Onto Screen)

private struct SnippetPickerRowView: View {
    let snippet: Snippet
    let isDedicated: Bool
    let isOtherScope: Bool
    let categoryBadgeText: String?
    let isSelected: Bool
    let isHovered: Bool
    let palette: AppChromePalette
    let onInsert: () -> Void
    let onExecute: () -> Void
    let onHoverChange: (Bool) -> Void

    @State private var isRunHovered: Bool = false

    var body: some View {
        let hasVariables = !SnippetMatcher.extractVariables(from: snippet.command).isEmpty
        let rowBackground: Color = {
            if isHovered {
                return palette.surfaceHover
            }
            if isSelected {
                return palette.surfaceBg
            }
            return .clear
        }()

        HStack(alignment: .center, spacing: 8) {
            Button(action: onInsert) {
                VStack(alignment: .leading, spacing: 3) {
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

                        if hasVariables {
                            TermFlowBadge("变量", tint: palette.warning)
                        }

                        Spacer(minLength: 4)

                        if let categoryBadgeText {
                            TermFlowBadge(
                                categoryBadgeText,
                                tint: palette.textSecondary
                            )
                        }
                    }

                    Text(snippet.command)
                        .font(.system(size: 11.5, design: .monospaced))
                        .foregroundStyle(isOtherScope ? palette.textTertiary : palette.textSecondary)
                        .lineLimit(2)
                        .truncationMode(.tail)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.termFlowFlat)

            Button(action: onExecute) {
                Image(systemName: "play.fill")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundStyle(isRunHovered ? .white : palette.textSecondary)
                    .frame(width: 24, height: 24)
                    .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                    .background(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(isRunHovered ? palette.connectedAccent : palette.inputBg)
                    )
            }
            .buttonStyle(.termFlowFlat)
            .opacity(isHovered ? 1 : 0)
            .allowsHitTesting(isHovered)
            .accessibilityHidden(!isHovered)
            .onHover { isRunHovered = $0 }
            .help("直接执行")
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(
            rowBackground,
            in: RoundedRectangle(cornerRadius: 8, style: .continuous)
        )
        .onHover(perform: onHoverChange)
    }
}
