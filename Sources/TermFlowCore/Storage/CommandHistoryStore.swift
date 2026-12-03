import Foundation

public struct CommandHistorySnapshot: Codable, Sendable {
    public var schemaVersion: Int
    public var scopes: [String: [String]]

    public init(schemaVersion: Int = 1, scopes: [String: [String]] = [:]) {
        self.schemaVersion = schemaVersion
        self.scopes = scopes
    }
}

/// Persists recent terminal commands per host scope (or "local") for inline autocomplete.
/// Uses atomic 0600 writes on a background queue and backs up corrupt files instead of silently overwriting them.
public final class CommandHistoryStore: @unchecked Sendable {
    public static let localScope = "local"

    private let fileURL: URL
    private let maxEntriesPerScope: Int
    private let maxScopes: Int
    private let lock = NSLock()
    private let ioQueue = DispatchQueue(label: "com.termflow.core.command-history.io", qos: .utility)

    private var scopes: [String: [String]] = [:]
    private var scopeOrder: [String] = []

    public init(
        dataDirectory: URL,
        maxEntriesPerScope: Int = 200,
        maxScopes: Int = 128
    ) {
        self.fileURL = dataDirectory.appendingPathComponent("command-history.json", isDirectory: false)
        self.maxEntriesPerScope = max(10, maxEntriesPerScope)
        self.maxScopes = max(4, maxScopes)
        loadFromDisk()
    }

    public static func scopeKey(for hostId: UUID?) -> String {
        hostId?.uuidString ?? localScope
    }

    public func commands(for hostId: UUID?) -> [String] {
        commands(forScope: Self.scopeKey(for: hostId))
    }

    public func commands(forScope scope: String) -> [String] {
        lock.lock()
        defer { lock.unlock() }
        return scopes[scope] ?? []
    }

    @discardableResult
    public func record(rawCommand: String, hostId: UUID?) -> Bool {
        record(rawCommand: rawCommand, scope: Self.scopeKey(for: hostId))
    }

    @discardableResult
    public func record(rawCommand: String, scope: String) -> Bool {
        // Respect standard shell privacy convention: leading space skips history.
        guard !rawCommand.hasPrefix(" "), !rawCommand.hasPrefix("\t") else {
            return false
        }
        guard !rawCommand.contains("\n"), !rawCommand.contains("\r") else {
            return false
        }

        let trimmed = rawCommand.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 2, trimmed.count <= 1024 else {
            return false
        }
        guard !trimmed.hasPrefix("#") else {
            return false
        }
        guard !Self.looksLikeSensitiveCommand(trimmed) else {
            return false
        }

        let snapshot: CommandHistorySnapshot
        lock.lock()
        var list = scopes[scope] ?? []
        if let existingIdx = list.firstIndex(of: trimmed) {
            list.remove(at: existingIdx)
        }
        list.insert(trimmed, at: 0)
        if list.count > maxEntriesPerScope {
            list.removeLast(list.count - maxEntriesPerScope)
        }
        scopes[scope] = list

        if let idx = scopeOrder.firstIndex(of: scope) {
            scopeOrder.remove(at: idx)
        }
        scopeOrder.insert(scope, at: 0)
        while scopeOrder.count > maxScopes, let evicted = scopeOrder.popLast() {
            scopes.removeValue(forKey: evicted)
        }

        snapshot = CommandHistorySnapshot(schemaVersion: 1, scopes: scopes)
        lock.unlock()

        persistAsync(snapshot)
        return true
    }

    public func clear(hostId: UUID?) {
        let scope = Self.scopeKey(for: hostId)
        let snapshot: CommandHistorySnapshot
        lock.lock()
        scopes.removeValue(forKey: scope)
        scopeOrder.removeAll(where: { $0 == scope })
        snapshot = CommandHistorySnapshot(schemaVersion: 1, scopes: scopes)
        lock.unlock()
        persistAsync(snapshot)
    }

    public func flushForTesting() {
        ioQueue.sync {}
    }

    // MARK: - Private

    private static func looksLikeSensitiveCommand(_ command: String) -> Bool {
        let upper = command.uppercased()
        let sensitiveTokens = [
            "PASSWORD=",
            "PASSWD=",
            "SECRET=",
            "API_KEY=",
            "APIKEY=",
            "AUTH_TOKEN=",
            "ACCESS_TOKEN=",
            "PRIVATE_KEY=",
            "SSHPASS "
        ]
        for token in sensitiveTokens {
            if upper.contains(token) {
                return true
            }
        }
        return false
    }

    private func loadFromDisk() {
        let fm = FileManager.default
        guard fm.fileExists(atPath: fileURL.path) else { return }
        do {
            let data = try Data(contentsOf: fileURL)
            let decoded = try JSONDecoder().decode(CommandHistorySnapshot.self, from: data)
            lock.lock()
            self.scopes = decoded.scopes
            self.scopeOrder = Array(decoded.scopes.keys)
            lock.unlock()
        } catch {
            // Preserve corrupt history file rather than silently overwriting it.
            let stamp = Int(Date().timeIntervalSince1970)
            let backupURL = fileURL
                .deletingLastPathComponent()
                .appendingPathComponent("command-history.corrupt.\(stamp).json", isDirectory: false)
            try? fm.moveItem(at: fileURL, to: backupURL)
        }
    }

    private func persistAsync(_ snapshot: CommandHistorySnapshot) {
        let targetURL = self.fileURL
        ioQueue.async {
            let fm = FileManager.default
            let dirURL = targetURL.deletingLastPathComponent()
            do {
                if !fm.fileExists(atPath: dirURL.path) {
                    try fm.createDirectory(at: dirURL, withIntermediateDirectories: true)
                }
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
                let data = try encoder.encode(snapshot)
                let tmpURL = dirURL.appendingPathComponent(".command-history-\(UUID().uuidString).tmp", isDirectory: false)
                try data.write(to: tmpURL, options: .atomic)
                try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: tmpURL.path)
                _ = try fm.replaceItemAt(targetURL, withItemAt: tmpURL)
                try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: targetURL.path)
            } catch {
                // Best-effort persistence; history stays available in memory.
            }
        }
    }
}
