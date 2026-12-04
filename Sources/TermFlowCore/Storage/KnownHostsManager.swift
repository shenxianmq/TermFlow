import CryptoKit
import Darwin
import Foundation

public enum KnownHostsError: Error, LocalizedError, Sendable {
    case invalidLineNumber(Int)
    case entryMismatch(String)

    public var errorDescription: String? {
        switch self {
        case .invalidLineNumber(let line):
            return "Invalid known_hosts line number: \(line)."
        case .entryMismatch(let detail):
            return "known_hosts entry no longer matches the file on disk: \(detail)"
        }
    }
}

public struct KnownHostsManager: Sendable {
    public let fileURL: URL

    public init(fileURL: URL? = nil) {
        if let fileURL {
            self.fileURL = fileURL
        } else {
            self.fileURL = FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent(".ssh", isDirectory: true)
                .appendingPathComponent("known_hosts", isDirectory: false)
        }
    }

    public func loadEntries() throws -> [KnownHostEntry] {
        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            return []
        }

        let content = try String(contentsOf: fileURL, encoding: .utf8)
        let parsed = splitLines(content)
        var entries: [KnownHostEntry] = []

        for (zeroIndex, rawLine) in parsed.lines.enumerated() {
            let lineNumber = zeroIndex + 1
            if let entry = parseLine(rawLine, lineNumber: lineNumber) {
                entries.append(entry)
            }
        }

