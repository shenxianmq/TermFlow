import Combine
import Foundation

public enum VaultStoreError: Error, LocalizedError, Sendable {
    case corruptVaultLocked
    case duplicateEntityID(collection: String, id: UUID)

    public var errorDescription: String? {
        switch self {
        case .corruptVaultLocked:
            return "Vault is locked because vault.json failed to decode. Acknowledge and reset or import a backup before saving."
        case .duplicateEntityID(let collection, let id):
            return "Vault contains duplicate \(collection) ID: \(id.uuidString)"
        }
    }
}

public struct VaultImportReport: Sendable, Equatable {
    public var repairedReferencesCount: Int
    public var removedOrphanRulesCount: Int
    public var missingSecretsCount: Int
    public var missingKeyFilesCount: Int

    public init(
        repairedReferencesCount: Int = 0,
        removedOrphanRulesCount: Int = 0,
        missingSecretsCount: Int = 0,
        missingKeyFilesCount: Int = 0
    ) {
        self.repairedReferencesCount = repairedReferencesCount
        self.removedOrphanRulesCount = removedOrphanRulesCount
        self.missingSecretsCount = missingSecretsCount
        self.missingKeyFilesCount = missingKeyFilesCount
    }
}

@MainActor
public final class VaultStore: ObservableObject {
    @Published public var groups: [HostGroup]
    @Published public var hosts: [Host]
    @Published public var keys: [SSHKeyEntry]
    @Published public var snippets: [Snippet]
    @Published public var portForwards: [PortForwardRule]
    @Published public var settings: AppSettings
    @Published public var lastLoadError: String?
    @Published public private(set) var isCorruptVaultLocked: Bool
    @Published public var lastSaveError: String?

    public let dataDirectory: URL
    public let secrets: any SecretStore
    public let commandHistory: CommandHistoryStore

    private final class PersistTrackingBox: @unchecked Sendable {
        private let lock = NSLock()
        private var lastPersistedSnapshot: VaultSnapshot?

        func recordPersisted(_ snapshot: VaultSnapshot) {
            lock.lock()
            lastPersistedSnapshot = snapshot
            lock.unlock()
        }

        func takeLastPersistedSnapshot() -> VaultSnapshot? {
            lock.lock()
            let snapshot = lastPersistedSnapshot
            lastPersistedSnapshot = nil
            lock.unlock()
            return snapshot
        }
    }

    private let vaultFileURL: URL
    private let ioQueue = DispatchQueue(label: "com.termflow.core.vault.io", qos: .utility)
    private let persistBox = PersistTrackingBox()
    private var pendingSaveTask: Task<Void, Never>?
    private var hasPendingSave = false
    private var pendingOrphanSecretIds = Set<String>()
    private var lastSecretCleanupError: String? = nil

    public init(
        dataDirectory: URL? = nil,
        secrets: (any SecretStore)? = nil,
        seedSampleDataIfEmpty: Bool = false
    ) {
        let resolvedDir = Self.resolveDataDirectory(explicit: dataDirectory)
        self.dataDirectory = resolvedDir
        self.secrets = secrets ?? LocalEncryptedSecretStore(directory: resolvedDir)
        self.commandHistory = CommandHistoryStore(dataDirectory: resolvedDir)
        self.vaultFileURL = resolvedDir.appendingPathComponent("vault.json", isDirectory: false)
        self.lastLoadError = nil
        self.isCorruptVaultLocked = false
        self.lastSaveError = nil

        if FileManager.default.fileExists(atPath: vaultFileURL.path) {
            do {
                let data = try Data(contentsOf: vaultFileURL)
                let loaded = try Self.makeDecoder().decode(VaultSnapshot.self, from: data)
                try Self.validateUniqueEntityIDs(in: loaded)
                self.groups = loaded.groups
                self.hosts = loaded.hosts
                self.keys = loaded.keys
                self.snippets = loaded.snippets
                self.portForwards = loaded.portForwards
                self.settings = loaded.settings
            } catch {
                let backupName = Self.backupCorruptVault(at: vaultFileURL, in: resolvedDir)
                if let backupName {
                    self.lastLoadError = "Vault file was corrupt and backed up to \(backupName): \(error.localizedDescription)"
                } else {
                    self.lastLoadError = "Vault file was corrupt and could not be decoded: \(error.localizedDescription)"
                }
                self.isCorruptVaultLocked = true
                self.groups = []
                self.hosts = []
                self.keys = []
                self.snippets = []
                self.portForwards = []
                self.settings = AppSettings()
            }
        } else if seedSampleDataIfEmpty {
            let sample = SampleDataFactory.defaultSnapshot()
            self.groups = sample.groups
            self.hosts = sample.hosts
            self.keys = sample.keys
            self.snippets = sample.snippets
            self.portForwards = sample.portForwards
            self.settings = sample.settings
            do {
                try saveNow()
            } catch {
                self.lastSaveError = error.localizedDescription
            }
        } else {
            self.groups = []
            self.hosts = []
            self.keys = []
            self.snippets = []
            self.portForwards = []
            self.settings = AppSettings()
        }
    }

