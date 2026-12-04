import Foundation

public struct ImportedSSHHost: Identifiable, Sendable {
    public var id: UUID { host.id }
    public var host: Host
    public var identityFilePath: String?
    public var identityFilePaths: [String]
    public var warnings: [String]

    public init(
        host: Host,
        identityFilePath: String?,
        identityFilePaths: [String]? = nil,
        warnings: [String] = []
    ) {
        self.host = host
        self.identityFilePath = identityFilePath
        if let identityFilePaths {
            self.identityFilePaths = identityFilePaths
        } else if let identityFilePath {
            self.identityFilePaths = [identityFilePath]
        } else {
            self.identityFilePaths = []
        }
        self.warnings = warnings
    }
}

public struct SSHConfigImporter: Sendable {
    public init() {}

    public func parse(configText: String) -> [Host] {
        parseInternal(configText: configText, includeIdentityFileInNotes: true).map(\.host)
    }

    public func importFromFile(at url: URL) throws -> [Host] {
        // Strictly read-only access with Include expansion
        var visited = Set<String>()
        let content = try loadConfigWithIncludes(at: url, visited: &visited, depth: 0)
        return parse(configText: content)
    }

    public func parseDetailed(configText: String) -> [ImportedSSHHost] {
        parseInternal(configText: configText, includeIdentityFileInNotes: false)
    }

    public func importDetailedFromFile(at url: URL) throws -> [ImportedSSHHost] {
        // Strictly read-only access with Include expansion
        var visited = Set<String>()
        let content = try loadConfigWithIncludes(at: url, visited: &visited, depth: 0)
        return parseDetailed(configText: content)
    }

    private func loadConfigWithIncludes(at url: URL, visited: inout Set<String>, depth: Int) throws -> String {
        guard depth <= 8 else { return "" }
        let canonical = url.standardizedFileURL.resolvingSymlinksInPath().path
        guard visited.insert(canonical).inserted else { return "" }

        let content: String
        if depth == 0 {
            content = try String(contentsOf: url, encoding: .utf8)
        } else {
            guard let loaded = try? String(contentsOf: url, encoding: .utf8) else { return "" }
            content = loaded
        }

        var expandedLines: [String] = []
        let lines = content.components(separatedBy: .newlines)
        let baseDir = url.deletingLastPathComponent()
        let sshDir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".ssh", isDirectory: true)

