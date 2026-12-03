import Foundation

public enum SnippetScopeMode: String, Codable, Hashable, Sendable, CaseIterable {
    case all
    case selected
}

public enum SnippetTargetContext: Hashable, Sendable {
    case local
    case host(id: UUID, groupId: UUID?)

    public init(host: Host?) {
        if let host {
            self = .host(id: host.id, groupId: host.groupId)
        } else {
            self = .local
        }
    }
}

public enum SnippetGroupSelectionState: Hashable, Sendable {
    case none
    case partial
    case all
}

public enum SnippetHostBindingKind: Hashable, Sendable {
    case dedicated
    case inheritedFromGroup
    case global
    case excluded
    case notApplicable
}

public struct SnippetScope: Codable, Hashable, Sendable {
    public var mode: SnippetScopeMode
    public var includedGroupIds: [UUID]
    public var includedHostIds: [UUID]
    public var excludedGroupIds: [UUID]
    public var excludedHostIds: [UUID]
    public var includeLocal: Bool
    public var excludeLocal: Bool

    public static let all = SnippetScope(mode: .all)

    public init(
        mode: SnippetScopeMode = .all,
        includedGroupIds: [UUID] = [],
        includedHostIds: [UUID] = [],
        excludedGroupIds: [UUID] = [],
        excludedHostIds: [UUID] = [],
        includeLocal: Bool = false,
        excludeLocal: Bool = false
    ) {
        self.mode = mode
        self.includedGroupIds = Self.deduplicated(includedGroupIds)
        self.includedHostIds = Self.deduplicated(includedHostIds)
        self.excludedGroupIds = Self.deduplicated(excludedGroupIds)
        self.excludedHostIds = Self.deduplicated(excludedHostIds)
        self.includeLocal = includeLocal
        self.excludeLocal = excludeLocal
    }

    public static func selected(
        groupIds: [UUID] = [],
        hostIds: [UUID] = [],
        excludedHostIds: [UUID] = [],
        includeLocal: Bool = false
    ) -> SnippetScope {
        SnippetScope(
            mode: .selected,
            includedGroupIds: groupIds,
            includedHostIds: hostIds,
            excludedGroupIds: [],
            excludedHostIds: excludedHostIds,
            includeLocal: includeLocal,
            excludeLocal: false
        )
    }

    public static func dedicated(to context: SnippetTargetContext) -> SnippetScope {
        switch context {
        case .local:
            return .selected(includeLocal: true)
        case .host(let id, _):
            return .selected(hostIds: [id])
        }
    }

    private enum CodingKeys: String, CodingKey {
        case mode
        case includedGroupIds
        case includedHostIds
        case excludedGroupIds
        case excludedHostIds
        case includeLocal
        case excludeLocal
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.mode = try c.decodeIfPresent(SnippetScopeMode.self, forKey: .mode) ?? .all
        self.includedGroupIds = Self.deduplicated(try c.decodeIfPresent([UUID].self, forKey: .includedGroupIds) ?? [])
        self.includedHostIds = Self.deduplicated(try c.decodeIfPresent([UUID].self, forKey: .includedHostIds) ?? [])
        self.excludedGroupIds = Self.deduplicated(try c.decodeIfPresent([UUID].self, forKey: .excludedGroupIds) ?? [])
        self.excludedHostIds = Self.deduplicated(try c.decodeIfPresent([UUID].self, forKey: .excludedHostIds) ?? [])
        self.includeLocal = try c.decodeIfPresent(Bool.self, forKey: .includeLocal) ?? false
        self.excludeLocal = try c.decodeIfPresent(Bool.self, forKey: .excludeLocal) ?? false
    }

    // MARK: - Matching & Classification

    public func isApplicable(to context: SnippetTargetContext) -> Bool {
        switch context {
        case .local:
            switch mode {
            case .all:
                return !excludeLocal
            case .selected:
                return includeLocal
            }

        case .host(let hostId, let groupId):
            if excludedHostIds.contains(hostId) {
                return false
            }
            switch mode {
            case .all:
                if let groupId, excludedGroupIds.contains(groupId) {
                    return includedHostIds.contains(hostId)
                }
                return true
            case .selected:
                if includedHostIds.contains(hostId) {
                    return true
                }
                if let groupId, includedGroupIds.contains(groupId) {
                    return true
                }
                return false
            }
        }
    }