    public func saveNow() throws {
        guard !isCorruptVaultLocked else {
            let error = VaultStoreError.corruptVaultLocked
            lastSaveError = error.localizedDescription
            throw error
        }
        cancelPendingSave()
        let snapshot = makeSnapshot()
        let dir = dataDirectory
        let fileURL = vaultFileURL
        let trackingBox = persistBox
        var writeError: Error?
        ioQueue.sync {
            do {
                try Self.persistSnapshot(snapshot, to: fileURL, in: dir, pretty: false)
                trackingBox.recordPersisted(snapshot)
            } catch {
                writeError = error
            }
        }
        if let writeError {
            lastSaveError = writeError.localizedDescription
            throw writeError
        }
        _ = persistBox.takeLastPersistedSnapshot()
        cleanupPendingOrphanSecrets(forPersistedSnapshot: snapshot)
    }

    public func scheduleSave(delayMilliseconds: UInt64 = 350) {
        guard !isCorruptVaultLocked else {
            lastSaveError = VaultStoreError.corruptVaultLocked.localizedDescription
            return
        }
        hasPendingSave = true
        pendingSaveTask?.cancel()
        pendingSaveTask = Task { [weak self] in
            if delayMilliseconds > 0 {
                do {
                    try await Task.sleep(nanoseconds: delayMilliseconds * 1_000_000)
                } catch {
                    return
                }
            }
            guard !Task.isCancelled, let self else { return }
            self.dispatchBackgroundSave()
        }
    }

    public func flushPendingSaveSynchronously() {
        pendingSaveTask?.cancel()
        pendingSaveTask = nil

        guard !isCorruptVaultLocked else {
            hasPendingSave = false
            ioQueue.sync {}
            return
        }

        if hasPendingSave {
            hasPendingSave = false
            let snapshot = makeSnapshot()
            let dir = dataDirectory
            let fileURL = vaultFileURL
            let trackingBox = persistBox
            var writeError: Error?
            ioQueue.sync {
                do {
                    try Self.persistSnapshot(snapshot, to: fileURL, in: dir, pretty: false)
                    trackingBox.recordPersisted(snapshot)
                } catch {
                    writeError = error
                }
            }
            if let writeError {
                lastSaveError = writeError.localizedDescription
            } else {
                _ = persistBox.takeLastPersistedSnapshot()
                cleanupPendingOrphanSecrets(forPersistedSnapshot: snapshot)
            }
        } else {
            // Drain any in-flight background write and run any pending orphan secret cleanup
            // that was scheduled for that write before returning synchronously.
            ioQueue.sync {}
            if !pendingOrphanSecretIds.isEmpty,
               let persisted = persistBox.takeLastPersistedSnapshot() {
                cleanupPendingOrphanSecrets(forPersistedSnapshot: persisted)
            }
        }
    }

    public func acknowledgeCorruptVaultAndReset() {
        cancelPendingSave()
        _ = persistBox.takeLastPersistedSnapshot()
        pendingOrphanSecretIds.removeAll()
        lastSecretCleanupError = nil
        isCorruptVaultLocked = false
        lastLoadError = nil
        groups = []
        hosts = []
        keys = []
        snippets = []
        portForwards = []
        settings = AppSettings()
        do {
            try saveNow()
        } catch {
            lastSaveError = error.localizedDescription
        }
    }

    public func exportSnapshotData() throws -> Data {
        let snapshot = makeSnapshot()
        let encoder = Self.makePrettyEncoder()
        return try encoder.encode(snapshot)
    }

    public func importSnapshotData(_ data: Data, merge: Bool) throws {
        _ = try importSnapshotWithReport(data, merge: merge)
    }

    @discardableResult
    public func loadSampleData(merge: Bool = true) throws -> VaultImportReport {
        guard !isCorruptVaultLocked else {
            let error = VaultStoreError.corruptVaultLocked
            lastSaveError = error.localizedDescription
            throw error
        }
        let sampleData = try Self.makePrettyEncoder().encode(SampleDataFactory.defaultSnapshot())
        return try importSnapshotWithReport(sampleData, merge: merge)
    }

