import Foundation

// MARK: - Unified Terminal Completion Models

public enum TerminalCompletionKind: Hashable, Sendable {
    case directory(entry: SFTPEntry, replacementToken: String, typedTokenLength: Int)
    case file(entry: SFTPEntry, replacementToken: String, typedTokenLength: Int)
    case history(command: String)
    case snippet(Snippet)
}

public struct TerminalCompletionItem: Identifiable, Hashable, Sendable {
    public let id: String
    public let kind: TerminalCompletionKind
    public let displayText: String
    public let secondaryText: String?
    public let matchRanges: [MatchRange]
    public let score: Double

    public init(
        id: String,
        kind: TerminalCompletionKind,
        displayText: String,
        secondaryText: String? = nil,
        matchRanges: [MatchRange] = [],
        score: Double
    ) {
        self.id = id
        self.kind = kind
        self.displayText = displayText
        self.secondaryText = secondaryText
        self.matchRanges = matchRanges
        self.score = score
    }

    public var isPathItem: Bool {
        switch kind {
        case .directory, .file:
            return true
        case .history, .snippet:
            return false
        }
    }

    public var isDirectoryItem: Bool {
        if case .directory = kind { return true }
        return false
    }

    public var snippet: Snippet? {
        if case .snippet(let snippet) = kind {
            return snippet
        }
        return nil
    }
}

// MARK: - Path Completion Context

public struct TerminalPathContext: Equatable, Sendable {
    public let lookupDirectory: String
    public let namePrefix: String
    public let typedTokenLength: Int
    public let directoriesOnly: Bool
    public let isInsideDoubleQuotes: Bool
    public let isInsideSingleQuotes: Bool

    public init(
        lookupDirectory: String,
        namePrefix: String,
        typedTokenLength: Int,
        directoriesOnly: Bool,
        isInsideDoubleQuotes: Bool = false,
        isInsideSingleQuotes: Bool = false
    ) {
        self.lookupDirectory = lookupDirectory
        self.namePrefix = namePrefix
        self.typedTokenLength = typedTokenLength
        self.directoriesOnly = directoriesOnly
        self.isInsideDoubleQuotes = isInsideDoubleQuotes
        self.isInsideSingleQuotes = isInsideSingleQuotes
    }

    private static let directoryOnlyCommands: Set<String> = [
        "cd", "pushd", "rmdir", "tree"
    ]

    private static let filePathCommands: Set<String> = [
        "ls", "ll", "la", "cat", "less", "more", "head", "tail", "bat",
        "vi", "vim", "nvim", "nano", "code", "open",
        "bash", "sh", "zsh", "source", ".",
        "chmod", "chown", "cp", "mv", "rm", "ln", "touch", "diff", "wc",
        "tar", "unzip", "zip", "stat", "file", "du", "df",
        "python", "python3", "node", "scp", "rsync"
    ]

    /// Extracts filesystem path completion context from the raw (untrimmed-tail) current terminal line.
    public static func extract(from currentLine: String, currentDirectory: String?) -> TerminalPathContext? {
        guard !currentLine.isEmpty else { return nil }

        let segment = lastShellSegment(in: currentLine)
        // Trim only leading spaces/tabs; preserve trailing space so "cd " is distinguished from "cd /".
        var startIdx = segment.startIndex
        while startIdx < segment.endIndex && (segment[startIdx] == " " || segment[startIdx] == "\t") {
            startIdx = segment.index(after: startIdx)
        }
        let activeSegment = segment[startIdx..<segment.endIndex]
        guard !activeSegment.isEmpty else { return nil }

        let effectiveCWD = TerminalInputTracker.normalizePathString(currentDirectory ?? "~") ?? "~"

        // Find first unescaped whitespace separating command from arguments.
        let parsed = splitCommandAndLastToken(activeSegment)

        // Trailing space after a path-taking command (e.g. "cd ", "ls ", "ls -la ", "vim "):
        // immediately offer current-working-directory entries just like Termius.
        guard let rawToken = parsed.lastToken, !rawToken.isEmpty else {
            guard !parsed.isCommandPosition else { return nil }
            let cmd = parsed.commandName.lowercased()
            if directoryOnlyCommands.contains(cmd) {
                // Single-directory commands like `cd /mnt ` should not re-open CWD once a path arg is given.
                guard parsed.nonFlagArgumentCount == 0 else { return nil }
                return TerminalPathContext(
                    lookupDirectory: effectiveCWD,
                    namePrefix: "",
                    typedTokenLength: 0,
                    directoriesOnly: true,
                    isInsideDoubleQuotes: parsed.inDoubleQuotes,
                    isInsideSingleQuotes: parsed.inSingleQuotes
                )
            }
            if filePathCommands.contains(cmd) {
                return TerminalPathContext(
                    lookupDirectory: effectiveCWD,
                    namePrefix: "",
                    typedTokenLength: 0,
                    directoriesOnly: false,
                    isInsideDoubleQuotes: parsed.inDoubleQuotes,
                    isInsideSingleQuotes: parsed.inSingleQuotes
                )
            }
            return nil
        }

        // Command-position executable path completion (e.g. "./push", "/usr/bin/py", "~/bin/run").
        if parsed.isCommandPosition {
            guard rawToken.hasPrefix("/") || rawToken.hasPrefix("./") || rawToken.hasPrefix("../") || rawToken.hasPrefix("~/") else {
                return nil
            }
            return buildContext(
                rawToken: rawToken,
                inDoubleQuotes: parsed.inDoubleQuotes,
                inSingleQuotes: parsed.inSingleQuotes,
                effectiveCWD: effectiveCWD,
                directoriesOnly: false
            )
        }

        // Skip option flags like "-la" or "--all".
        if rawToken.hasPrefix("-") {
            return nil
        }

        let cmd = parsed.commandName.lowercased()
        let isExplicitPathToken = rawToken.hasPrefix("/")
            || rawToken.hasPrefix("./")
            || rawToken.hasPrefix("../")
            || rawToken.hasPrefix("~/")
            || rawToken.contains("/")

        let directoriesOnly: Bool
        if directoryOnlyCommands.contains(cmd) {
            directoriesOnly = true
        } else if cmd == "mkdir" {
            guard isExplicitPathToken else { return nil }
            directoriesOnly = true
        } else if filePathCommands.contains(cmd) {
            directoriesOnly = false
        } else if isExplicitPathToken {
            directoriesOnly = false
        } else {
            return nil
        }

        return buildContext(
            rawToken: rawToken,
            inDoubleQuotes: parsed.inDoubleQuotes,
            inSingleQuotes: parsed.inSingleQuotes,
            effectiveCWD: effectiveCWD,
            directoriesOnly: directoriesOnly
        )
    }

