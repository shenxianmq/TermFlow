import Foundation

public struct ImportedSSHHost: Identifiable, Sendable {
    public var id: UUID { host.id }
    public var host: Host
    public var identityFilePath: String?

    public init(host: Host, identityFilePath: String?) {
        self.host = host
        self.identityFilePath = identityFilePath
    }
}

public struct SSHConfigImporter: Sendable {
    public init() {}

    public func parse(configText: String) -> [Host] {
        parseInternal(configText: configText, includeIdentityFileInNotes: true).map(\.host)
    }

    public func importFromFile(at url: URL) throws -> [Host] {
        // Strictly read-only access
        let content = try String(contentsOf: url, encoding: .utf8)
        return parse(configText: content)
    }

    public func parseDetailed(configText: String) -> [ImportedSSHHost] {
        parseInternal(configText: configText, includeIdentityFileInNotes: false)
    }

    public func importDetailedFromFile(at url: URL) throws -> [ImportedSSHHost] {
        // Strictly read-only access
        let content = try String(contentsOf: url, encoding: .utf8)
        return parseDetailed(configText: content)
    }

    private func parseInternal(configText: String, includeIdentityFileInNotes: Bool) -> [ImportedSSHHost] {
        struct RawSection {
            var patterns: [String]
            var options: [String: String]
        }

        var sections: [RawSection] = []
        var currentIndex: Int?

        let lines = configText.components(separatedBy: .newlines)
        for rawLine in lines {
            let stripped = stripInlineComment(rawLine).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !stripped.isEmpty else { continue }

            guard let (key, value) = splitKeyValue(stripped) else { continue }
            let lowerKey = key.lowercased()

            if lowerKey == "host" {
                let patterns = value
                    .split(whereSeparator: { $0.isWhitespace })
                    .map(String.init)
                    .filter { !$0.isEmpty }
                guard !patterns.isEmpty else { continue }
                sections.append(RawSection(patterns: patterns, options: [:]))
                currentIndex = sections.count - 1
            } else if lowerKey == "match" {
                // Stop accumulating into the previous Host block when entering a Match block
                currentIndex = nil
            } else if let idx = currentIndex {
                // OpenSSH first-match-wins per directive within a Host block
                if sections[idx].options[lowerKey] == nil {
                    sections[idx].options[lowerKey] = unquote(value)
                }
            }
        }

        // Collect global wildcard defaults from `Host *`
        var globalDefaults: [String: String] = [:]
        for section in sections where section.patterns.contains("*") {
            for (k, v) in section.options where globalDefaults[k] == nil {
                globalDefaults[k] = v
            }
        }

        struct PendingHost {
            var host: Host
            var identityFilePath: String?
            var proxyJumpAlias: String?
        }

        var pending: [PendingHost] = []
        var aliasToHostId: [String: UUID] = [:]
        let now = Date()

        for section in sections {
            for pattern in section.patterns {
                // Skip wildcard or negated host patterns
                if pattern.contains("*") || pattern.contains("?") || pattern.hasPrefix("!") {
                    continue
                }
                // Avoid duplicate aliases (first definition wins)
                if aliasToHostId[pattern] != nil {
                    continue
                }

                func option(_ key: String) -> String? {
                    section.options[key] ?? globalDefaults[key]
                }

                let hostname = option("hostname") ?? pattern
                let username = option("user") ?? NSUserName()
                let port = option("port").flatMap(Int.init) ?? 22
                let keepAlive = option("serveraliveinterval").flatMap(Int.init) ?? 30
                let compressionStr = option("compression")?.lowercased()
                let compression = (compressionStr == "yes" || compressionStr == "true" || compressionStr == "1")
                let identityFile = option("identityfile").map(expandTilde)
                let proxyJump = option("proxyjump")

                let authMethod: AuthMethod = (identityFile != nil) ? .privateKey : .sshAgent

                var noteParts: [String] = ["Imported from SSH config"]
                if includeIdentityFileInNotes, let identityFile {
                    noteParts.append("IdentityFile: \(identityFile)")
                }

                let hostId = UUID()
                let host = Host(
                    id: hostId,
                    label: pattern,
                    hostname: hostname,
                    port: port,
                    username: username,
                    authMethod: authMethod,
                    keyId: nil,
                    passwordSecretId: nil,
                    groupId: nil,
                    jumpHostId: nil,
                    tags: ["ssh-config"],
                    startupSnippet: nil,
                    themeId: nil,
                    keepAliveSeconds: keepAlive,
                    compression: compression,
                    isFavorite: false,
                    lastConnectedAt: nil,
                    notes: noteParts.joined(separator: "\n"),
                    createdAt: now,
                    updatedAt: now
                )

                aliasToHostId[pattern] = hostId
                pending.append(PendingHost(host: host, identityFilePath: identityFile, proxyJumpAlias: proxyJump))
            }
        }

        // Second pass: resolve ProxyJump references to parsed Host IDs
        return pending.map { item in
            var host = item.host
            if let jump = item.proxyJumpAlias, !jump.isEmpty, jump.lowercased() != "none" {
                let firstJumpTarget = jump.split(separator: ",").first.map(String.init) ?? jump
                let afterUser = firstJumpTarget.split(separator: "@").last.map(String.init) ?? firstJumpTarget
                let aliasOnly = stripOptionalPort(afterUser)
                if let resolvedId = aliasToHostId[aliasOnly] {
                    host.jumpHostId = resolvedId
                } else {
                    if !host.notes.isEmpty {
                        host.notes += "\n"
                    }
                    host.notes += "ProxyJump: \(jump)"
                }
            }
            return ImportedSSHHost(host: host, identityFilePath: item.identityFilePath)
        }
    }

    private func stripInlineComment(_ line: String) -> String {
        var inQuotes = false
        for (idx, ch) in line.enumerated() {
            if ch == "\"" {
                inQuotes.toggle()
            } else if ch == "#" && !inQuotes {
                let endIndex = line.index(line.startIndex, offsetBy: idx)
                return String(line[..<endIndex])
            }
        }
        return line
    }

    private func splitKeyValue(_ line: String) -> (String, String)? {
        guard let sepIndex = line.firstIndex(where: { $0.isWhitespace || $0 == "=" }) else {
            return nil
        }
        let key = String(line[..<sepIndex])
        var remainder = line[sepIndex...].trimmingCharacters(in: .whitespaces)
        if remainder.hasPrefix("=") {
            remainder = remainder.dropFirst().trimmingCharacters(in: .whitespaces)
        }
        guard !key.isEmpty, !remainder.isEmpty else { return nil }
        return (key, remainder)
    }

    private func stripOptionalPort(_ hostSpec: String) -> String {
        if hostSpec.hasPrefix("["), let closeBracket = hostSpec.firstIndex(of: "]") {
            return String(hostSpec[hostSpec.index(after: hostSpec.startIndex)..<closeBracket])
        }
        if let colonIndex = hostSpec.lastIndex(of: ":") {
            let portPart = hostSpec[hostSpec.index(after: colonIndex)...]
            if !portPart.isEmpty && portPart.allSatisfy(\.isNumber) {
                return String(hostSpec[..<colonIndex])
            }
        }
        return hostSpec
    }

    private func unquote(_ value: String) -> String {
        if value.count >= 2 && value.hasPrefix("\"") && value.hasSuffix("\"") {
            return String(value.dropFirst().dropLast())
        }
        return value
    }

    private func expandTilde(_ path: String) -> String {
        (path as NSString).expandingTildeInPath
    }
}