        for rawLine in lines {
            let stripped = stripInlineComment(rawLine).trimmingCharacters(in: .whitespacesAndNewlines)
            if let (key, value) = splitKeyValue(stripped), key.lowercased() == "include" {
                let patterns = splitIncludePatterns(value)
                for pattern in patterns {
                    let matchedURLs = resolveIncludeURLs(pattern: pattern, baseDirectory: baseDir, sshDirectory: sshDir)
                    for includedURL in matchedURLs {
                        let includedContent = try loadConfigWithIncludes(at: includedURL, visited: &visited, depth: depth + 1)
                        if !includedContent.isEmpty {
                            expandedLines.append(includedContent)
                        }
                    }
                }
            } else {
                expandedLines.append(rawLine)
            }
        }
        return expandedLines.joined(separator: "\n")
    }

    private func parseInternal(configText: String, includeIdentityFileInNotes: Bool) -> [ImportedSSHHost] {
        struct RawSection {
            var patterns: [String]
            var options: [String: String]
            var identityFiles: [String]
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
                let patterns = splitIncludePatterns(value)
                    .filter { !$0.isEmpty }
                guard !patterns.isEmpty else { continue }
                sections.append(RawSection(patterns: patterns, options: [:], identityFiles: []))
                currentIndex = sections.count - 1
            } else if lowerKey == "match" {
                // Stop accumulating into the previous Host block when entering a Match block
                currentIndex = nil
            } else if lowerKey == "include" {
                continue
            } else if let idx = currentIndex {
                let unquoted = unquote(value).trimmingCharacters(in: .whitespacesAndNewlines)
                if lowerKey == "identityfile" {
                    if unquoted.lowercased() == "none" {
                        if sections[idx].options[lowerKey] == nil {
                            sections[idx].options[lowerKey] = "none"
                        }
                    } else if !unquoted.isEmpty && sections[idx].options[lowerKey] != "none" {
                        let expanded = expandSSHPath(unquoted)
                        if !sections[idx].identityFiles.contains(expanded) {
                            sections[idx].identityFiles.append(expanded)
                        }
                        if sections[idx].options[lowerKey] == nil {
                            sections[idx].options[lowerKey] = expanded
                        }
                    }
                } else {
                    // OpenSSH first-match-wins per directive within a Host block
                    if sections[idx].options[lowerKey] == nil {
                        sections[idx].options[lowerKey] = unquoted
                    }
                }
            }
        }

        let wildcardSections = sections.filter { section in
            section.patterns.contains { $0.contains("*") || $0.contains("?") }
        }

        struct PendingHost {
            var host: Host
            var identityFilePath: String?
            var identityFilePaths: [String]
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
                    if let direct = section.options[key] {
                        return direct
                    }
                    for wildcardSection in wildcardSections where Self.sectionMatchesHost(wildcardSection.patterns, host: pattern) {
                        if let fallback = wildcardSection.options[key] {
                            return fallback
                        }
                    }
                    return nil
                }

                let resolvedIdentityFiles: [String] = {
                    if section.options["identityfile"] == "none" {
                        return []
                    }
                    var files = section.identityFiles
                    if files.isEmpty {
                        for wildcardSection in wildcardSections where Self.sectionMatchesHost(wildcardSection.patterns, host: pattern) {
                            if wildcardSection.options["identityfile"] == "none" {
                                return []
                            }
                            if !wildcardSection.identityFiles.isEmpty {
                                files = wildcardSection.identityFiles
                                break
                            }
                        }
                    }
                    return files
                }()

                let hostname = option("hostname") ?? pattern
                let username = option("user") ?? NSUserName()
                let parsedPort = option("port").flatMap(Int.init)
                let port = parsedPort.flatMap { (1...65535).contains($0) ? $0 : nil } ?? 22
                let parsedKeepAlive = option("serveraliveinterval").flatMap(Int.init)
                let keepAlive = parsedKeepAlive.flatMap { $0 >= 0 ? $0 : nil } ?? 30
                let compressionStr = option("compression")?.lowercased()
                let compression = (compressionStr == "yes" || compressionStr == "true" || compressionStr == "1")
                let identityFile = resolvedIdentityFiles.first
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
                pending.append(PendingHost(
                    host: host,
                    identityFilePath: identityFile,
                    identityFilePaths: resolvedIdentityFiles,
                    proxyJumpAlias: proxyJump
                ))
            }
        }

        // Second pass: resolve ProxyJump references to parsed Host IDs
        var results: [ImportedSSHHost] = pending.map { item in
            var host = item.host
            var warnings: [String] = []
            if let jumpRaw = item.proxyJumpAlias?.trimmingCharacters(in: .whitespacesAndNewlines),
               !jumpRaw.isEmpty,
               jumpRaw.lowercased() != "none" {
                let hops = jumpRaw
                    .split(separator: ",")
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty }
                if hops.count > 1 {
                    if !host.notes.isEmpty { host.notes += "\n" }
                    host.notes += "ProxyJump: \(jumpRaw)"
                    warnings.append("Multi-hop ProxyJump '\(jumpRaw)' is not directly supported; preserved in notes.")
                } else if let singleHop = hops.first {
                    if singleHop.contains("%") {
                        if !host.notes.isEmpty { host.notes += "\n" }
                        host.notes += "ProxyJump: \(jumpRaw)"
                        warnings.append("ProxyJump '\(jumpRaw)' contains OpenSSH tokens and could not be resolved; preserved in notes.")
                    } else {
                        let afterUser = singleHop.split(separator: "@").last.map(String.init) ?? singleHop
                        let aliasOnly = stripOptionalPort(afterUser)
                        if let resolvedId = aliasToHostId[aliasOnly] {
                            if resolvedId == host.id {
                                if !host.notes.isEmpty { host.notes += "\n" }
                                host.notes += "ProxyJump: \(jumpRaw) (ignored self-reference)"
                                warnings.append("Ignored self-referential ProxyJump '\(singleHop)' for host '\(host.label)'.")
                            } else {
                                host.jumpHostId = resolvedId
                            }
                        } else {
                            if !host.notes.isEmpty { host.notes += "\n" }
                            host.notes += "ProxyJump: \(jumpRaw)"
                            warnings.append("ProxyJump target '\(singleHop)' was not found in imported hosts; preserved in notes.")
                        }
                    }
                }
            }
            return ImportedSSHHost(
                host: host,
                identityFilePath: item.identityFilePath,
                identityFilePaths: item.identityFilePaths,
                warnings: warnings
            )
        }

        // Third pass: break multi-node jumpHostId cycles
        let hostIndexById = Dictionary(uniqueKeysWithValues: results.enumerated().map { ($0.element.host.id, $0.offset) })
        for startIdx in results.indices {
            var visiting = Set<UUID>()
            var currentIdx: Int? = startIdx
            while let idx = currentIdx, let jumpId = results[idx].host.jumpHostId {
                visiting.insert(results[idx].host.id)
                if visiting.contains(jumpId) {
                    let targetLabel = hostIndexById[jumpId].map { results[$0].host.label } ?? jumpId.uuidString
                    results[idx].host.jumpHostId = nil
                    if !results[idx].host.notes.isEmpty { results[idx].host.notes += "\n" }
                    results[idx].host.notes += "ProxyJump cycle broken (target: \(targetLabel))"
                    results[idx].warnings.append("ProxyJump cycle detected for host '\(results[idx].host.label)' via '\(targetLabel)'; jumpHostId cleared.")
                    break
                }
                currentIdx = hostIndexById[jumpId]
            }
        }

        return results
    }

    private func stripInlineComment(_ line: String) -> String {
        var activeQuote: Character?
        for (idx, ch) in line.enumerated() {
            if ch == "\"" || ch == "'" {
                if activeQuote == nil {
                    activeQuote = ch
                } else if activeQuote == ch {
                    activeQuote = nil
                }
            } else if ch == "#" && activeQuote == nil {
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
        if value.count >= 2 {
            if (value.hasPrefix("\"") && value.hasSuffix("\"")) || (value.hasPrefix("'") && value.hasSuffix("'")) {
                return String(value.dropFirst().dropLast())
            }
        }
        return value
    }

    private func expandSSHPath(_ path: String) -> String {
        var expanded = path
        if expanded.hasPrefix("%d/") {
            expanded = "~/" + expanded.dropFirst(3)
        } else if expanded == "%d" {
            expanded = "~"
        }
        return (expanded as NSString).expandingTildeInPath
    }

    private func splitIncludePatterns(_ value: String) -> [String] {
        var tokens: [String] = []
        var current = ""
        var activeQuote: Character?
        for ch in value {
            if (ch == "\"" || ch == "'") {
                if activeQuote == nil {
                    activeQuote = ch
                    continue
                } else if activeQuote == ch {
                    activeQuote = nil
                    continue
                }
            }
            if activeQuote == nil && ch.isWhitespace {
                if !current.isEmpty {
                    tokens.append(current)
                    current = ""
                }
            } else {
                current.append(ch)
            }
        }
        if !current.isEmpty {
            tokens.append(current)
        }
        return tokens
    }

    private func resolveIncludeURLs(pattern: String, baseDirectory: URL, sshDirectory: URL) -> [URL] {
        let expanded = expandSSHPath(pattern)
        let candidatePath: String
        if expanded.hasPrefix("/") {
            candidatePath = expanded
        } else {
            let relToBase = baseDirectory.appendingPathComponent(expanded).path
            if FileManager.default.fileExists(atPath: relToBase) || expanded.contains("*") || expanded.contains("?") {
                candidatePath = relToBase
            } else {
                candidatePath = sshDirectory.appendingPathComponent(expanded).path
            }
        }

        let candidateURL = URL(fileURLWithPath: candidatePath)
        let dirURL = candidateURL.deletingLastPathComponent()
        let filePattern = candidateURL.lastPathComponent

        if !filePattern.contains("*") && !filePattern.contains("?") {
            var isDir: ObjCBool = false
            if FileManager.default.fileExists(atPath: candidateURL.path, isDirectory: &isDir), !isDir.boolValue {
                return [candidateURL]
            }
            // Fallback to ~/.ssh if relative path had a wildcard or wasn't found under baseDirectory
            if !expanded.hasPrefix("/") {
                let fallbackURL = sshDirectory.appendingPathComponent(expanded)
                if FileManager.default.fileExists(atPath: fallbackURL.path, isDirectory: &isDir), !isDir.boolValue {
                    return [fallbackURL]
                }
            }
            return []
        }

        func listMatching(in directory: URL) -> [URL] {
            guard let items = try? FileManager.default.contentsOfDirectory(
                at: directory,
                includingPropertiesForKeys: [.isRegularFileKey],
                options: [.skipsHiddenFiles]
            ) else {
                return []
            }
            return items
                .filter { url in
                    var isDir: ObjCBool = false
                    guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), !isDir.boolValue else {
                        return false
                    }
                    return Self.matchesWildcard(url.lastPathComponent, pattern: filePattern)
                }
                .sorted { $0.lastPathComponent < $1.lastPathComponent }
        }

        let matches = listMatching(in: dirURL)
        if !matches.isEmpty || expanded.hasPrefix("/") {
            return matches
        }
        let fallbackURL = sshDirectory.appendingPathComponent(expanded)
        return listMatching(in: fallbackURL.deletingLastPathComponent())
    }

    private static func sectionMatchesHost(_ patterns: [String], host: String) -> Bool {
        var matchedPositive = false
        for rawPat in patterns {
            if rawPat.hasPrefix("!") {
                let negated = String(rawPat.dropFirst())
                if matchesWildcard(host, pattern: negated) {
                    return false
                }
            } else if matchesWildcard(host, pattern: rawPat) {
                matchedPositive = true
            }
        }
        return matchedPositive
    }

    private static func matchesWildcard(_ text: String, pattern: String) -> Bool {
        let t = Array(text)
        let p = Array(pattern)
        var ti = 0
        var pi = 0
        var starIdx: Int?
        var matchIdx = 0

        while ti < t.count {
            if pi < p.count && (p[pi] == "?" || p[pi] == t[ti]) {
                ti += 1
                pi += 1
            } else if pi < p.count && p[pi] == "*" {
                starIdx = pi
                matchIdx = ti
                pi += 1
            } else if let s = starIdx {
                pi = s + 1
                matchIdx += 1
                ti = matchIdx
            } else {
                return false
            }
        }
        while pi < p.count && p[pi] == "*" {
            pi += 1
        }
        return pi == p.count
    }
}