    public func importSnapshotWithReport(_ data: Data, merge: Bool) throws -> VaultImportReport {
        let decoder = Self.makeDecoder()
        let incoming = try decoder.decode(VaultSnapshot.self, from: data)
        try Self.validateUniqueEntityIDs(in: incoming)
        let previousSecretIds = Self.collectReferencedSecretIds(hosts: hosts, keys: keys)
        let existingHostsById = Dictionary(uniqueKeysWithValues: hosts.map { ($0.id, $0) })
        let existingKeysById = Dictionary(uniqueKeysWithValues: keys.map { ($0.id, $0) })

        var candidateGroups: [HostGroup]
        var candidateHosts: [Host]
        var candidateKeys: [SSHKeyEntry]
        var candidateSnippets: [Snippet]
        var candidatePortForwards: [PortForwardRule]
        let candidateSettings: AppSettings

        if merge {
            candidateGroups = Self.mergeById(existing: groups, incoming: incoming.groups)
            candidateHosts = Self.mergeById(existing: hosts, incoming: incoming.hosts)
            candidateKeys = Self.mergeById(existing: keys, incoming: incoming.keys)
            candidateSnippets = Self.mergeById(existing: snippets, incoming: incoming.snippets)
            candidatePortForwards = Self.mergeById(existing: portForwards, incoming: incoming.portForwards)
            candidateSettings = settings
        } else {
            candidateGroups = incoming.groups
            candidateHosts = incoming.hosts
            candidateKeys = incoming.keys
            candidateSnippets = incoming.snippets
            candidatePortForwards = incoming.portForwards
            candidateSettings = incoming.settings
        }

        var report = VaultImportReport()
        let validGroupIds = Set(candidateGroups.map(\.id))
        let validHostIds = Set(candidateHosts.map(\.id))
        let validKeyIds = Set(candidateKeys.map(\.id))

        for idx in candidateGroups.indices {
            if let keyId = candidateGroups[idx].defaultKeyId, !validKeyIds.contains(keyId) {
                candidateGroups[idx].defaultKeyId = nil
                report.repairedReferencesCount += 1
            }
        }

        // Pass 1: Repair foreign keys and clear stale passwordSecretId on non-password hosts.
        for idx in candidateHosts.indices {
            if let groupId = candidateHosts[idx].groupId, !validGroupIds.contains(groupId) {
                candidateHosts[idx].groupId = nil
                report.repairedReferencesCount += 1
            }
            if let jumpHostId = candidateHosts[idx].jumpHostId,
               jumpHostId == candidateHosts[idx].id || !validHostIds.contains(jumpHostId) {
                candidateHosts[idx].jumpHostId = nil
                report.repairedReferencesCount += 1
            }
            if let keyId = candidateHosts[idx].keyId, !validKeyIds.contains(keyId) {
                candidateHosts[idx].keyId = nil
                report.repairedReferencesCount += 1
            }
            if candidateHosts[idx].authMethod != .password {
                if candidateHosts[idx].passwordSecretId != nil {
                    candidateHosts[idx].passwordSecretId = nil
                    report.repairedReferencesCount += 1
                }
            }
        }

        // Pass 1b: Break multi-node jumpHostId cycles cleanly.
        let hostIndexByIdForCycles = Dictionary(uniqueKeysWithValues: candidateHosts.enumerated().map { ($0.element.id, $0.offset) })
        for startIdx in candidateHosts.indices {
            var visiting = Set<UUID>()
            var currentIdx: Int? = startIdx
            while let idx = currentIdx, let jumpId = candidateHosts[idx].jumpHostId {
                visiting.insert(candidateHosts[idx].id)
                if visiting.contains(jumpId) {
                    candidateHosts[idx].jumpHostId = nil
                    report.repairedReferencesCount += 1
                    break
                }
                currentIdx = hostIndexByIdForCycles[jumpId]
            }
        }

        // Pass 2: Prevent old backup restore from binding a live secret to a different host/jump endpoint.
        let candidateHostsById = Dictionary(uniqueKeysWithValues: candidateHosts.map { ($0.id, $0) })
        for idx in candidateHosts.indices {
            guard candidateHosts[idx].authMethod == .password,
                  let secretId = candidateHosts[idx].passwordSecretId
            else {
                continue
            }
            guard !secretId.isEmpty,
                  let localHost = existingHostsById[candidateHosts[idx].id],
                  localHost.authMethod == .password,
                  localHost.passwordSecretId == secretId,
                  Self.passwordBindingEndpoint(for: localHost, hostsById: existingHostsById)
                      == Self.passwordBindingEndpoint(for: candidateHosts[idx], hostsById: candidateHostsById)
            else {
                candidateHosts[idx].passwordSecretId = nil
                report.missingSecretsCount += 1
                continue
            }
            let loaded = try secrets.loadSecret(forKey: secretId)
            if loaded == nil {
                candidateHosts[idx].passwordSecretId = nil
                report.missingSecretsCount += 1
            }
        }

        let fm = FileManager.default
        for idx in candidateKeys.indices {
            let normalizedCandidatePath = Self.normalizedKeyPath(candidateKeys[idx].privateKeyPath)
            if let secretId = candidateKeys[idx].passphraseSecretId {
                let canKeepBinding: Bool
                if !secretId.isEmpty,
                   let localKey = existingKeysById[candidateKeys[idx].id],
                   localKey.passphraseSecretId == secretId,
                   Self.normalizedKeyPath(localKey.privateKeyPath) == normalizedCandidatePath {
                    canKeepBinding = (try secrets.loadSecret(forKey: secretId)) != nil
                } else {
                    canKeepBinding = false
                }
                if !canKeepBinding {
                    candidateKeys[idx].passphraseSecretId = nil
                    report.missingSecretsCount += 1
                }
            }
            var isDirectory: ObjCBool = false
            let keyFileExists = !normalizedCandidatePath.isEmpty
                && fm.fileExists(atPath: normalizedCandidatePath, isDirectory: &isDirectory)
                && !isDirectory.boolValue
            if !keyFileExists {
                report.missingKeyFilesCount += 1
            }
        }

        let beforeRuleCount = candidatePortForwards.count
        candidatePortForwards.removeAll { !validHostIds.contains($0.hostId) }
        report.removedOrphanRulesCount = beforeRuleCount - candidatePortForwards.count

        let candidateSnapshot = VaultSnapshot(
            schemaVersion: 1,
            groups: candidateGroups,
            hosts: candidateHosts,
            keys: candidateKeys,
            snippets: candidateSnippets,
            portForwards: candidatePortForwards,
            settings: candidateSettings
        )
        try Self.validateUniqueEntityIDs(in: candidateSnapshot)

        let dir = dataDirectory
        let fileURL = vaultFileURL
        let trackingBox = persistBox
        var writeError: Error?
        ioQueue.sync {
            do {
                try Self.persistSnapshot(candidateSnapshot, to: fileURL, in: dir, pretty: false)
                trackingBox.recordPersisted(candidateSnapshot)
            } catch {
                writeError = error
            }
        }
        if let writeError {
            lastSaveError = writeError.localizedDescription
            throw writeError
        }
        _ = persistBox.takeLastPersistedSnapshot()

        cancelPendingSave()
        isCorruptVaultLocked = false
        lastLoadError = nil
        groups = candidateGroups
        hosts = candidateHosts
        keys = candidateKeys
        snippets = candidateSnippets
        portForwards = candidatePortForwards
        settings = candidateSettings

        let survivingSecretIds = Self.collectReferencedSecretIds(hosts: hosts, keys: keys)
        pendingOrphanSecretIds.formUnion(previousSecretIds.subtracting(survivingSecretIds))
        cleanupPendingOrphanSecrets(forPersistedSnapshot: candidateSnapshot)

        return report
    }