        return entries
    }

    public func removeEntry(_ entry: KnownHostEntry) throws {
        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            throw KnownHostsError.entryMismatch("known_hosts file does not exist.")
        }

        let content = try String(contentsOf: fileURL, encoding: .utf8)
        var parsed = splitLines(content)
        let zeroIndex = entry.lineNumber - 1

        guard zeroIndex >= 0 && zeroIndex < parsed.lines.count else {
            throw KnownHostsError.entryMismatch("line \(entry.lineNumber) is out of range (file has \(parsed.lines.count) lines).")
        }

        guard let current = parseLine(parsed.lines[zeroIndex], lineNumber: entry.lineNumber),
              current.hostPattern == entry.hostPattern,
              current.keyType == entry.keyType,
              (entry.keyPreview.isEmpty || current.keyPreview == entry.keyPreview)
        else {
            throw KnownHostsError.entryMismatch("line \(entry.lineNumber) changed on disk; expected \(entry.hostPattern) (\(entry.keyType)).")
        }

        parsed.lines.remove(at: zeroIndex)
        try writeLinesAtomically(parsed)
    }

    public func removeEntry(lineNumber: Int) throws {
        guard lineNumber >= 1 else {
            throw KnownHostsError.invalidLineNumber(lineNumber)
        }
        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            throw KnownHostsError.invalidLineNumber(lineNumber)
        }

        let content = try String(contentsOf: fileURL, encoding: .utf8)
        var parsed = splitLines(content)
        let zeroIndex = lineNumber - 1
        guard zeroIndex >= 0 && zeroIndex < parsed.lines.count else {
            throw KnownHostsError.invalidLineNumber(lineNumber)
        }

        parsed.lines.remove(at: zeroIndex)
        try writeLinesAtomically(parsed)
    }

    /// Removes the offending host-key entry (and any other entries for the exact same host identifier)
    /// from the `known_hosts` file indicated by `mismatch`. Preserves other hosts on comma-separated lines.
    /// Returns the number of modified or removed entries.
    @discardableResult
    public func removeConflictingEntries(
        for mismatch: SSHHostKeyMismatch,
        fallbackHostIdentifier: String? = nil
    ) throws -> Int {
        let trimmedPath = mismatch.knownHostsPath.trimmingCharacters(in: .whitespacesAndNewlines)
        let expandedPath = (trimmedPath as NSString).expandingTildeInPath
        let targetURL = trimmedPath.isEmpty ? self.fileURL : URL(fileURLWithPath: expandedPath)
        if targetURL.standardizedFileURL != self.fileURL.standardizedFileURL {
            return try KnownHostsManager(fileURL: targetURL).removeConflictingEntries(
                for: mismatch,
                fallbackHostIdentifier: fallbackHostIdentifier
            )
        }

        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            return 0
        }

        let content = try String(contentsOf: fileURL, encoding: .utf8)
        var parsed = splitLines(content)

        let targetHost: String? = {
            let primary = mismatch.hostIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if !primary.isEmpty { return primary }
            let fallback = fallbackHostIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return fallback.isEmpty ? nil : fallback
        }()

        var updatedLines: [String] = []
        updatedLines.reserveCapacity(parsed.lines.count)
        var affectedCount = 0

        for (zeroIndex, rawLine) in parsed.lines.enumerated() {
            let lineNumber = zeroIndex + 1
            let isOffendingLine = (mismatch.offendingLineNumber == lineNumber)

            if let entry = parseLine(rawLine, lineNumber: lineNumber) {
                if let host = targetHost,
                   let strippedLine = stripHost(host, from: rawLine, hostPattern: entry.hostPattern) {
                    affectedCount += 1
                    if let remaining = strippedLine {
                        updatedLines.append(remaining)
                    }
                    continue
                }

                if isOffendingLine {
                    affectedCount += 1
                    continue
                }
            } else if isOffendingLine {
                let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty && !trimmed.hasPrefix("#") {
                    affectedCount += 1
                    continue
                }
            }

            updatedLines.append(rawLine)
        }

        guard affectedCount > 0 else {
            return 0
        }

        parsed.lines = updatedLines
        try writeLinesAtomically(parsed)
        return affectedCount
    }

    /// If `hostPattern` matches `targetHost` (either directly or inside a comma-separated list),
    /// returns `.some(nil)` to remove the whole line or `.some(updatedLine)` to keep sibling hosts.
    /// Returns `nil` when the line does not match `targetHost`.
    private func stripHost(_ targetHost: String, from rawLine: String, hostPattern: String) -> String?? {
        if hostPattern.hasPrefix("|") {
            return Self.matchesHashedHost(hostPattern, targetHost: targetHost) ? .some(nil) : nil
        }

        let targetLower = targetHost.lowercased()
        let hosts = hostPattern.split(separator: ",", omittingEmptySubsequences: false).map(String.init)
        let hasMatch = hosts.contains { $0.lowercased() == targetLower }
        guard hasMatch else { return nil }

        let remainingHosts = hosts.filter { $0.lowercased() != targetLower && !$0.isEmpty }
        if remainingHosts.isEmpty {
            return .some(nil)
        }

        let replacementPattern = remainingHosts.joined(separator: ",")
        if let range = rawLine.range(of: hostPattern) {
            var updated = rawLine
            updated.replaceSubrange(range, with: replacementPattern)
            return .some(updated)
        }
        return .some(nil)
    }

    // MARK: - Private Helpers

    private struct SplitFile {
        var lines: [String]
        var hadTrailingNewline: Bool
        var usesCRLF: Bool
    }

    private func splitLines(_ content: String) -> SplitFile {
        let hadTrailingNewline = content.hasSuffix("\n")
        let usesCRLF = content.contains("\r\n")
        var rawLines = content.components(separatedBy: "\n")
        if hadTrailingNewline, rawLines.last == "" {
            rawLines.removeLast()
        }
        let cleaned = rawLines.map { line -> String in
            line.hasSuffix("\r") ? String(line.dropLast()) : line
        }
        return SplitFile(lines: cleaned, hadTrailingNewline: hadTrailingNewline, usesCRLF: usesCRLF)
    }

    private func parseLine(_ rawLine: String, lineNumber: Int) -> KnownHostEntry? {
        let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.hasPrefix("#") else { return nil }

        var tokens = trimmed.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        guard tokens.count >= 3 else { return nil }

        // Handle optional @cert-authority / @revoked marker
        if tokens[0].hasPrefix("@") {
            tokens.removeFirst()
            guard tokens.count >= 3 else { return nil }
        }

        let hostPattern = tokens[0]
        let keyType = tokens[1]
        let rawKey = tokens[2]
        let preview = formatKeyPreview(rawKey)
        let deterministicId = "\(lineNumber):\(hostPattern):\(keyType)"

        return KnownHostEntry(
            id: deterministicId,
            hostPattern: hostPattern,
            keyType: keyType,
            keyPreview: preview,
            lineNumber: lineNumber
        )
    }

    private func writeLinesAtomically(_ file: SplitFile) throws {
        let separator = file.usesCRLF ? "\r\n" : "\n"
        var updated = file.lines.joined(separator: separator)
        if file.hadTrailingNewline && !updated.isEmpty {
            updated.append(separator)
        }
        guard let data = updated.data(using: .utf8) else { return }

        let existingMode: mode_t
        if let attrs = try? FileManager.default.attributesOfItem(atPath: fileURL.path),
           let posix = (attrs[.posixPermissions] as? NSNumber)?.uint16Value {
            existingMode = mode_t(posix)
        } else {
            existingMode = 0o600
        }

        let dir = fileURL.deletingLastPathComponent()
        let tempURL = dir.appendingPathComponent(".\(fileURL.lastPathComponent).tmp-\(UUID().uuidString)")
        let fd = Darwin.open(tempURL.path, O_WRONLY | O_CREAT | O_EXCL, existingMode)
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
        _ = Darwin.fchmod(fd, existingMode)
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
        if Darwin.rename(tempURL.path, fileURL.path) != 0 {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        succeeded = true
    }

    private static func matchesHashedHost(_ hostPattern: String, targetHost: String) -> Bool {
        // OpenSSH hashed known_hosts format: |1|<base64_salt>|<base64_hmac_sha1>
        let parts = hostPattern.split(separator: "|", omittingEmptySubsequences: false)
        guard parts.count == 4, parts[0].isEmpty, parts[1] == "1",
              let saltData = Data(base64Encoded: String(parts[2])),
              let expectedDigest = Data(base64Encoded: String(parts[3])),
              !saltData.isEmpty,
              expectedDigest.count == 20 else {
            return false
        }
        let key = SymmetricKey(data: saltData)
        let lowerHost = targetHost.lowercased()
        let candidates = (lowerHost == targetHost) ? [targetHost] : [targetHost, lowerHost]
        for candidate in candidates {
            let mac = HMAC<Insecure.SHA1>.authenticationCode(for: Data(candidate.utf8), using: key)
            if Data(mac) == expectedDigest {
                return true
            }
        }
        return false
    }

    private func formatKeyPreview(_ key: String) -> String {
        guard key.count > 28 else { return key }
        let prefix = key.prefix(16)
        let suffix = key.suffix(8)
        return "\(prefix)…\(suffix)"
    }
}