    /// True when the snippet is explicitly scoped (not global) and applies to the given context.
    public func isDedicated(to context: SnippetTargetContext) -> Bool {
        mode == .selected && isApplicable(to: context)
    }

    public var hasRestrictions: Bool {
        switch mode {
        case .selected:
            return true
        case .all:
            return !excludedGroupIds.isEmpty || !excludedHostIds.isEmpty || excludeLocal
        }
    }

    public var isUnboundSelected: Bool {
        mode == .selected
            && includedGroupIds.isEmpty
            && includedHostIds.isEmpty
            && !includeLocal
    }

    public func hostBindingKind(hostId: UUID, groupId: UUID?) -> SnippetHostBindingKind {
        let applicable = isApplicable(to: .host(id: hostId, groupId: groupId))
        switch mode {
        case .all:
            if !applicable {
                return .excluded
            }
            if let groupId, excludedGroupIds.contains(groupId), includedHostIds.contains(hostId) {
                return .dedicated
            }
            return .global

        case .selected:
            if applicable {
                if includedHostIds.contains(hostId) {
                    return .dedicated
                }
                return .inheritedFromGroup
            }
            if let groupId, includedGroupIds.contains(groupId), excludedHostIds.contains(hostId) {
                return .excluded
            }
            return .notApplicable
        }
    }

    public func groupSelectionState(groupId: UUID, memberHostIds: [UUID]) -> SnippetGroupSelectionState {
        if memberHostIds.isEmpty {
            switch mode {
            case .all:
                return excludedGroupIds.contains(groupId) ? .none : .all
            case .selected:
                return includedGroupIds.contains(groupId) ? .all : .none
            }
        }

        var matchedCount = 0
        for hostId in memberHostIds {
            if isApplicable(to: .host(id: hostId, groupId: groupId)) {
                matchedCount += 1
            }
        }
        if matchedCount == 0 {
            return .none
        }
        if matchedCount == memberHostIds.count {
            return .all
        }
        return .partial
    }

    // MARK: - Mutations

    public mutating func switchMode(to newMode: SnippetScopeMode) {
        guard mode != newMode else { return }
        mode = newMode
        switch newMode {
        case .all:
            includedGroupIds = []
            includedHostIds = []
            excludedGroupIds = []
            excludedHostIds = []
            includeLocal = false
            excludeLocal = false
        case .selected:
            excludedGroupIds = []
            excludedHostIds = []
            excludeLocal = false
        }
    }

    public mutating func setLocalEnabled(_ enabled: Bool) {
        switch mode {
        case .all:
            excludeLocal = !enabled
        case .selected:
            includeLocal = enabled
        }
    }

    public mutating func setEnabled(_ enabled: Bool, forHostId hostId: UUID, groupId: UUID?) {
        switch mode {
        case .all:
            if enabled {
                excludedHostIds.removeAll { $0 == hostId }
                if let groupId, excludedGroupIds.contains(groupId) {
                    Self.appendUnique(hostId, to: &includedHostIds)
                } else {
                    includedHostIds.removeAll { $0 == hostId }
                }
            } else {
                includedHostIds.removeAll { $0 == hostId }
                if let groupId, excludedGroupIds.contains(groupId) {
                    excludedHostIds.removeAll { $0 == hostId }
                } else {
                    Self.appendUnique(hostId, to: &excludedHostIds)
                }
            }

        case .selected:
            if enabled {
                excludedHostIds.removeAll { $0 == hostId }
                if let groupId, includedGroupIds.contains(groupId) {
                    includedHostIds.removeAll { $0 == hostId }
                } else {
                    Self.appendUnique(hostId, to: &includedHostIds)
                }
            } else {
                includedHostIds.removeAll { $0 == hostId }
                if let groupId, includedGroupIds.contains(groupId) {
                    Self.appendUnique(hostId, to: &excludedHostIds)
                } else {
                    excludedHostIds.removeAll { $0 == hostId }
                }
            }
        }
    }