    public func upsertHost(_ host: Host) {
        var updated = host
        updated.updatedAt = Date()
        if updated.authMethod != .password {
            updated.passwordSecretId = nil
        }

        let previousSecretId: String?
        if let idx = hosts.firstIndex(where: { $0.id == updated.id }) {
            previousSecretId = hosts[idx].passwordSecretId
            hosts[idx] = updated
        } else {
            previousSecretId = nil
            if updated.sortOrder == nil,
               hosts.contains(where: { $0.sortOrder != nil }) || settings.localTerminalSortOrder != nil {
                let maxOrder = max(
                    hosts.compactMap(\.sortOrder).max() ?? -1,
                    settings.localTerminalSortOrder ?? -1
                )
                updated.sortOrder = maxOrder + 1
            }
            hosts.append(updated)
        }

        if let oldSecretId = previousSecretId, !oldSecretId.isEmpty, oldSecretId != updated.passwordSecretId {
            pendingOrphanSecretIds.insert(oldSecretId)
        }
        scheduleSave()
    }

    public func orderedVaultEntries(
        hosts filteredHosts: [Host]? = nil,
        includeLocalTerminal: Bool
    ) -> [VaultDisplayEntry] {
        let sortedHosts = (filteredHosts ?? hosts).sorted(by: Host.displaySort)
        guard includeLocalTerminal else {
            return sortedHosts.map { .host($0) }
        }

        guard let localOrder = settings.localTerminalSortOrder else {
            return [.localTerminal] + sortedHosts.map { .host($0) }
        }

        var entries: [VaultDisplayEntry] = []
        entries.reserveCapacity(sortedHosts.count + 1)
        var insertedLocal = false
        for host in sortedHosts {
            if !insertedLocal {
                if let hostOrder = host.sortOrder {
                    if localOrder <= hostOrder {
                        entries.append(.localTerminal)
                        insertedLocal = true
                    }
                } else {
                    entries.append(.localTerminal)
                    insertedLocal = true
                }
            }
            entries.append(.host(host))
        }
        if !insertedLocal {
            entries.append(.localTerminal)
        }
        return entries
    }

    public func moveHost(draggedId: UUID, toTargetId targetId: UUID) {
        moveVaultEntry(.host(draggedId), toTargetId: .host(targetId))
    }

    public func moveVaultEntry(_ draggedId: VaultDisplayItemID, toTargetId targetId: VaultDisplayItemID) {
        guard draggedId != targetId else { return }

        let involvesLocalTerminal: Bool
        if case .localTerminal = draggedId {
            involvesLocalTerminal = true
        } else if case .localTerminal = targetId {
            involvesLocalTerminal = true
        } else {
            involvesLocalTerminal = false
        }

        if involvesLocalTerminal || settings.localTerminalSortOrder != nil {
            var entries = orderedVaultEntries(includeLocalTerminal: true)
            guard let fromIndex = entries.firstIndex(where: { $0.id == draggedId }),
                  let toIndex = entries.firstIndex(where: { $0.id == targetId }) else {
                return
            }
            let moved = entries.remove(at: fromIndex)
            entries.insert(moved, at: toIndex)

            var updatedHosts: [Host] = []
            updatedHosts.reserveCapacity(hosts.count)
            var updatedLocalOrder: Int? = nil

            for (idx, entry) in entries.enumerated() {
                switch entry {
                case .localTerminal:
                    updatedLocalOrder = idx
                case .host(var host):
                    host.sortOrder = idx
                    updatedHosts.append(host)
                }
            }

            self.hosts = updatedHosts
            self.settings.localTerminalSortOrder = updatedLocalOrder
            scheduleSave()
        } else {
            guard case let .host(draggedHostId) = draggedId,
                  case let .host(targetHostId) = targetId else {
                return
            }
            var reordered = hosts.sorted(by: Host.displaySort)
            guard let fromIndex = reordered.firstIndex(where: { $0.id == draggedHostId }),
                  let toIndex = reordered.firstIndex(where: { $0.id == targetHostId }) else {
                return
            }
            let moved = reordered.remove(at: fromIndex)
            reordered.insert(moved, at: toIndex)
            for idx in reordered.indices {
                reordered[idx].sortOrder = idx
            }
            self.hosts = reordered
            scheduleSave()
        }
    }

