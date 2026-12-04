import Darwin
import Foundation

public struct CommandHistorySnapshot: Codable, Sendable {
    public var schemaVersion: Int
    public var scopes: [String: [String]]
    public var scopeOrder: [String]?

    public init(schemaVersion: Int = 1, scopes: [String: [String]] = [:], scopeOrder: [String]? = nil) {
        self.schemaVersion = schemaVersion
        self.scopes = scopes
        self.scopeOrder = scopeOrder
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

        snapshot = CommandHistorySnapshot(schemaVersion: 1, scopes: scopes, scopeOrder: scopeOrder)
        persistAsync(snapshot)
        lock.unlock()

        return true
    }

    public func clear(hostId: UUID?) {
        let scope = Self.scopeKey(for: hostId)
        let snapshot: CommandHistorySnapshot
        lock.lock()
        scopes.removeValue(forKey: scope)
        scopeOrder.removeAll(where: { $0 == scope })
        snapshot = CommandHistorySnapshot(schemaVersion: 1, scopes: scopes, scopeOrder: scopeOrder)
        persistAsync(snapshot)
        lock.unlock()
    }

    public func flushForTesting() {
        ioQueue.sync {}
    }

    // MARK: - Private

    private static func looksLikeSensitiveCommand(_ command: String) -> Bool {
        let normalizedUpper = command.uppercased().replacingOccurrences(of: "\t", with: " ")
        let sensitiveTokens = [
            "PASSWORD=",
            "PASSWD=",
            "PASSPHRASE=",
            "SECRET=",
            "SECRET_KEY=",
            "SECRET_ACCESS_KEY=",
            "API_KEY=",
            "APIKEY=",
            "AUTH_TOKEN=",
            "ACCESS_TOKEN=",
            "TOKEN=",
            "PRIVATE_KEY=",
            "SSHPASS ",
            "SSHPASS=",
            "BEARER ",
            "AUTHORIZATION: "
        ]
        for token in sensitiveTokens {
            if normalizedUpper.contains(token) {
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

            var sanitizedScopes: [String: [String]] = [:]
            for (scope, commands) in decoded.scopes {
                var deduped: [String] = []
                var seen = Set<String>()
                for cmd in commands where !cmd.isEmpty {
                    if seen.insert(cmd).inserted {
                        deduped.append(cmd)
                        if deduped.count >= maxEntriesPerScope {
                            break
                        }
                    }
                }
                if !deduped.isEmpty {
                    sanitizedScopes[scope] = deduped
                }
            }

            var ordered: [String] = []
            var seenOrder = Set<String>()
            if let persistedOrder = decoded.scopeOrder {
                for scope in persistedOrder where sanitizedScopes[scope] != nil {
                    if seenOrder.insert(scope).inserted {
                        ordered.append(scope)
                    }
                }
            }

            var remaining = sanitizedScopes.keys.filter { !seenOrder.contains($0) }.sorted()
            if decoded.scopeOrder == nil, let localIdx = remaining.firstIndex(of: Self.localScope) {
                remaining.remove(at: localIdx)
                remaining.insert(Self.localScope, at: 0)
            }
            for scope in remaining {
                if seenOrder.insert(scope).inserted {
                    ordered.append(scope)
                }
            }

            while ordered.count > maxScopes, let evicted = ordered.popLast() {
                sanitizedScopes.removeValue(forKey: evicted)
            }

            lock.lock()
            self.scopes = sanitizedScopes
            self.scopeOrder = ordered
            lock.unlock()
        } catch {
            // Preserve corrupt history file with 0600 permissions and collision-free timestamp.
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = TimeZone(secondsFromGMT: 0)
            formatter.dateFormat = "yyyyMMdd-HHmmss-SSS"
            let stamp = formatter.string(from: Date())
            let dirURL = fileURL.deletingLastPathComponent()
            var backupURL = dirURL.appendingPathComponent("command-history.corrupt.\(stamp).json", isDirectory: false)
            if fm.fileExists(atPath: backupURL.path) {
                backupURL = dirURL.appendingPathComponent("command-history.corrupt.\(stamp)-\(UUID().uuidString.prefix(8)).json", isDirectory: false)
            }
            try? fm.moveItem(at: fileURL, to: backupURL)
            try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: backupURL.path)
        }
    }

    private func persistAsync(_ snapshot: CommandHistorySnapshot) {
        let targetURL = self.fileURL
        ioQueue.async {
            let fm = FileManager.default
            let dirURL = targetURL.deletingLastPathComponent()
            do {
                if !fm.fileExists(atPath: dirURL.path) {
                    try fm.createDirectory(at: dirURL, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                }
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
                let data = try encoder.encode(snapshot)
                try Self.writeAtomicSecureFile(data: data, to: targetURL, mode: 0o600)
            } catch {
                // Best-effort persistence; history stays available in memory.
            }
        }
    }

    private static func writeAtomicSecureFile(data: Data, to destinationURL: URL, mode: mode_t = 0o600) throws {
        let dir = destinationURL.deletingLastPathComponent()
        let tempURL = dir.appendingPathComponent(".\(destinationURL.lastPathComponent).tmp-\(UUID().uuidString)")
        let fd = Darwin.open(tempURL.path, O_WRONLY | O_CREAT | O_EXCL, mode)
        guard fd >= 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        var succeeded = false
        defer {
            _ = Darwin.close(fd)
            if !succeeded {
                _ = Darwin.unlink(tempURL.path)
            }
        }
        _ = Darwin.fchmod(fd, mode)
        try data.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return }
            var offset = 0
            let total = rawBuf.count
            while offset < total {
                let written = Darwin.write(fd, base.advanced(by: offset), total - offset)
                if written < 0 {
                    if errno == EINTR { continue }
                    throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
                }
                offset += written
            }
        }
        _ = Darwin.fsync(fd)
        if Darwin.rename(tempURL.path, destinationURL.path) != 0 {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        succeeded = true
    }
}