    private static func buildContext(
        rawToken: String,
        inDoubleQuotes: Bool,
        inSingleQuotes: Bool,
        effectiveCWD: String,
        directoriesOnly: Bool
    ) -> TerminalPathContext? {
        // Wait for trailing slash on bare special tokens (~, ., ..).
        if rawToken == "~" || rawToken == "." || rawToken == ".." {
            return nil
        }

        let dirPart: String
        let rawNamePart: String
        if let lastSlash = rawToken.lastIndex(of: "/") {
            dirPart = String(rawToken[...lastSlash])
            rawNamePart = String(rawToken[rawToken.index(after: lastSlash)...])
        } else {
            dirPart = ""
            rawNamePart = rawToken
        }

        let lookupDir: String
        if dirPart.isEmpty {
            lookupDir = effectiveCWD
        } else {
            let unescapedDir = inSingleQuotes ? dirPart : unescapeShellBackslashes(dirPart)
            guard let resolved = TerminalInputTracker.resolvePath(unescapedDir, relativeTo: effectiveCWD) else {
                return nil
            }
            lookupDir = resolved
        }

        let unescapedName = inSingleQuotes ? rawNamePart : unescapeShellBackslashes(rawNamePart)
        return TerminalPathContext(
            lookupDirectory: lookupDir,
            namePrefix: unescapedName,
            typedTokenLength: rawNamePart.count,
            directoriesOnly: directoriesOnly,
            isInsideDoubleQuotes: inDoubleQuotes,
            isInsideSingleQuotes: inSingleQuotes
        )
    }

    private static func lastShellSegment(in line: String) -> Substring {
        var lastSplit = line.startIndex
        var inSingle = false
        var inDouble = false
        var escaped = false
        var i = line.startIndex
        while i < line.endIndex {
            let ch = line[i]
            if escaped {
                escaped = false
                i = line.index(after: i)
                continue
            }
            if ch == "\\" && !inSingle {
                escaped = true
                i = line.index(after: i)
                continue
            }
            if ch == "'" && !inDouble {
                inSingle.toggle()
                i = line.index(after: i)
                continue
            }
            if ch == "\"" && !inSingle {
                inDouble.toggle()
                i = line.index(after: i)
                continue
            }
            if !inSingle && !inDouble {
                if ch == ";" || ch == "|" {
                    let next = line.index(after: i)
                    if ch == "|" && next < line.endIndex && line[next] == "|" {
                        i = line.index(after: next)
                        lastSplit = i
                        continue
                    }
                    i = next
                    lastSplit = i
                    continue
                }
                if ch == "&" {
                    let next = line.index(after: i)
                    if next < line.endIndex && line[next] == "&" {
                        i = line.index(after: next)
                        lastSplit = i
                        continue
                    }
                }
            }
            i = line.index(after: i)
        }
        return line[lastSplit..<line.endIndex]
    }

    private struct ParsedSegment {
        let commandName: String
        let isCommandPosition: Bool
        let lastToken: String?
        let nonFlagArgumentCount: Int
        let inDoubleQuotes: Bool
        let inSingleQuotes: Bool
    }