    public func upsertHosts(_ newHosts: [Host], keys newKeys: [SSHKeyEntry] = []) {
        guard !newHosts.isEmpty || !newKeys.isEmpty else { return }
        let previousSecretIds = Self.collectReferencedSecretIds(hosts: hosts, keys: keys)

        if !newKeys.isEmpty {
            var keyIndexById: [UUID: Int] = Dictionary(
                uniqueKeysWithValues: keys.enumerated().map { ($0.element.id, $0.offset) }
            )
            for key in newKeys {
                if let idx = keyIndexById[key.id] {
                    keys[idx] = key
                } else {
                    keyIndexById[key.id] = keys.count
                    keys.append(key)
                }
            }
        }

        if !newHosts.isEmpty {
            let now = Date()
            let usesManualOrder = hosts.contains(where: { $0.sortOrder != nil }) || settings.localTerminalSortOrder != nil
            var nextSortOrder = max(
                hosts.compactMap(\.sortOrder).max() ?? -1,
                settings.localTerminalSortOrder ?? -1
            ) + 1
            var hostIndexById: [UUID: Int] = Dictionary(
                uniqueKeysWithValues: hosts.enumerated().map { ($0.element.id, $0.offset) }
            )
            for host in newHosts {
                var updated = host
                updated.updatedAt = now
                if updated.authMethod != .password {
                    updated.passwordSecretId = nil
                }
                if let idx = hostIndexById[updated.id] {
                    hosts[idx] = updated
                } else {
                    if updated.sortOrder == nil && usesManualOrder {
                        updated.sortOrder = nextSortOrder
                        nextSortOrder += 1
                    }
                    hostIndexById[updated.id] = hosts.count
                    hosts.append(updated)
                }
            }
        }

        let survivingSecretIds = Self.collectReferencedSecretIds(hosts: hosts, keys: keys)
        pendingOrphanSecretIds.formUnion(previousSecretIds.subtracting(survivingSecretIds))
        scheduleSave()
    }

    public struct HostDeletionImpact: Equatable, Sendable {
        public let hostCount: Int
        public let affectedPortForwardCount: Int
        public let affectedJumpHostDependentCount: Int

        public init(
            hostCount: Int,
            affectedPortForwardCount: Int,
            affectedJumpHostDependentCount: Int
        ) {
            self.hostCount = hostCount
            self.affectedPortForwardCount = affectedPortForwardCount
            self.affectedJumpHostDependentCount = affectedJumpHostDependentCount
        }
    }

    public func hostDeletionImpact(for ids: Set<UUID>) -> HostDeletionImpact {
        guard !ids.isEmpty else {
            return HostDeletionImpact(
                hostCount: 0,
                affectedPortForwardCount: 0,
                affectedJumpHostDependentCount: 0
            )
        }
        let matchingIds = Set(hosts.lazy.map(\.id)).intersection(ids)
        guard !matchingIds.isEmpty else {
            return HostDeletionImpact(
                hostCount: 0,
                affectedPortForwardCount: 0,
                affectedJumpHostDependentCount: 0
            )
        }
        let affectedPortForwardCount = portForwards.reduce(into: 0) { count, rule in
            if matchingIds.contains(rule.hostId) {
                count += 1
            }
        }
        let affectedJumpHostDependentCount = hosts.reduce(into: 0) { count, host in
            guard !matchingIds.contains(host.id),
                  let jumpHostId = host.jumpHostId,
                  matchingIds.contains(jumpHostId) else {
                return
            }
            count += 1
        }
        return HostDeletionImpact(
            hostCount: matchingIds.count,
            affectedPortForwardCount: affectedPortForwardCount,
            affectedJumpHostDependentCount: affectedJumpHostDependentCount
        )
    }

    public func deleteHost(id: UUID) {
        deleteHosts(ids: [id])
    }