    public mutating func setGroupEnabled(_ enabled: Bool, groupId: UUID, memberHostIds: [UUID]) {
        let memberSet = Set(memberHostIds)
        switch mode {
        case .all:
            if enabled {
                excludedGroupIds.removeAll { $0 == groupId }
                excludedHostIds.removeAll { memberSet.contains($0) }
                includedHostIds.removeAll { memberSet.contains($0) }
            } else {
                Self.appendUnique(groupId, to: &excludedGroupIds)
                includedHostIds.removeAll { memberSet.contains($0) }
                excludedHostIds.removeAll { memberSet.contains($0) }
            }

        case .selected:
            if enabled {
                Self.appendUnique(groupId, to: &includedGroupIds)
                excludedHostIds.removeAll { memberSet.contains($0) }
                includedHostIds.removeAll { memberSet.contains($0) }
            } else {
                includedGroupIds.removeAll { $0 == groupId }
                includedHostIds.removeAll { memberSet.contains($0) }
                excludedHostIds.removeAll { memberSet.contains($0) }
            }
        }
    }

    @discardableResult
    public mutating func pruneDeletedHosts(_ deletedHostIds: Set<UUID>) -> Bool {
        guard !deletedHostIds.isEmpty else { return false }
        let prevIn = includedHostIds.count
        let prevEx = excludedHostIds.count
        includedHostIds.removeAll { deletedHostIds.contains($0) }
        excludedHostIds.removeAll { deletedHostIds.contains($0) }
        return includedHostIds.count != prevIn || excludedHostIds.count != prevEx
    }

    @discardableResult
    public mutating func pruneDeletedGroup(_ deletedGroupId: UUID) -> Bool {
        let prevIn = includedGroupIds.count
        let prevEx = excludedGroupIds.count
        includedGroupIds.removeAll { $0 == deletedGroupId }
        excludedGroupIds.removeAll { $0 == deletedGroupId }
        return includedGroupIds.count != prevIn || excludedGroupIds.count != prevEx
    }

    // MARK: - Concise Display Summary

    /// Returns nil for pure unrestricted global snippets to avoid visual noise.
    public func summaryBadgeText(hosts: [Host], groups: [HostGroup]) -> String? {
        let hostNameById = Dictionary(uniqueKeysWithValues: hosts.map { ($0.id, $0.label) })
        let groupNameById = Dictionary(uniqueKeysWithValues: groups.map { ($0.id, $0.name) })

        switch mode {
        case .all:
            let excludedGroups = excludedGroupIds.compactMap { groupNameById[$0] }
            let excludedHosts = excludedHostIds.compactMap { hostNameById[$0] }
            var excludedNames: [String] = []
            if excludeLocal { excludedNames.append("本地终端") }
            excludedNames.append(contentsOf: excludedGroups)
            excludedNames.append(contentsOf: excludedHosts)
            guard !excludedNames.isEmpty else { return nil }
            if excludedNames.count == 1 {
                return "除 \(excludedNames[0])"
            }
            return "全局 · 除 \(excludedNames.count) 项"

        case .selected:
            let groupNames = includedGroupIds.compactMap { groupNameById[$0] }
            let hostNames = includedHostIds.compactMap { hostNameById[$0] }
            var includedNames: [String] = []
            if includeLocal { includedNames.append("本地终端") }
            includedNames.append(contentsOf: groupNames)
            includedNames.append(contentsOf: hostNames)

            guard !includedNames.isEmpty else {
                return "未绑定"
            }

            let excludedCount = excludedHostIds.filter { hostNameById[$0] != nil }.count
            if includedNames.count == 1 {
                if excludedCount > 0 {
                    return "\(includedNames[0]) · 除 \(excludedCount) 台"
                }
                return includedNames[0]
            }

            if groupNames.isEmpty && !includeLocal {
                return "\(hostNames.count) 台主机"
            }
            if excludedCount > 0 {
                return "\(includedNames[0]) 等 \(includedNames.count) 项 · 除 \(excludedCount)"
            }
            return "\(includedNames[0]) 等 \(includedNames.count) 项"
        }
    }

    private static func deduplicated(_ ids: [UUID]) -> [UUID] {
        var seen = Set<UUID>()
        var result: [UUID] = []
        result.reserveCapacity(ids.count)
        for id in ids where seen.insert(id).inserted {
            result.append(id)
        }
        return result
    }

    private static func appendUnique(_ id: UUID, to array: inout [UUID]) {
        if !array.contains(id) {
            array.append(id)
        }
    }
}