    private static func splitCommandAndLastToken(_ segment: Substring) -> ParsedSegment {
        var inSingle = false
        var inDouble = false
        var escaped = false

        var firstTokenEnd: Substring.Index?
        var currentTokenStart = segment.startIndex
        var seenSpace = false
        var nonFlagArgumentCount = 0
        var currentTokenInDouble = false
        var currentTokenInSingle = false

        var i = segment.startIndex
        while i < segment.endIndex {
            let ch = segment[i]
            if escaped {
                escaped = false
                i = segment.index(after: i)
                continue
            }
            if ch == "\\" && !inSingle {
                escaped = true
                i = segment.index(after: i)
                continue
            }
            if ch == "'" && !inDouble {
                if !inSingle && i == currentTokenStart {
                    currentTokenStart = segment.index(after: i)
                    currentTokenInSingle = true
                }
                inSingle.toggle()
                i = segment.index(after: i)
                continue
            }
            if ch == "\"" && !inSingle {
                if !inDouble && i == currentTokenStart {
                    currentTokenStart = segment.index(after: i)
                    currentTokenInDouble = true
                }
                inDouble.toggle()
                i = segment.index(after: i)
                continue
            }
            if !inSingle && !inDouble && (ch == " " || ch == "\t") {
                if firstTokenEnd == nil {
                    firstTokenEnd = i
                } else if currentTokenStart < i {
                    let completedArg = segment[currentTokenStart..<i]
                    if !completedArg.isEmpty && !completedArg.hasPrefix("-") {
                        nonFlagArgumentCount += 1
                    }
                }
                seenSpace = true
                currentTokenStart = segment.index(after: i)
                currentTokenInDouble = false
                currentTokenInSingle = false
                i = currentTokenStart
                continue
            }
            i = segment.index(after: i)
        }

        if !seenSpace {
            let token = String(segment[currentTokenStart..<segment.endIndex])
            return ParsedSegment(
                commandName: token,
                isCommandPosition: true,
                lastToken: token,
                nonFlagArgumentCount: 0,
                inDoubleQuotes: currentTokenInDouble && inDouble,
                inSingleQuotes: currentTokenInSingle && inSingle
            )
        }

        let cmdRaw = String(segment[segment.startIndex..<(firstTokenEnd ?? segment.endIndex)])
        // Handle leading `sudo <cmd>` by unwrapping `sudo`.
        if cmdRaw == "sudo" {
            var afterSudo = firstTokenEnd ?? segment.endIndex
            while afterSudo < segment.endIndex && (segment[afterSudo] == " " || segment[afterSudo] == "\t") {
                afterSudo = segment.index(after: afterSudo)
            }
            if afterSudo < segment.endIndex {
                return splitCommandAndLastToken(segment[afterSudo..<segment.endIndex])
            }
        }

        let tail = String(segment[currentTokenStart..<segment.endIndex])
        return ParsedSegment(
            commandName: cmdRaw,
            isCommandPosition: false,
            lastToken: tail.isEmpty ? nil : tail,
            nonFlagArgumentCount: nonFlagArgumentCount,
            inDoubleQuotes: currentTokenInDouble && inDouble,
            inSingleQuotes: currentTokenInSingle && inSingle
        )
    }

    private static func unescapeShellBackslashes(_ input: String) -> String {
        guard input.contains("\\") else { return input }
        var result = ""
        result.reserveCapacity(input.count)
        var escaped = false
        for ch in input {
            if escaped {
                result.append(ch)
                escaped = false
            } else if ch == "\\" {
                escaped = true
            } else {
                result.append(ch)
            }
        }
        return result
    }
}

// MARK: - Unified Terminal Completion Engine

public final class TerminalCompletionEngine: Sendable {
    public init() {}

    /// Produces ranked, deduplicated completions combining filesystem paths (first),
    /// command history (second), and saved snippets (third) using strict token-contiguous matching.
    public func complete(
        currentLine: String,
        activeQuery: String,
        pathContext: TerminalPathContext?,
        directoryEntries: [SFTPEntry]?,
        commandHistory: [String],
        snippets: [Snippet],
        limit: Int,
        snippetContext: SnippetTargetContext? = nil
    ) -> [TerminalCompletionItem] {
        guard limit > 0 else { return [] }

        let pathItems: [TerminalCompletionItem]
        if let pathContext, let entries = directoryEntries {
            pathItems = matchPathEntries(entries, context: pathContext)
        } else {
            pathItems = []
        }

        let trimmedQuery = activeQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        let endsWithWhitespace = currentLine.last == " " || currentLine.last == "\t"
        let historyItems: [TerminalCompletionItem]
        let snippetItems: [TerminalCompletionItem]

        // When browsing an empty directory prefix like `cd `, `cd /`, or `cd /mnt/`:
        // - If directory entries exist, show purely the clean filesystem list (matching Termius).
        // - If a pure directory browse (`cd `, `cd /`) is still awaiting its fast async listing,
        //   suppress flashing unrelated history/snippets for 30-50ms so the popover doesn't jump.
        let isPureDirectoryBrowse = (pathContext?.namePrefix.isEmpty == true) && !pathItems.isEmpty
        let isAwaitingPureDirectoryBrowse = (pathContext?.namePrefix.isEmpty == true)
            && directoryEntries == nil
            && (pathContext?.directoriesOnly == true || currentLine.hasSuffix("/"))

        if !isPureDirectoryBrowse && !isAwaitingPureDirectoryBrowse && !trimmedQuery.isEmpty {
            let rawHistory = matchHistory(
                query: trimmedQuery,
                history: commandHistory,
                limit: limit,
                requireTrailingWordEnd: endsWithWhitespace
            )
            let rawSnippets = matchSnippetsInline(
                query: trimmedQuery,
                snippets: snippets,
                limit: limit,
                requireTrailingWordEnd: endsWithWhitespace,
                snippetContext: snippetContext
            )

            // Deduplicate: prefer saved snippet if a history item has the exact same command text.
            var seenCommands = Set<String>()
            var dedupedSnippets: [TerminalCompletionItem] = []
            for item in rawSnippets {
                if case .snippet(let s) = item.kind {
                    seenCommands.insert(s.command.trimmingCharacters(in: .whitespacesAndNewlines))
                }
                dedupedSnippets.append(item)
            }

            historyItems = rawHistory.filter { item in
                if case .history(let cmd) = item.kind {
                    return !seenCommands.contains(cmd.trimmingCharacters(in: .whitespacesAndNewlines))
                }
                return true
            }
            snippetItems = dedupedSnippets
        } else {
            historyItems = []
            snippetItems = []
        }

        // Merge with Termius-style priority:
        // 1. Filesystem paths at top (📁 / 📄)
        // 2. Command history (🕒)
        // 3. Saved snippets ({})
        let nonPathItems = historyItems + snippetItems
        if pathItems.isEmpty {
            return Array(nonPathItems.prefix(limit))
        }
        if nonPathItems.isEmpty {
            // Allow slightly more entries for pure folder browsing (scrollable popover).
            let effectiveLimit = isPureDirectoryBrowse ? max(limit, 16) : limit
            return Array(pathItems.prefix(effectiveLimit))
        }

        // Both path items and history/snippets exist: prioritize paths, while keeping room for top history/snippets.
        let reservedForCommands = min(3, nonPathItems.count)
        let pathQuota = max(min(pathItems.count, limit - reservedForCommands), min(pathItems.count, 4))
        var merged = Array(pathItems.prefix(pathQuota))
        let remaining = max(0, limit - merged.count)
        if remaining > 0 {
            merged.append(contentsOf: nonPathItems.prefix(remaining))
        }
        return merged
    }