    public func deleteHosts(ids: Set<UUID>) {
        guard !ids.isEmpty else { return }
        let matchingIds = Set(hosts.lazy.map(\.id)).intersection(ids)
        guard !matchingIds.isEmpty else { return }

        let now = Date()
        let previousSecretIds = Self.collectReferencedSecretIds(hosts: hosts, keys: keys)
        hosts.removeAll { matchingIds.contains($0.id) }
        for idx in hosts.indices {
            if let jumpHostId = hosts[idx].jumpHostId, matchingIds.contains(jumpHostId) {
                hosts[idx].jumpHostId = nil
                hosts[idx].updatedAt = now
            }
        }
        portForwards.removeAll { matchingIds.contains($0.hostId) }
        for idx in snippets.indices {
            let before = snippets[idx].scope
            snippets[idx].scope.pruneDeletedHosts(matchingIds)
            if snippets[idx].scope != before {
                snippets[idx].updatedAt = now
            }
        }
        let survivingSecretIds = Self.collectReferencedSecretIds(hosts: hosts, keys: keys)
        pendingOrphanSecretIds.formUnion(previousSecretIds.subtracting(survivingSecretIds))
        scheduleSave()
    }

    public func moveHosts(ids: Set<UUID>, toGroupId groupId: UUID?) {
        guard !ids.isEmpty else { return }
        if let groupId, !groups.contains(where: { $0.id == groupId }) {
            return
        }
        let now = Date()
        var didChange = false
        for idx in hosts.indices where ids.contains(hosts[idx].id) {
            if hosts[idx].groupId != groupId {
                hosts[idx].groupId = groupId
                hosts[idx].updatedAt = now
                didChange = true
            }
        }
        if didChange {
            scheduleSave()
        }
    }

    public func markHostConnected(id: UUID) {
        guard let idx = hosts.firstIndex(where: { $0.id == id }) else { return }
        let now = Date()
        hosts[idx].lastConnectedAt = now
        hosts[idx].updatedAt = now
        scheduleSave()
    }

    public func upsertGroup(_ group: HostGroup) {
        if let idx = groups.firstIndex(where: { $0.id == group.id }) {
            groups[idx] = group
        } else {
            groups.append(group)
        }
        scheduleSave()
    }

    public func deleteGroup(id: UUID) {
        let now = Date()
        groups.removeAll { $0.id == id }
        for idx in hosts.indices where hosts[idx].groupId == id {
            hosts[idx].groupId = nil
            hosts[idx].updatedAt = now
        }
        for idx in snippets.indices {
            let before = snippets[idx].scope
            snippets[idx].scope.pruneDeletedGroup(id)
            if snippets[idx].scope != before {
                snippets[idx].updatedAt = now
            }
        }
        scheduleSave()
    }

    public func upsertSnippet(_ snippet: Snippet) {
        var updated = snippet
        updated.category = Snippet.normalizeCategory(updated.category)
        updated.subCategory = Snippet.normalizeSubCategory(updated.subCategory)
        updated.updatedAt = Date()
        if let idx = snippets.firstIndex(where: { $0.id == updated.id }) {
            snippets[idx] = updated
        } else {
            snippets.append(updated)
        }
        scheduleSave()
    }

    public func deleteSnippet(id: UUID) {
        deleteSnippets(ids: [id])
    }

    public func deleteSnippets(ids: Set<UUID>) {
        guard !ids.isEmpty else { return }
        let previousCount = snippets.count
        snippets.removeAll { ids.contains($0.id) }
        if snippets.count != previousCount {
            scheduleSave()
        }
    }

    public func updateSnippetsCategory(ids: Set<UUID>, category: String, subCategory: String? = nil) {
        guard !ids.isEmpty else { return }
        let normalized = Snippet.normalizeCategory(category)
        let normalizedSub = Snippet.normalizeSubCategory(subCategory)
        let now = Date()
        var didChange = false
        for idx in snippets.indices where ids.contains(snippets[idx].id) {
            if snippets[idx].category != normalized || snippets[idx].normalizedSubCategory != normalizedSub {
                snippets[idx].category = normalized
                snippets[idx].subCategory = normalizedSub
                snippets[idx].updatedAt = now
                didChange = true
            }
        }
        if didChange {
            scheduleSave()
        }
    }

    public func renameSnippetSubCategory(inCategory category: String, from oldName: String, to newName: String) {
        let targetCategory = Snippet.normalizeCategory(category, fallback: "未分组")
        guard let sourceSub = Snippet.normalizeSubCategory(oldName) else { return }
        guard let targetSub = Snippet.normalizeSubCategory(newName), sourceSub != targetSub else { return }

        let now = Date()
        var didChange = false
        for idx in snippets.indices {
            let itemCategory = Snippet.normalizeCategory(snippets[idx].category, fallback: "未分组")
            if itemCategory == targetCategory, snippets[idx].normalizedSubCategory == sourceSub {
                snippets[idx].subCategory = targetSub
                snippets[idx].updatedAt = now
                didChange = true
            }
        }
        if didChange {
            scheduleSave()
        }
    }

    public func dissolveSnippetSubCategory(inCategory category: String, name: String) {
        let targetCategory = Snippet.normalizeCategory(category, fallback: "未分组")
        guard let sourceSub = Snippet.normalizeSubCategory(name) else { return }

        let now = Date()
        var didChange = false
        for idx in snippets.indices {
            let itemCategory = Snippet.normalizeCategory(snippets[idx].category, fallback: "未分组")
            if itemCategory == targetCategory, snippets[idx].normalizedSubCategory == sourceSub {
                snippets[idx].subCategory = nil
                snippets[idx].updatedAt = now
                didChange = true
            }
        }
        if didChange {
            scheduleSave()
        }
    }

