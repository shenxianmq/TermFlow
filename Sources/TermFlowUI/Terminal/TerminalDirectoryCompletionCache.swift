import Foundation
import TermFlowCore

/// In-memory TTL + single-flight cache for terminal path completion listings (remote SFTP or local FS).
@MainActor
public final class TerminalDirectoryCompletionCache {
    private struct CacheEntry {
        let entries: [SFTPEntry]
        let timestamp: CFAbsoluteTime
        let isError: Bool
    }

    private let freshTTLSeconds: TimeInterval
    private let staleTTLSeconds: TimeInterval
    private let errorBackoffSeconds: TimeInterval
    private let maxCachedDirectories: Int

    private var cache: [String: CacheEntry] = [:]
    private var inFlightTasks: [String: Task<Void, Never>] = [:]
    private var generation: UInt64 = 0

    public init(
        ttlSeconds: TimeInterval = 15.0,
        staleTTLSeconds: TimeInterval? = nil,
        errorBackoffSeconds: TimeInterval = 8.0,
        maxCachedDirectories: Int = 64
    ) {
        self.freshTTLSeconds = ttlSeconds
        self.staleTTLSeconds = max(ttlSeconds, staleTTLSeconds ?? (ttlSeconds * 6.0))
        self.errorBackoffSeconds = errorBackoffSeconds
        self.maxCachedDirectories = max(8, maxCachedDirectories)
    }

    public var hasActiveTasks: Bool {
        !inFlightTasks.isEmpty
    }

    /// Returns cached entries if within `staleTTLSeconds` (supports instant 0ms stale-while-revalidate).
    public func cachedEntries(for directory: String, now: CFAbsoluteTime = CFAbsoluteTimeGetCurrent()) -> [SFTPEntry]? {
        guard let entry = cache[directory], !entry.isError else { return nil }
        if now - entry.timestamp > staleTTLSeconds {
            return nil
        }
        return entry.entries
    }

    /// Returns `true` when cached entries exist and are still fresh (no background refresh needed).
    public func isFresh(for directory: String, now: CFAbsoluteTime = CFAbsoluteTimeGetCurrent()) -> Bool {
        guard let entry = cache[directory], !entry.isError else { return false }
        return (now - entry.timestamp) <= freshTTLSeconds
    }

    public func isInErrorBackoff(for directory: String, now: CFAbsoluteTime = CFAbsoluteTimeGetCurrent()) -> Bool {
        guard let entry = cache[directory], entry.isError else { return false }
        return (now - entry.timestamp) <= errorBackoffSeconds
    }

    public func seedEntries(_ entries: [SFTPEntry], for directory: String) {
        storeCacheEntry(CacheEntry(entries: entries, timestamp: CFAbsoluteTimeGetCurrent(), isError: false), for: directory)
    }

    public func invalidate(directory: String) {
        cache.removeValue(forKey: directory)
    }

    public func invalidateAll() {
        generation &+= 1
        cache.removeAll()
        cancelAll()
    }

    public func fetchIfNeeded(
        directory: String,
        fetcher: @escaping @Sendable (String) async throws -> [SFTPEntry],
        onLoaded: @escaping @MainActor (String, [SFTPEntry]) -> Void
    ) {
        let now = CFAbsoluteTimeGetCurrent()
        if isFresh(for: directory, now: now) {
            return
        }
        if isInErrorBackoff(for: directory, now: now) {
            return
        }
        if inFlightTasks[directory] != nil {
            return
        }

        let previousEntries = cache[directory].flatMap { $0.isError ? nil : $0.entries }
        let expectedGeneration = self.generation
        let task = Task { [weak self] in
            do {
                let entries = try await fetcher(directory)
                guard !Task.isCancelled else {
                    self?.inFlightTasks.removeValue(forKey: directory)
                    return
                }
                guard let self, self.generation == expectedGeneration else { return }
                self.inFlightTasks.removeValue(forKey: directory)
                self.storeCacheEntry(
                    CacheEntry(entries: entries, timestamp: CFAbsoluteTimeGetCurrent(), isError: false),
                    for: directory
                )
                // Skip redundant UI refresh when background revalidation returns identical entries.
                if previousEntries == nil || previousEntries != entries {
                    onLoaded(directory, entries)
                }
            } catch {
                guard let self else { return }
                self.inFlightTasks.removeValue(forKey: directory)
                if !Task.isCancelled && self.generation == expectedGeneration {
                    // Only overwrite cache with error backoff if we had no usable stale entries.
                    if previousEntries == nil {
                        self.storeCacheEntry(
                            CacheEntry(entries: [], timestamp: CFAbsoluteTimeGetCurrent(), isError: true),
                            for: directory
                        )
                    }
                }
            }
        }
        inFlightTasks[directory] = task
    }

    public func cancelAll() {
        let tasks = Array(inFlightTasks.values)
        inFlightTasks.removeAll()
        for task in tasks {
            task.cancel()
        }
    }

    @discardableResult
    public func cancelAndAwaitAll(timeoutNanoseconds: UInt64 = 1_500_000_000) async -> Bool {
        let tasks = Array(inFlightTasks.values)
        inFlightTasks.removeAll()
        guard !tasks.isEmpty else { return true }
        for task in tasks {
            task.cancel()
        }

        return await withTaskGroup(of: Bool.self) { group in
            group.addTask {
                for task in tasks {
                    await task.value
                }
                return true
            }
            group.addTask {
                try? await Task.sleep(nanoseconds: timeoutNanoseconds)
                return false
            }
            let first = await group.next() ?? false
            group.cancelAll()
            return first
        }
    }

    // MARK: - Path Conversion Helpers

    /// Converts a normalized terminal directory ("~", "~/sub", "/srv/deploy", "/")
    /// to an SFTP batch path where "." represents remote $HOME.
    public nonisolated static func sftpPath(from normalizedDirectory: String) -> String {
        if normalizedDirectory == "~" || normalizedDirectory == "~/" || normalizedDirectory.isEmpty {
            return "."
        }
        if normalizedDirectory.hasPrefix("~/") {
            let rel = String(normalizedDirectory.dropFirst(2))
            return rel.isEmpty ? "." : rel
        }
        return normalizedDirectory
    }

    /// Converts a normalized terminal directory to a local filesystem URL.
    public nonisolated static func localURL(from normalizedDirectory: String) -> URL {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        if normalizedDirectory == "~" || normalizedDirectory == "~/" || normalizedDirectory.isEmpty {
            return URL(fileURLWithPath: home, isDirectory: true)
        }
        if normalizedDirectory.hasPrefix("~/") {
            let rel = String(normalizedDirectory.dropFirst(2))
            return URL(fileURLWithPath: home, isDirectory: true).appendingPathComponent(rel, isDirectory: true)
        }
        return URL(fileURLWithPath: normalizedDirectory, isDirectory: true)
    }

    private func storeCacheEntry(_ entry: CacheEntry, for directory: String) {
        if cache.count >= maxCachedDirectories && cache[directory] == nil {
            if let oldestKey = cache.min(by: { $0.value.timestamp < $1.value.timestamp })?.key {
                cache.removeValue(forKey: oldestKey)
            }
        }
        cache[directory] = entry
    }
}