    // MARK: - Filesystem Path Matching

    public func matchPathEntries(
        _ entries: [SFTPEntry],
        context: TerminalPathContext
    ) -> [TerminalCompletionItem] {
        let prefix = context.namePrefix
        let showHidden = prefix.hasPrefix(".")

        let eligible = entries.filter { entry in
            if entry.name == "." || entry.name == ".." { return false }
            if !showHidden && entry.name.hasPrefix(".") { return false }
            if context.directoriesOnly {
                return entry.isDirectory || entry.isSymlink
            }
            return true
        }

        guard !eligible.isEmpty else { return [] }

        if prefix.isEmpty {
            let sorted = eligible.sorted { lhs, rhs in
                if lhs.isDirectory != rhs.isDirectory {
                    return lhs.isDirectory && !rhs.isDirectory
                }
                return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
            }
            return sorted.enumerated().map { idx, entry in
                makePathCompletionItem(
                    entry: entry,
                    context: context,
                    matchRanges: [],
                    score: 300.0 - Double(idx) * 0.01
                )
            }
        }

        let loweredPrefix = prefix.lowercased()
        var hasExactNameMatch = false
        var hasLongerPrefixExtension = false

        for entry in eligible {
            if entry.name == prefix {
                hasExactNameMatch = true
            } else if entry.name.lowercased().hasPrefix(loweredPrefix) && entry.name.count > prefix.count {
                hasLongerPrefixExtension = true
            }
        }

        // If the user has already typed the exact directory/file name and no longer sibling shares
        // that prefix (e.g. `cd app-arm` when only `app-arm` matches), suppress path popup
        // so Tab/Return behave naturally without a trap.
        if hasExactNameMatch && !hasLongerPrefixExtension {
            return []
        }

        var scored: [(item: TerminalCompletionItem, entry: SFTPEntry)] = []
        scored.reserveCapacity(eligible.count)

        for entry in eligible {
            if entry.name == prefix {
                // Keep exact match hidden when showing longer extensions unless needed; skip duplicate.
                continue
            }
            guard let match = scorePathName(entry.name, query: prefix, loweredQuery: loweredPrefix) else {
                continue
            }
            let dirBoost = entry.isDirectory ? 8.0 : 0.0
            let item = makePathCompletionItem(
                entry: entry,
                context: context,
                matchRanges: match.ranges,
                score: match.score + dirBoost
            )
            scored.append((item, entry))
        }

        scored.sort { lhs, rhs in
            if lhs.item.score != rhs.item.score {
                return lhs.item.score > rhs.item.score
            }
            if lhs.entry.isDirectory != rhs.entry.isDirectory {
                return lhs.entry.isDirectory && !rhs.entry.isDirectory
            }
            return lhs.entry.name.localizedCaseInsensitiveCompare(rhs.entry.name) == .orderedAscending
        }

        return scored.map(\.item)
    }

    private func makePathCompletionItem(
        entry: SFTPEntry,
        context: TerminalPathContext,
        matchRanges: [MatchRange],
        score: Double
    ) -> TerminalCompletionItem {
        let escapedName = Self.escapeShellToken(
            entry.name,
            inDoubleQuotes: context.isInsideDoubleQuotes,
            inSingleQuotes: context.isInsideSingleQuotes
        )
        let appendSlash = entry.isDirectory
        let replacement = appendSlash ? "\(escapedName)/" : escapedName
        let kind: TerminalCompletionKind
        let idPrefix: String
        if entry.isDirectory || (context.directoriesOnly && entry.isSymlink) {
            kind = .directory(entry: entry, replacementToken: replacement, typedTokenLength: context.typedTokenLength)
            idPrefix = "dir"
        } else {
            kind = .file(entry: entry, replacementToken: replacement, typedTokenLength: context.typedTokenLength)
            idPrefix = "file"
        }
        return TerminalCompletionItem(
            id: "\(idPrefix):\(entry.fullPath)",
            kind: kind,
            displayText: entry.name,
            secondaryText: nil,
            matchRanges: matchRanges,
            score: score
        )
    }