    public func recordSnippetUsage(id: UUID) {
        guard let idx = snippets.firstIndex(where: { $0.id == id }) else { return }
        let now = Date()
        snippets[idx].usageCount += 1
        snippets[idx].lastUsedAt = now
        snippets[idx].updatedAt = now
        scheduleSave()
    }

    /// Updates host-level enable/exclude bindings for multiple snippets atomically
    /// (used by HostEditorSheet reverse binding).
    public func updateSnippetsHostBinding(
        hostId: UUID,
        groupId: UUID?,
        snippetEnabledStates: [UUID: Bool]
    ) {
        guard !snippetEnabledStates.isEmpty else { return }
        let now = Date()
        var didChange = false
        for idx in snippets.indices {
            let snippetId = snippets[idx].id
            guard let desiredEnabled = snippetEnabledStates[snippetId] else { continue }
            var updatedScope = snippets[idx].scope
            updatedScope.setEnabled(desiredEnabled, forHostId: hostId, groupId: groupId)
            if updatedScope != snippets[idx].scope {
                snippets[idx].scope = updatedScope
                snippets[idx].updatedAt = now
                didChange = true
            }
        }
        if didChange {
            scheduleSave()
        }
    }

    public func upsertKey(_ key: SSHKeyEntry) {
        let previousSecretId: String?
        if let idx = keys.firstIndex(where: { $0.id == key.id }) {
            previousSecretId = keys[idx].passphraseSecretId
            keys[idx] = key
        } else {
            previousSecretId = nil
            keys.append(key)
        }
        if let oldSecretId = previousSecretId, !oldSecretId.isEmpty, oldSecretId != key.passphraseSecretId {
            pendingOrphanSecretIds.insert(oldSecretId)
        }
        scheduleSave()
    }

    public func deleteKey(id: UUID) {
        let removedSecretIds = Set(
            keys.filter { $0.id == id }.compactMap(\.passphraseSecretId).filter { !$0.isEmpty }
        )
        keys.removeAll { $0.id == id }
        for idx in hosts.indices where hosts[idx].keyId == id {
            hosts[idx].keyId = nil
        }
        for idx in groups.indices where groups[idx].defaultKeyId == id {
            groups[idx].defaultKeyId = nil
        }
        if !removedSecretIds.isEmpty {
            pendingOrphanSecretIds.formUnion(removedSecretIds)
        }
        scheduleSave()
    }

    public func upsertPortForward(_ rule: PortForwardRule) {
        if let idx = portForwards.firstIndex(where: { $0.id == rule.id }) {
            portForwards[idx] = rule
        } else {
            portForwards.append(rule)
        }
        scheduleSave()
    }

    public func deletePortForward(id: UUID) {
        portForwards.removeAll { $0.id == id }
        scheduleSave()
    }

    // MARK: - Private Helpers

    private struct JumpBindingEndpoint: Equatable {
        let hostname: String
        let port: Int?
        let username: String
    }

    private struct PasswordBindingEndpoint: Equatable {
        let hostname: String
        let port: Int?
        let username: String
        let jumpEndpoint: JumpBindingEndpoint?
    }

    private static func passwordBindingEndpoint(
        for host: Host,
        hostsById: [UUID: Host]
    ) -> PasswordBindingEndpoint {
        let hostname = host.hostname.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let port: Int? = host.port > 0 ? host.port : nil
        let username = host.username.trimmingCharacters(in: .whitespacesAndNewlines)

        var jumpEndpoint: JumpBindingEndpoint? = nil
        if let jid = host.jumpHostId,
           jid != host.id,
           let jHost = hostsById[jid] {
            let jHostname = jHost.hostname.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if !jHostname.isEmpty {
                jumpEndpoint = JumpBindingEndpoint(
                    hostname: jHostname,
                    port: jHost.port > 0 ? jHost.port : nil,
                    username: jHost.username.trimmingCharacters(in: .whitespacesAndNewlines)
                )
            }
        }

        return PasswordBindingEndpoint(
            hostname: hostname,
            port: port,
            username: username,
            jumpEndpoint: jumpEndpoint
        )
    }

    private static func normalizedKeyPath(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        return (trimmed as NSString).expandingTildeInPath
    }

    private static func validateUniqueEntityIDs(in snapshot: VaultSnapshot) throws {
        func check<T: Identifiable>(_ items: [T], collection: String) throws where T.ID == UUID {
            var seen = Set<UUID>()
            seen.reserveCapacity(items.count)
            for item in items {
                if !seen.insert(item.id).inserted {
                    throw VaultStoreError.duplicateEntityID(collection: collection, id: item.id)
                }
            }
        }
        try check(snapshot.groups, collection: "groups")
        try check(snapshot.hosts, collection: "hosts")
        try check(snapshot.keys, collection: "keys")
        try check(snapshot.snippets, collection: "snippets")
        try check(snapshot.portForwards, collection: "portForwards")
    }

    private static func collectReferencedSecretIds(hosts: [Host], keys: [SSHKeyEntry]) -> Set<String> {
        var ids = Set<String>()
        for host in hosts {
            if let secretId = host.passwordSecretId, !secretId.isEmpty {
                ids.insert(secretId)
            }
        }
        for key in keys {
            if let secretId = key.passphraseSecretId, !secretId.isEmpty {
                ids.insert(secretId)
            }
        }
        return ids
    }

    private func cleanupPendingOrphanSecrets(forPersistedSnapshot snapshot: VaultSnapshot) {
        guard !pendingOrphanSecretIds.isEmpty else {
            lastSaveError = lastSecretCleanupError
            return
        }

        let persistedReferenced = Self.collectReferencedSecretIds(hosts: snapshot.hosts, keys: snapshot.keys)
        let currentReferenced = Self.collectReferencedSecretIds(hosts: hosts, keys: keys)
        var cleanupErrorMessage: String? = nil

        for secretId in pendingOrphanSecretIds.sorted() {
            if persistedReferenced.contains(secretId) || currentReferenced.contains(secretId) {
                if currentReferenced.contains(secretId) {
                    pendingOrphanSecretIds.remove(secretId)
                }
                continue
            }
            do {
                try secrets.deleteSecret(forKey: secretId)
                pendingOrphanSecretIds.remove(secretId)
            } catch {
                cleanupErrorMessage = error.localizedDescription
            }
        }

        if let cleanupErrorMessage {
            lastSecretCleanupError = cleanupErrorMessage
            lastSaveError = cleanupErrorMessage
        } else if pendingOrphanSecretIds.isEmpty {
            lastSecretCleanupError = nil
            lastSaveError = nil
        } else {
            lastSaveError = lastSecretCleanupError
        }
    }

    private func makeSnapshot() -> VaultSnapshot {
        VaultSnapshot(
            schemaVersion: 1,
            groups: groups,
            hosts: hosts,
            keys: keys,
            snippets: snippets,
            portForwards: portForwards,
            settings: settings
        )
    }

    private func cancelPendingSave() {
        pendingSaveTask?.cancel()
        pendingSaveTask = nil
        hasPendingSave = false
    }

    private func dispatchBackgroundSave() {
        guard !isCorruptVaultLocked, hasPendingSave else {
            pendingSaveTask = nil
            return
        }
        hasPendingSave = false
        pendingSaveTask = nil

        let snapshot = makeSnapshot()
        let dir = dataDirectory
        let fileURL = vaultFileURL
        let trackingBox = persistBox

        ioQueue.async { [weak self] in
            do {
                try Self.persistSnapshot(snapshot, to: fileURL, in: dir, pretty: false)
                trackingBox.recordPersisted(snapshot)
                Task { @MainActor [weak self] in
                    _ = trackingBox.takeLastPersistedSnapshot()
                    self?.cleanupPendingOrphanSecrets(forPersistedSnapshot: snapshot)
                }
            } catch {
                let message = error.localizedDescription
                Task { @MainActor [weak self] in
                    self?.lastSaveError = message
                }
            }
        }
    }

    private nonisolated static func persistSnapshot(
        _ snapshot: VaultSnapshot,
        to fileURL: URL,
        in directory: URL,
        pretty: Bool
    ) throws {
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        let encoder = pretty ? makePrettyEncoder() : makeCompactEncoder()
        let data = try encoder.encode(snapshot)
        try data.write(to: fileURL, options: .atomic)
    }

    private static func resolveDataDirectory(explicit: URL?) -> URL {
        if let explicit {
            return explicit
        }
        if let envDir = ProcessInfo.processInfo.environment["TERMFLOW_DATA_DIR"],
           !envDir.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return URL(fileURLWithPath: (envDir as NSString).expandingTildeInPath, isDirectory: true)
        }
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support", isDirectory: true)
        return appSupport.appendingPathComponent("TermFlow", isDirectory: true)
    }

    private static func backupCorruptVault(at vaultURL: URL, in directory: URL) -> String? {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyyMMdd-HHmmss-SSS"
        let stamp = formatter.string(from: Date())
        let backupName = "vault.corrupt-\(stamp).json"
        let backupURL = directory.appendingPathComponent(backupName, isDirectory: false)
        do {
            try FileManager.default.copyItem(at: vaultURL, to: backupURL)
            return backupName
        } catch {
            return nil
        }
    }

    private nonisolated static func makePrettyEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }

    private nonisolated static func makeCompactEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }

    private static func makeDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }

    private static func mergeById<T: Identifiable>(existing: [T], incoming: [T]) -> [T] {
        var result = existing
        var indexById: [T.ID: Int] = Dictionary(
            uniqueKeysWithValues: result.enumerated().map { ($0.element.id, $0.offset) }
        )
        for item in incoming {
            if let idx = indexById[item.id] {
                result[idx] = item
            } else {
                indexById[item.id] = result.count
                result.append(item)
            }
        }
        return result
    }
}