    private func scorePathName(
        _ name: String,
        query: String,
        loweredQuery: String
    ) -> (score: Double, ranges: [MatchRange])? {
        guard !query.isEmpty, name.count >= query.count else { return nil }
        let loweredName = name.lowercased()

        // 1. Case-sensitive prefix (same tier sorts alphabetically like SFTP/Finder)
        if name.hasPrefix(query) {
            let range = MatchRange(start: 0, length: query.utf16.count)
            return (240.0, [range])
        }

        // 2. Case-insensitive prefix
        if loweredName.hasPrefix(loweredQuery) {
            let range = utf16Range(in: name, lowered: loweredName, matchStart: loweredName.startIndex, matchLength: loweredQuery.count)
            return (220.0, range.map { [$0] } ?? [])
        }

        // 3. Word-boundary contiguous substring (e.g. "arm" in "app-arm")
        if let found = findBestContiguousMatch(needleLower: loweredQuery, in: name, haystackLower: loweredName) {
            if found.isBoundary {
                return (170.0, [found.range])
            }
            // Only allow mid-word substring match for >= 2 chars
            if query.count >= 2 {
                return (135.0, [found.range])
            }
        }

        return nil
    }

    // MARK: - Strict Token-Contiguous Command History Matching

    public func matchHistory(
        query: String,
        history: [String],
        limit: Int,
        requireTrailingWordEnd: Bool = false
    ) -> [TerminalCompletionItem] {
        guard limit > 0, !history.isEmpty else { return [] }
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }

        let loweredQuery = trimmed.lowercased()
        let tokens = tokenizeQuery(loweredQuery)
        guard !tokens.isEmpty else { return [] }

        var scored: [TerminalCompletionItem] = []
        scored.reserveCapacity(min(history.count, 32))

        for (recencyIndex, command) in history.enumerated() {
            let cleanCommand = command.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleanCommand.isEmpty else { continue }
            if cleanCommand.lowercased() == loweredQuery {
                continue
            }
            guard let matched = matchCommandText(
                cleanCommand,
                fullQueryLower: loweredQuery,
                tokens: tokens,
                requireTrailingWordEnd: requireTrailingWordEnd
            ) else {
                continue
            }
            // Recency boost: most recent entries rank higher on ties.
            let recencyBoost = max(0.0, 12.0 - Double(recencyIndex) * 0.25)
            scored.append(
                TerminalCompletionItem(
                    id: "hist:\(cleanCommand)",
                    kind: .history(command: cleanCommand),
                    displayText: cleanCommand,
                    secondaryText: nil,
                    matchRanges: matched.ranges,
                    score: matched.score + recencyBoost
                )
            )
        }

        scored.sort { lhs, rhs in
            if lhs.score != rhs.score { return lhs.score > rhs.score }
            return lhs.displayText.count < rhs.displayText.count
        }
        return Array(scored.prefix(limit))
    }

    // MARK: - Strict Token-Contiguous Snippet Matching (Inline Terminal Mode)

    public func matchSnippetsInline(
        query: String,
        snippets: [Snippet],
        limit: Int,
        requireTrailingWordEnd: Bool = false,
        snippetContext: SnippetTargetContext? = nil
    ) -> [TerminalCompletionItem] {
        guard limit > 0, !snippets.isEmpty else { return [] }
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }

        let loweredQuery = trimmed.lowercased()
        let tokens = tokenizeQuery(loweredQuery)
        guard !tokens.isEmpty else { return [] }
        let nowTime = Date().timeIntervalSinceReferenceDate

        var scored: [TerminalCompletionItem] = []
        scored.reserveCapacity(min(snippets.count, 32))

        for snippet in snippets {
            if let snippetContext, !snippet.scope.isApplicable(to: snippetContext) {
                continue
            }
            let cleanCommand = snippet.command.trimmingCharacters(in: .whitespacesAndNewlines)
            if cleanCommand.lowercased() == loweredQuery {
                continue
            }

            let cmdMatch = matchCommandText(
                snippet.command,
                fullQueryLower: loweredQuery,
                tokens: tokens,
                requireTrailingWordEnd: requireTrailingWordEnd
            )
            let labelMatch = matchCommandText(
                snippet.label,
                fullQueryLower: loweredQuery,
                tokens: tokens,
                requireTrailingWordEnd: requireTrailingWordEnd
            )

            guard cmdMatch != nil || labelMatch != nil else { continue }

            let baseScore: Double
            let displayText: String
            let secondaryText: String?
            let ranges: [MatchRange]

            let cleanLabel = snippet.label.trimmingCharacters(in: .whitespacesAndNewlines)
            if let cmdMatch, let labelMatch {
                baseScore = cmdMatch.score + labelMatch.score * 0.22 + 10.0
                displayText = snippet.command
                secondaryText = (cleanLabel.isEmpty || cleanLabel == cleanCommand) ? nil : cleanLabel
                ranges = cmdMatch.ranges
            } else if let cmdMatch {
                baseScore = cmdMatch.score
                displayText = snippet.command
                secondaryText = (cleanLabel.isEmpty || cleanLabel == cleanCommand) ? nil : cleanLabel
                ranges = cmdMatch.ranges
            } else if let labelMatch {
                baseScore = labelMatch.score * 0.72
                displayText = cleanLabel.isEmpty ? snippet.command : cleanLabel
                secondaryText = (cleanLabel.isEmpty || cleanLabel == cleanCommand) ? nil : cleanCommand
                ranges = labelMatch.ranges
            } else {
                continue
            }

            let isDedicated = snippetContext.map { snippet.scope.isDedicated(to: $0) } ?? false
            let dedicatedBoost = isDedicated ? 25.0 : 0.0
            let totalScore = baseScore + usageAndRecencyBoost(for: snippet, nowTime: nowTime) + dedicatedBoost
            scored.append(
                TerminalCompletionItem(
                    id: "snip:\(snippet.id.uuidString)",
                    kind: .snippet(snippet),
                    displayText: displayText,
                    secondaryText: secondaryText,
                    matchRanges: ranges,
                    score: totalScore
                )
            )
        }

        scored.sort { lhs, rhs in
            if lhs.score != rhs.score { return lhs.score > rhs.score }
            if let ls = lhs.snippet, let rs = rhs.snippet {
                if let snippetContext {
                    let lDed = ls.scope.isDedicated(to: snippetContext)
                    let rDed = rs.scope.isDedicated(to: snippetContext)
                    if lDed != rDed { return lDed && !rDed }
                }
                if ls.usageCount != rs.usageCount { return ls.usageCount > rs.usageCount }
                if ls.command.utf8.count != rs.command.utf8.count { return ls.command.utf8.count < rs.command.utf8.count }
                return ls.label < rs.label
            }
            return lhs.displayText < rhs.displayText
        }
        return Array(scored.prefix(limit))
    }

    // MARK: - Strict Token Matcher Helpers

    private func tokenizeQuery(_ loweredQuery: String) -> [String] {
        loweredQuery
            .split(whereSeparator: { $0 == " " || $0 == "\t" })
            .map(String.init)
            .filter { !$0.isEmpty }
    }

    private func matchCommandText(
        _ text: String,
        fullQueryLower: String,
        tokens: [String],
        requireTrailingWordEnd: Bool = false
    ) -> (score: Double, ranges: [MatchRange])? {
        guard !text.isEmpty else { return nil }
        let loweredText = text.lowercased()

        // Single-token query: strict contiguous substring match (prefix > word boundary > substring).
        // When user already typed a trailing space (e.g. "cd " or "push "), require a word boundary
        // at start and whitespace/command boundary at end so "cd " NEVER matches "cdn1.example.com"
        // or "abcd /tmp", while "push " still matches "docker push Service env".
        if tokens.count == 1 {
            if requireTrailingWordEnd {
                let isASCIIStart = startsWithASCIIWordCharacter(fullQueryLower)
                guard let match = findTokenMatch(
                    tokenLower: fullQueryLower,
                    in: text,
                    haystackLower: loweredText,
                    from: loweredText.startIndex,
                    requireCommandBoundary: false,
                    requireExactCommandEnd: true,
                    requireWordBoundary: isASCIIStart
                ) else {
                    return nil
                }
                let coverage = (Double(fullQueryLower.count) / Double(max(1, text.count))) * 12.0
                let base: Double
                if match.isPrefix {
                    base = 160.0
                } else if match.isCommandStart {
                    base = 148.0
                } else {
                    base = 132.0
                }
                return (base + coverage, [match.range])
            }
            guard let found = findBestContiguousMatch(needleLower: fullQueryLower, in: text, haystackLower: loweredText) else {
                return nil
            }
            let coverage = (Double(fullQueryLower.count) / Double(max(1, text.count))) * 12.0
            let base: Double
            if found.isPrefix {
                base = 155.0
            } else if found.isBoundary {
                base = 130.0 - min(Double(found.range.start) * 0.12, 10.0)
            } else {
                base = 102.0 - min(Double(found.range.start) * 0.15, 10.0)
            }
            return (base + coverage, [found.range])
        }

        // Multi-token query:
        // Tier 1: full contiguous query string (e.g. "cd te" in "cd test", or "push serv" in "docker push Service env").
        let startsWithASCII = startsWithASCIIWordCharacter(fullQueryLower)
        if let direct = findBestContiguousMatch(needleLower: fullQueryLower, in: text, haystackLower: loweredText),
           direct.isPrefix || direct.isCommandStart || direct.isBoundary || !startsWithASCII {
            if !requireTrailingWordEnd || isCommandEndAfter(direct.endIndexInLowered, in: loweredText) {
                let coverage = (Double(fullQueryLower.count) / Double(max(1, text.count))) * 12.0
                let base: Double
                if direct.isPrefix {
                    base = 175.0
                } else if direct.isCommandStart {
                    base = 158.0
                } else if direct.isBoundary {
                    base = 142.0
                } else {
                    base = 128.0
                }
                return (base + coverage, [direct.range])
            }
        }

        // Tier 2: every token must match contiguously in order, with word-boundary rules
        // so "cd app-arm" NEVER matches "cd /srv/deploy/app-backend && ... deploy.sh" and
        // "cd foo" NEVER matches "cdn foo" or "abcd foo", while "push arm" matches "docker push Service_Arm".
        var ranges: [MatchRange] = []
        ranges.reserveCapacity(tokens.count)
        var searchStart = loweredText.startIndex
        var boundaryScore = 0.0
        var firstWasPrefix = false
        var firstWasCommandStart = false

        for (idx, token) in tokens.enumerated() {
            let isLastToken = (idx == tokens.count - 1)
            let isASCIIStart = startsWithASCIIWordCharacter(token)
            let requireExactCommandEnd = (idx == 0 && token.count <= 2 && isASCIIStart) || (isLastToken && requireTrailingWordEnd)
            let requireWordBoundary = (idx == 0 && isASCIIStart) || (idx > 0 && token.count <= 2 && isASCIIStart)

            guard let match = findTokenMatch(
                tokenLower: token,
                in: text,
                haystackLower: loweredText,
                from: searchStart,
                requireCommandBoundary: false,
                requireExactCommandEnd: requireExactCommandEnd,
                requireWordBoundary: requireWordBoundary
            ) else {
                return nil
            }

            if idx == 0 {
                firstWasPrefix = match.isPrefix
                firstWasCommandStart = match.isCommandStart
            }
            if match.isBoundary {
                boundaryScore += 8.0
            }
            ranges.append(match.range)
            searchStart = match.endIndexInLowered
        }

        let totalMatchedChars = tokens.reduce(0) { $0 + $1.count }
        let coverage = (Double(totalMatchedChars) / Double(max(1, text.count))) * 12.0
        let leadBase: Double
        if firstWasPrefix {
            leadBase = 132.0
        } else if firstWasCommandStart {
            leadBase = 122.0
        } else {
            leadBase = 112.0
        }
        let base = leadBase + boundaryScore + coverage
        return (base, mergeAdjacentRanges(ranges))
    }

    private struct ContiguousMatch {
        let range: MatchRange
        let endIndexInLowered: String.Index
        let isPrefix: Bool
        let isCommandStart: Bool
        let isBoundary: Bool
    }

    private func findBestContiguousMatch(
        needleLower: String,
        in original: String,
        haystackLower: String
    ) -> ContiguousMatch? {
        guard !needleLower.isEmpty, haystackLower.count >= needleLower.count else { return nil }
        var searchStart = haystackLower.startIndex
        var best: ContiguousMatch?

        while searchStart < haystackLower.endIndex,
              let foundRange = haystackLower.range(of: needleLower, range: searchStart..<haystackLower.endIndex) {
            let isPrefix = (foundRange.lowerBound == haystackLower.startIndex)
            let isCommandStart = isPrefix || isCommandBoundaryBefore(foundRange.lowerBound, in: haystackLower)
            let isBoundary = isPrefix || isWordBoundaryBefore(foundRange.lowerBound, in: haystackLower)

            if let utf16 = utf16Range(in: original, lowered: haystackLower, matchRange: foundRange) {
                let candidate = ContiguousMatch(
                    range: utf16,
                    endIndexInLowered: foundRange.upperBound,
                    isPrefix: isPrefix,
                    isCommandStart: isCommandStart,
                    isBoundary: isBoundary
                )
                if best == nil || (candidate.isPrefix && !(best!.isPrefix)) || (candidate.isBoundary && !(best!.isBoundary)) {
                    best = candidate
                    if candidate.isPrefix { break }
                }
            }

            searchStart = haystackLower.index(after: foundRange.lowerBound)
        }
        return best
    }

    private func findTokenMatch(
        tokenLower: String,
        in original: String,
        haystackLower: String,
        from startIndex: String.Index,
        requireCommandBoundary: Bool,
        requireExactCommandEnd: Bool,
        requireWordBoundary: Bool
    ) -> ContiguousMatch? {
        var cursor = startIndex
        var fallback: ContiguousMatch?

        while cursor < haystackLower.endIndex,
              let foundRange = haystackLower.range(of: tokenLower, range: cursor..<haystackLower.endIndex) {
            let isPrefix = (foundRange.lowerBound == haystackLower.startIndex)
            let isCmdStart = isPrefix || isCommandBoundaryBefore(foundRange.lowerBound, in: haystackLower)
            let isWordBound = isPrefix || isWordBoundaryBefore(foundRange.lowerBound, in: haystackLower)

            let passesStart: Bool
            if requireCommandBoundary {
                passesStart = isCmdStart
            } else if requireWordBoundary {
                passesStart = isWordBound
            } else {
                passesStart = true
            }

            let passesEnd: Bool
            if requireExactCommandEnd {
                passesEnd = isCommandEndAfter(foundRange.upperBound, in: haystackLower)
            } else {
                passesEnd = true
            }

            if passesStart && passesEnd,
               let utf16 = utf16Range(in: original, lowered: haystackLower, matchRange: foundRange) {
                let match = ContiguousMatch(
                    range: utf16,
                    endIndexInLowered: foundRange.upperBound,
                    isPrefix: isPrefix,
                    isCommandStart: isCmdStart,
                    isBoundary: isWordBound
                )
                if match.isBoundary {
                    return match
                }
                if fallback == nil {
                    fallback = match
                }
            }

            cursor = haystackLower.index(after: foundRange.lowerBound)
        }

        return fallback
    }

    private func startsWithASCIIWordCharacter(_ text: String) -> Bool {
        guard let first = text.unicodeScalars.first else { return false }
        return (first.value >= 0x30 && first.value <= 0x39)
            || (first.value >= 0x41 && first.value <= 0x5A)
            || (first.value >= 0x61 && first.value <= 0x7A)
    }

    private func isCommandEndAfter(_ index: String.Index, in text: String) -> Bool {
        if index == text.endIndex {
            return true
        }
        let after = text[index]
        return after == " " || after == "\t" || after == ";" || after == "&" || after == "|"
    }

    private func isWordBoundaryBefore(_ index: String.Index, in text: String) -> Bool {
        guard index > text.startIndex else { return true }
        let prev = text[text.index(before: index)]
        switch prev {
        case " ", "\t", "/", "-", "_", ".", ":", "=", "~", "\"", "'", ";", "|", "&":
            return true
        default:
            return false
        }
    }

    private func isCommandBoundaryBefore(_ index: String.Index, in text: String) -> Bool {
        guard index > text.startIndex else { return true }
        // Walk backwards over spaces/tabs to see if preceded by start-of-string or command separator.
        var cursor = index
        var sawSpace = false
        while cursor > text.startIndex {
            let prevIdx = text.index(before: cursor)
            let ch = text[prevIdx]
            if ch == " " || ch == "\t" {
                sawSpace = true
                cursor = prevIdx
            } else if ch == ";" || ch == "|" || ch == "&" {
                return true
            } else {
                // Allow after "sudo "
                if sawSpace {
                    let prefix = text[text.startIndex..<cursor]
                    if prefix.hasSuffix("sudo") {
                        return true
                    }
                }
                return false
            }
        }
        return true
    }

    private func utf16Range(
        in original: String,
        lowered: String,
        matchStart: String.Index,
        matchLength: Int
    ) -> MatchRange? {
        guard let end = lowered.index(matchStart, offsetBy: matchLength, limitedBy: lowered.endIndex) else {
            return nil
        }
        return utf16Range(in: original, lowered: lowered, matchRange: matchStart..<end)
    }

    private func utf16Range(
        in original: String,
        lowered: String,
        matchRange: Range<String.Index>
    ) -> MatchRange? {
        // Fast path when original and lowered have identical UTF-16 lengths (ASCII / most Unicode).
        if original.utf16.count == lowered.utf16.count {
            let start = lowered.utf16.distance(from: lowered.utf16.startIndex, to: matchRange.lowerBound)
            let length = lowered.utf16.distance(from: matchRange.lowerBound, to: matchRange.upperBound)
            guard start >= 0, length > 0, start + length <= original.utf16.count else { return nil }
            return MatchRange(start: start, length: length)
        }
        // Fallback via character offsets for rare case-folding expansions.
        let charStart = lowered.distance(from: lowered.startIndex, to: matchRange.lowerBound)
        let charLen = lowered.distance(from: matchRange.lowerBound, to: matchRange.upperBound)
        guard let origStart = original.index(original.startIndex, offsetBy: charStart, limitedBy: original.endIndex),
              let origEnd = original.index(origStart, offsetBy: charLen, limitedBy: original.endIndex) else {
            return nil
        }
        let u16Start = original.utf16.distance(from: original.utf16.startIndex, to: origStart)
        let u16Len = original.utf16.distance(from: origStart, to: origEnd)
        guard u16Len > 0 else { return nil }
        return MatchRange(start: u16Start, length: u16Len)
    }

    private func mergeAdjacentRanges(_ ranges: [MatchRange]) -> [MatchRange] {
        guard ranges.count > 1 else { return ranges }
        let sorted = ranges.sorted { $0.start < $1.start }
        var merged: [MatchRange] = [sorted[0]]
        for r in sorted.dropFirst() {
            if let last = merged.last, r.start <= last.start + last.length {
                let newEnd = max(last.start + last.length, r.start + r.length)
                merged[merged.count - 1] = MatchRange(start: last.start, length: newEnd - last.start)
            } else {
                merged.append(r)
            }
        }
        return merged
    }

    private func usageAndRecencyBoost(for snippet: Snippet, nowTime: TimeInterval) -> Double {
        let usageBoost = min(log2(Double(snippet.usageCount) + 1.0) * 5.0, 22.0)
        var recencyBoost = 0.0
        if let lastUsed = snippet.lastUsedAt {
            let ageDays = max(0.0, (nowTime - lastUsed.timeIntervalSinceReferenceDate) / 86_400.0)
            recencyBoost = 12.0 * exp(-ageDays / 14.0)
        }
        return usageBoost + recencyBoost
    }

    // MARK: - Shell Escaping

    public static func escapeShellToken(
        _ name: String,
        inDoubleQuotes: Bool = false,
        inSingleQuotes: Bool = false
    ) -> String {
        if inSingleQuotes {
            return name.replacingOccurrences(of: "'", with: "'\\''")
        }
        if inDoubleQuotes {
            var out = ""
            out.reserveCapacity(name.count)
            for ch in name {
                if ch == "\"" || ch == "\\" || ch == "$" || ch == "`" {
                    out.append("\\")
                }
                out.append(ch)
            }
            return out
        }

        let specials: Set<Character> = [
            " ", "\t", "'", "\"", "\\", "(", ")", "&", ";", "|", "<", ">", "$", "`", "*", "?", "[", "]", "!", "#"
        ]
        var out = ""
        out.reserveCapacity(name.count)
        for ch in name {
            if specials.contains(ch) {
                out.append("\\")
            }
            out.append(ch)
        }
        return out
    }
}
