import Foundation

public struct TerminalInputState: Hashable, Sendable {
    public var currentLine: String
    public var isAlternateScreen: Bool
    public var isPasswordPrompt: Bool
    public var isDismissedForCurrentLine: Bool
    public var hasObservedShellPrompt: Bool
    public var currentWorkingDirectory: String?
    public var homeDirectory: String?
    public var minQueryLength: Int

    public init(
        currentLine: String = "",
        isAlternateScreen: Bool = false,
        isPasswordPrompt: Bool = false,
        isDismissedForCurrentLine: Bool = false,
        hasObservedShellPrompt: Bool = false,
        currentWorkingDirectory: String? = nil,
        minQueryLength: Int = 2,
        homeDirectory: String? = nil
    ) {
        self.currentLine = currentLine
        self.isAlternateScreen = isAlternateScreen
        self.isPasswordPrompt = isPasswordPrompt
        self.isDismissedForCurrentLine = isDismissedForCurrentLine
        self.hasObservedShellPrompt = hasObservedShellPrompt
        self.currentWorkingDirectory = currentWorkingDirectory
        self.homeDirectory = homeDirectory
        self.minQueryLength = max(1, minQueryLength)
    }

    public var activeQuery: String {
        guard !isAlternateScreen, !isPasswordPrompt, !isDismissedForCurrentLine else {
            return ""
        }
        let trimmed = currentLine.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty, !trimmed.hasPrefix("#") else {
            return ""
        }
        guard trimmed.count >= minQueryLength else {
            return ""
        }
        return trimmed
    }

    public var shouldShowPopup: Bool {
        !activeQuery.isEmpty
    }
}

public final class TerminalInputTracker: @unchecked Sendable {
    private let lock = NSLock()
    private var _state: TerminalInputState
    private var directoryStack: [String] = []

    public init(minQueryLength: Int = 2) {
        self._state = TerminalInputState(minQueryLength: max(1, minQueryLength))
    }

    public var minQueryLength: Int {
        get {
            lock.lock()
            defer { lock.unlock() }
            return _state.minQueryLength
        }
        set {
            lock.lock()
            defer { lock.unlock() }
            _state.minQueryLength = max(1, newValue)
        }
    }

    public var state: TerminalInputState {
        lock.lock()
        defer { lock.unlock() }
        return _state
    }

    public func handleUserInputText(_ text: String) {
        guard !text.isEmpty else { return }
        lock.lock()
        defer { lock.unlock() }

        for ch in text {
            switch ch {
            case "\r", "\n":
                clearForNewLineLocked()
            case "\u{7f}", "\u{08}":
                backspaceLocked()
            case "\u{03}", "\u{15}":
                clearForNewLineLocked()
            case "\u{17}":
                wordBackspaceLocked()
            case "\u{01}", "\u{05}":
                navigationInterruptLocked()
            case "\u{1b}":
                navigationInterruptLocked()
                return
            default:
                guard !_state.isAlternateScreen, !_state.isPasswordPrompt else {
                    continue
                }
                if isPrintableCharacter(ch) {
                    _state.currentLine.append(ch)
                }
            }
        }
    }

    public func handleBackspace() {
        lock.lock()
        defer { lock.unlock() }
        backspaceLocked()
    }

    public func handleWordBackspace() {
        lock.lock()
        defer { lock.unlock() }
        wordBackspaceLocked()
    }

    public func handleClearLine() {
        lock.lock()
        defer { lock.unlock() }
        clearForNewLineLocked()
    }

    public func handleEnter() {
        lock.lock()
        defer { lock.unlock() }
        clearForNewLineLocked()
    }

    public func handleNavigationInterrupt() {
        lock.lock()
        defer { lock.unlock() }
        navigationInterruptLocked()
    }

    public func dismissCurrentLine() {
        lock.lock()
        defer { lock.unlock() }
        _state.isDismissedForCurrentLine = true
    }

    public func updateAlternateScreen(_ isAlternate: Bool) {
        lock.lock()
        defer { lock.unlock() }
        _state.isAlternateScreen = isAlternate
        if isAlternate {
            _state.currentLine = ""
            _state.isDismissedForCurrentLine = false
        }
    }

    public func observeTerminalOutput(_ outputChunk: String) {
        guard !outputChunk.isEmpty else { return }

        // Perform all string scanning, alt-screen detection, ANSI stripping, and prompt matching
        // outside the NSLock critical section so high-throughput terminal output never stalls UI input.
        let altScreenTransition: Bool?
        let oscTransitions: (osc7Directory: String?, osc133PromptObserved: Bool)
        let hasEscape = outputChunk.utf8.contains(0x1B)
        if hasEscape {
            altScreenTransition = detectLastAltScreenTransition(in: outputChunk)
            oscTransitions = extractOSCTransitions(in: outputChunk)
        } else {
            altScreenTransition = nil
            oscTransitions = (nil, false)
        }

        // Only inspect the trailing <= 1024 UTF-8 bytes for prompt detection.
        let tailSlice = trailingUTF8Slice(of: outputChunk, maxBytes: 1024)
        let cleanedTail: String
        if hasEscape && tailSlice.utf8.contains(0x1B) {
            cleanedTail = stripANSISequences(tailSlice)
        } else {
            cleanedTail = String(tailSlice)
        }

        let lastLines = extractLastTwoNonEmptyLines(from: cleanedTail)
        let isPasswordPrompt: Bool
        let isNormalShellPrompt: Bool
        let promptWorkingDirectory: String?
        if let lastLines {
            isPasswordPrompt = isPasswordPromptLine(lastLines.lastLine.lowercased())
            isNormalShellPrompt = isPasswordPrompt ? false : looksLikeNormalShellPrompt(cleanedTail)
            promptWorkingDirectory = isNormalShellPrompt
                ? Self.extractWorkingDirectoryFromPrompt(
                    lastLine: String(lastLines.lastLine),
                    previousLine: lastLines.previousLine.map(String.init)
                )
                : nil
        } else {
            isPasswordPrompt = false
            isNormalShellPrompt = false
            promptWorkingDirectory = nil
        }

        lock.lock()
        defer { lock.unlock() }

        if let enterAlt = altScreenTransition {
            if enterAlt {
                _state.isAlternateScreen = true
                _state.currentLine = ""
                _state.isDismissedForCurrentLine = false
            } else {
                _state.isAlternateScreen = false
            }
        }

        if isPasswordPrompt {
            _state.isPasswordPrompt = true
            _state.currentLine = ""
            _state.isDismissedForCurrentLine = false
        } else {
            if isNormalShellPrompt || oscTransitions.osc133PromptObserved {
                _state.hasObservedShellPrompt = true
                if _state.isPasswordPrompt {
                    _state.isPasswordPrompt = false
                }
            }
            if let candidateCWD = oscTransitions.osc7Directory ?? promptWorkingDirectory {
                _state.currentWorkingDirectory = Self.canonicalizePath(candidateCWD, homeDirectory: _state.homeDirectory) ?? candidateCWD
            }
        }
    }

    public func setHomeDirectory(_ directory: String?) {
        let normalized = directory.flatMap { Self.normalizeWorkingDirectoryInput($0) }
        let validHome = normalized.flatMap { ($0.hasPrefix("/") && $0 != "/") ? $0 : nil }
        lock.lock()
        defer { lock.unlock() }
        _state.homeDirectory = validHome
        if let validHome, let currentCWD = _state.currentWorkingDirectory {
            _state.currentWorkingDirectory = Self.canonicalizePath(currentCWD, homeDirectory: validHome) ?? currentCWD
        }
    }

    public func markShellPromptObserved(workingDirectory: String? = nil) {
        let normalized = workingDirectory.flatMap { Self.normalizeWorkingDirectoryInput($0) }
        lock.lock()
        defer { lock.unlock() }
        _state.hasObservedShellPrompt = true
        _state.isPasswordPrompt = false
        if let normalized {
            _state.currentWorkingDirectory = Self.canonicalizePath(normalized, homeDirectory: _state.homeDirectory) ?? normalized
        }
    }

    public func updateWorkingDirectory(_ directory: String?) {
        let normalized = directory.flatMap { Self.normalizeWorkingDirectoryInput($0) }
        lock.lock()
        defer { lock.unlock() }
        if let normalized {
            _state.currentWorkingDirectory = Self.canonicalizePath(normalized, homeDirectory: _state.homeDirectory) ?? normalized
        }
    }

    public func buildReplacementPayload(for command: String, execute: Bool) -> String {
        lock.lock()
        let deleteCount = _state.currentLine.count
        lock.unlock()

        let backspaces = deleteCount > 0 ? String(repeating: "\u{7f}", count: deleteCount) : ""
        return backspaces + command + (execute ? "\r" : "")
    }

    public func buildIncrementalReplacementPayload(for targetLine: String, execute: Bool) -> String {
        lock.lock()
        let currentChars = Array(_state.currentLine)
        lock.unlock()

        let targetChars = Array(targetLine)
        var commonPrefix = 0
        let limit = min(currentChars.count, targetChars.count)
        while commonPrefix < limit && currentChars[commonPrefix] == targetChars[commonPrefix] {
            commonPrefix += 1
        }
        let deleteCount = currentChars.count - commonPrefix
        let backspaces = deleteCount > 0 ? String(repeating: "\u{7f}", count: deleteCount) : ""
        let insertion = String(targetChars[commonPrefix...])
        return backspaces + insertion + (execute ? "\r" : "")
    }

    public func buildTokenReplacementPayload(typedTokenLength: Int, replacement: String, execute: Bool) -> String {
        let deleteCount = max(0, typedTokenLength)
        let backspaces = deleteCount > 0 ? String(repeating: "\u{7f}", count: deleteCount) : ""
        return backspaces + replacement + (execute ? "\r" : "")
    }

    public func replaceTrailingToken(typedTokenLength: Int, with replacement: String) {
        lock.lock()
        defer { lock.unlock() }
        let removeCount = min(max(0, typedTokenLength), _state.currentLine.count)
        if removeCount > 0 {
            _state.currentLine.removeLast(removeCount)
        }
        _state.currentLine.append(replacement)
        _state.isDismissedForCurrentLine = false
    }

    public func replaceCurrentLine(with line: String, dismiss: Bool = false) {
        lock.lock()
        defer { lock.unlock() }
        _state.currentLine = line
        _state.isDismissedForCurrentLine = dismiss
    }

    /// Optimistically tracks `cd` transitions and flags directory-mutating commands on Enter.
    @discardableResult
    public func applySubmittedCommand(_ rawCommand: String) -> (directoryChanged: Bool, mayMutateDirectory: Bool) {
        let trimmed = rawCommand.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return (false, false) }

        let segments = Self.splitShellSegments(trimmed)
        let mutatingCommands: Set<String> = [
            "mkdir", "rmdir", "rm", "mv", "cp", "touch", "ln", "tar", "unzip", "zip", "wget", "curl", "tee"
        ]
        var mayMutate = false
        for segment in segments {
            let s = segment.trimmingCharacters(in: .whitespaces)
            if s.contains(">") {
                mayMutate = true
                break
            }
            if let first = s.split(whereSeparator: { $0 == " " || $0 == "\t" }).first {
                let cmd = String(first)
                if mutatingCommands.contains(cmd) {
                    mayMutate = true
                    break
                }
                if cmd == "git" && s.contains("clone") {
                    mayMutate = true
                    break
                }
            }
        }

        var dirChanged = false
        lock.lock()
        defer { lock.unlock() }
        var cwd = _state.currentWorkingDirectory ?? "~"
        let homeDir = _state.homeDirectory
        for segment in segments {
            guard let command = Self.extractDirectoryCommand(from: segment) else { continue }
            switch command {
            case .cd(let target):
                if target == "-" {
                    // Unknown OLDPWD; wait for next shell prompt / OSC 7.
                    continue
                }
                if let resolved = Self.resolvePath(target, relativeTo: cwd, homeDirectory: homeDir) {
                    if resolved != _state.currentWorkingDirectory {
                        _state.currentWorkingDirectory = resolved
                        dirChanged = true
                    }
                    cwd = resolved
                }
            case .pushd(let target):
                if let target {
                    if let resolved = Self.resolvePath(target, relativeTo: cwd, homeDirectory: homeDir) {
                        directoryStack.append(cwd)
                        if directoryStack.count > 64 {
                            directoryStack.removeFirst(directoryStack.count - 64)
                        }
                        if resolved != _state.currentWorkingDirectory {
                            _state.currentWorkingDirectory = resolved
                            dirChanged = true
                        }
                        cwd = resolved
                    }
                } else if let top = directoryStack.popLast() {
                    directoryStack.append(cwd)
                    if top != _state.currentWorkingDirectory {
                        _state.currentWorkingDirectory = top
                        dirChanged = true
                    }
                    cwd = top
                }
            case .popd:
                if let popped = directoryStack.popLast() {
                    if popped != _state.currentWorkingDirectory {
                        _state.currentWorkingDirectory = popped
                        dirChanged = true
                    }
                    cwd = popped
                }
            }
        }
        return (dirChanged, mayMutate)
    }

    public func clearObservedShellPrompt() {
        lock.lock()
        defer { lock.unlock() }
        _state.hasObservedShellPrompt = false
    }

    public func reset(preservePromptState: Bool = false) {
        lock.lock()
        defer { lock.unlock() }
        let minLen = _state.minQueryLength
        let cwd = _state.currentWorkingDirectory
        let home = _state.homeDirectory
        let observed = preservePromptState ? _state.hasObservedShellPrompt : false
        let isAlt = preservePromptState ? _state.isAlternateScreen : false
        _state = TerminalInputState(
            isAlternateScreen: isAlt,
            hasObservedShellPrompt: observed,
            currentWorkingDirectory: cwd,
            minQueryLength: minLen,
            homeDirectory: home
        )
    }

    public func resetAll() {
        lock.lock()
        defer { lock.unlock() }
        let minLen = _state.minQueryLength
        directoryStack.removeAll()
        _state = TerminalInputState(minQueryLength: minLen)
    }

    // MARK: - Working Directory Extraction & Path Normalization

    public static func normalizeWorkingDirectoryInput(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        var path = trimmed
        if path.lowercased().hasPrefix("file://") {
            if let url = URL(string: path), !url.path.isEmpty {
                path = url.path
            } else {
                let withoutScheme = String(path.dropFirst("file://".count))
                if let slashIdx = withoutScheme.firstIndex(of: "/") {
                    let rawPath = String(withoutScheme[slashIdx...])
                    path = rawPath.removingPercentEncoding ?? rawPath
                } else {
                    return nil
                }
            }
        }

        return normalizePathString(path)
    }

    public static func extractWorkingDirectoryFromPrompt(_ promptLine: String) -> String? {
        let strippedRight = stripRightPrompt(from: promptLine[...])
        var line = strippedRight.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !line.isEmpty else { return nil }

        let asciiPromptChars: Set<Character> = ["$", "#", "%", ">"]
        if let last = line.last, asciiPromptChars.contains(last) {
            if last == ">" {
                if line.hasPrefix("<") || line == ">" || line == ">>>" {
                    return nil
                }
                let beforeGt = line.dropLast().trimmingCharacters(in: .whitespaces)
                let words = beforeGt.split(whereSeparator: { $0.isWhitespace })
                if !words.isEmpty && words.allSatisfy({ ps2PromptPrefixes.contains(String($0).lowercased()) }) {
                    return nil
                }
            }
            let beforeGlyphIdx = line.index(before: line.endIndex)
            let rawPrefix = line[..<beforeGlyphIdx]
            let hasSpaceBefore = rawPrefix.last?.isWhitespace == true
            let trimmedNewlines = strippedRight.trimmingCharacters(in: .newlines)
            let hadTrailingSpace = trimmedNewlines.last == " " || trimmedNewlines.last == "\t"
            return parseASCIIPromptPrefix(
                rawPrefix,
                glyph: last,
                hadTrailingSpace: hadTrailingSpace,
                hasSpaceBeforeGlyph: hasSpaceBefore
            )?.workingDirectory
        }

        let promptChars: Set<Character> = ["❯", "➜", "λ", "»", "▶"]
        if let last = line.last, promptChars.contains(last) {
            line.removeLast()
            line = line.trimmingCharacters(in: .whitespaces)
        } else {
            return nil
        }

        // Handle Powerlevel10k/Kali style `┌──(ops@prod)-[~/srv/app]` when on single line
        if let bracketPath = extractBracketedPathSuffix(from: line) {
            return bracketPath
        }

        line = stripTrailingBranchSuffix(from: line)

        let hadBracket = line.hasSuffix("]") && line.contains("[")
        if hadBracket {
            line.removeLast()
            line = line.trimmingCharacters(in: .whitespaces)
        }

        // Pattern 1: user@host:/path or user@host:~ or user@host:~/sub
        if let atIdx = line.lastIndex(of: "@"),
           let colonIdx = line[atIdx...].firstIndex(of: ":") {
            let candidate = String(line[line.index(after: colonIdx)...]).trimmingCharacters(in: .whitespaces)
            if let normalized = validatePromptPathCandidate(candidate) {
                return normalized
            }
        }

        // Pattern 2: [user@host /path] or bare /path or ~/path at end of prompt
        if let spaceIdx = line.lastIndex(of: " ") {
            let candidate = String(line[line.index(after: spaceIdx)...]).trimmingCharacters(in: .whitespaces)
            if let normalized = validatePromptPathCandidate(candidate) {
                return normalized
            }
        }

        return validatePromptPathCandidate(line)
    }

    public static func extractWorkingDirectoryFromPrompt(lastLine: String, previousLine: String? = nil) -> String? {
        if let single = extractWorkingDirectoryFromPrompt(lastLine) {
            return single
        }
        guard let previousLine else { return nil }
        let trimmedLast = lastLine.trimmingCharacters(in: .whitespacesAndNewlines)
        let isMinimalPromptLine = trimmedLast.count <= 24 || trimmedLast.hasPrefix("╰") || trimmedLast.hasPrefix("└")
        guard isMinimalPromptLine else { return nil }

        let strippedPrev = stripRightPrompt(from: previousLine[...])
        var prev = strippedPrev.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !prev.isEmpty else { return nil }

        if let bracketPath = extractBracketedPathSuffix(from: prev) {
            return bracketPath
        }

        // Strip leading box-drawing characters (e.g. "╭─", "┌─", "│ ")
        while let first = prev.first, "╭┌│─└╰ ".contains(first) {
            prev.removeFirst()
        }
        prev = prev.trimmingCharacters(in: .whitespaces)
        guard !prev.isEmpty else { return nil }

        // Split before Starship / P10k status segments using earliest unambiguous marker first,
        // falling back to " on " only when none of the unambiguous markers are present.
        let primarySeparators = [" on  ", " via ", " is ", " took ", " at ", " git:(", " (", " ["]
        var earliestBound: String.Index?
        for separator in primarySeparators {
            if let range = prev.range(of: separator) {
                let prefix = prev[..<range.lowerBound].trimmingCharacters(in: .whitespaces)
                if !prefix.isEmpty {
                    if earliestBound == nil || range.lowerBound < earliestBound! {
                        earliestBound = range.lowerBound
                    }
                }
            }
        }
        if let earliestBound {
            prev = String(prev[..<earliestBound]).trimmingCharacters(in: .whitespaces)
        } else if let range = prev.range(of: " on ", options: .backwards) {
            let prefix = String(prev[..<range.lowerBound]).trimmingCharacters(in: .whitespaces)
            if !prefix.isEmpty {
                prev = prefix
            }
        }

        if let atIdx = prev.lastIndex(of: "@"),
           let colonIdx = prev[atIdx...].firstIndex(of: ":") {
            let candidate = String(prev[prev.index(after: colonIdx)...]).trimmingCharacters(in: .whitespaces)
            if let normalized = validatePromptPathCandidate(candidate) {
                return normalized
            }
        }

        if let spaceIdx = prev.lastIndex(of: " ") {
            let candidate = String(prev[prev.index(after: spaceIdx)...]).trimmingCharacters(in: .whitespaces)
            if let normalized = validatePromptPathCandidate(candidate) {
                return normalized
            }
        }

        return validatePromptPathCandidate(prev)
    }

    public static func canonicalizePath(_ path: String, homeDirectory: String?) -> String? {
        guard let normalized = normalizePathString(path) else { return nil }
        guard let homeDirectory,
              let normalizedHome = normalizePathString(homeDirectory),
              normalizedHome.hasPrefix("/"),
              normalizedHome != "/" else {
            return normalized
        }
        if normalized == normalizedHome {
            return "~"
        }
        if normalized.hasPrefix(normalizedHome + "/") {
            return "~/" + normalized.dropFirst(normalizedHome.count + 1)
        }
        return normalized
    }

    public static func resolvePath(_ path: String, relativeTo baseDirectory: String, homeDirectory: String? = nil) -> String? {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty || trimmed == "~" {
            return "~"
        }
        // Reject ~otheruser forms instead of resolving relative to CWD.
        if trimmed.hasPrefix("~") && trimmed != "~" && !trimmed.hasPrefix("~/") {
            return nil
        }

        let normalizedHome: String? = homeDirectory
            .flatMap { normalizePathString($0) }
            .flatMap { ($0.hasPrefix("/") && $0 != "/") ? $0 : nil }

        if trimmed.hasPrefix("~/") {
            if let home = normalizedHome {
                let expanded = home + String(trimmed.dropFirst(1))
                return canonicalizePath(expanded, homeDirectory: home)
            }
            return normalizePathString(trimmed)
        }
        if trimmed.hasPrefix("/") {
            return canonicalizePath(trimmed, homeDirectory: normalizedHome)
        }

        let base = normalizePathString(baseDirectory) ?? "~"
        let effectiveBase: String
        if let home = normalizedHome, (base == "~" || base.hasPrefix("~/")) {
            effectiveBase = (base == "~") ? home : (home + String(base.dropFirst(1)))
        } else {
            effectiveBase = base
        }

        let joined: String
        if effectiveBase == "/" {
            joined = "/\(trimmed)"
        } else {
            joined = "\(effectiveBase)/\(trimmed)"
        }
        return canonicalizePath(joined, homeDirectory: normalizedHome)
    }

    public static func normalizePathString(_ path: String) -> String? {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        for scalar in trimmed.unicodeScalars {
            if scalar.value < 0x20 || scalar.value == 0x7F {
                return nil
            }
        }

        if trimmed == "/" { return "/" }
        if trimmed == "~" || trimmed == "~/" { return "~" }

        let isTilde = trimmed.hasPrefix("~/")
        let isAbsolute = trimmed.hasPrefix("/")
        guard isTilde || isAbsolute else { return nil }

        let body = isTilde ? String(trimmed.dropFirst(2)) : String(trimmed.dropFirst(1))
        var stack: [String] = []
        for component in body.split(separator: "/") {
            if component.isEmpty || component == "." {
                continue
            } else if component == ".." {
                if !stack.isEmpty {
                    stack.removeLast()
                } else if isTilde {
                    // Cannot reliably resolve parent above ~ without knowing remote $HOME.
                    return nil
                }
            } else {
                stack.append(String(component))
            }
        }

        if isTilde {
            return stack.isEmpty ? "~" : "~/\(stack.joined(separator: "/"))"
        } else {
            return stack.isEmpty ? "/" : "/\(stack.joined(separator: "/"))"
        }
    }

    private static func validatePromptPathCandidate(_ candidate: String) -> String? {
        guard !candidate.isEmpty else { return nil }
        guard candidate == "~" || candidate.hasPrefix("~/") || candidate.hasPrefix("/") else {
            return nil
        }
        return normalizePathString(candidate)
    }

    private static func extractBracketedPathSuffix(from line: String) -> String? {
        guard line.hasSuffix("]"), let openBracket = line.lastIndex(of: "[") else {
            return nil
        }
        let inner = String(line[line.index(after: openBracket)..<line.index(before: line.endIndex)])
            .trimmingCharacters(in: .whitespaces)
        return validatePromptPathCandidate(inner)
    }

    private static func stripTrailingBranchSuffix(from line: String) -> String {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        for marker in [" git:(", " ("] {
            if trimmed.hasSuffix(")"), let range = trimmed.range(of: marker, options: .backwards) {
                let prefix = String(trimmed[..<range.lowerBound]).trimmingCharacters(in: .whitespaces)
                if !prefix.isEmpty {
                    return prefix
                }
            }
        }
        if trimmed.hasSuffix("]"), let openRange = trimmed.range(of: " [", options: .backwards) {
            let inner = String(trimmed[openRange.upperBound..<trimmed.index(before: trimmed.endIndex)])
                .trimmingCharacters(in: .whitespaces)
            // Keep `[user@host /path]` intact, strip `[branch]` suffixes.
            if validatePromptPathCandidate(inner) == nil && !inner.contains(" ") {
                let prefix = String(trimmed[..<openRange.lowerBound]).trimmingCharacters(in: .whitespaces)
                if !prefix.isEmpty {
                    return prefix
                }
            }
        }
        return trimmed
    }

    private struct PendingHeredoc {
        let delimiter: String
        let stripTabs: Bool
    }

    private enum ShellParenScope {
        case arithmetic(innerParens: Int)
        case bracketArithmetic(innerBrackets: Int)
        case commandSubst
        case subshell
    }

    private static func splitShellSegments(_ command: String) -> [String] {
        var segments: [String] = []
        var current = ""
        var inSingleQuote = false
        var inDoubleQuote = false
        var escaped = false
        var pendingHeredocs: [PendingHeredoc] = []
        var scopeStack: [ShellParenScope] = []
        let chars = Array(command)
        var i = 0

        func inArithmeticScope() -> Bool {
            switch scopeStack.last {
            case .arithmetic, .bracketArithmetic:
                return true
            case .commandSubst, .subshell, nil:
                return false
            }
        }

        func isArithmeticDoubleParenOpen(at index: Int) -> Bool {
            guard index + 1 < chars.count && chars[index + 1] == "(" else { return false }
            if index == 0 { return true }
            let prev = chars[index - 1]
            if prev.isWhitespace || ";|&({!".contains(prev) {
                return true
            }
            let lastWord = current
                .split(whereSeparator: { $0.isWhitespace || ";|&({!".contains($0) })
                .last
                .map(String.init)
            if let lastWord, ["for", "if", "elif", "while", "until"].contains(lastWord) {
                return true
            }
            return false
        }

        func consumeHeredocBodies() {
            while !pendingHeredocs.isEmpty && i < chars.count {
                let heredoc = pendingHeredocs.removeFirst()
                while i < chars.count {
                    let lineStart = i
                    while i < chars.count && chars[i] != "\n" && chars[i] != "\r" {
                        i += 1
                    }
                    var line = String(chars[lineStart..<i])
                    if i < chars.count {
                        if chars[i] == "\r" && i + 1 < chars.count && chars[i + 1] == "\n" {
                            i += 2
                        } else {
                            i += 1
                        }
                    }
                    if heredoc.stripTabs {
                        while line.first == "\t" {
                            line.removeFirst()
                        }
                    }
                    if line == heredoc.delimiter {
                        break
                    }
                }
            }
        }

        while i < chars.count {
            let ch = chars[i]
            if escaped {
                if ch == "\n" {
                    // Line continuation: drop backslash + newline
                    if current.last == "\\" {
                        current.removeLast()
                    }
                    escaped = false
                    i += 1
                    continue
                }
                if ch == "\r" {
                    if current.last == "\\" {
                        current.removeLast()
                    }
                    escaped = false
                    if i + 1 < chars.count && chars[i + 1] == "\n" {
                        i += 2
                    } else {
                        i += 1
                    }
                    continue
                }
                current.append(ch)
                escaped = false
                i += 1
                continue
            }
            if ch == "\\" && !inSingleQuote {
                current.append(ch)
                escaped = true
                i += 1
                continue
            }
            if ch == "'" && !inDoubleQuote {
                inSingleQuote.toggle()
                current.append(ch)
                i += 1
                continue
            }
            if ch == "\"" && !inSingleQuote {
                inDoubleQuote.toggle()
                current.append(ch)
                i += 1
                continue
            }
            if !inSingleQuote && !inDoubleQuote {
                let inArithmetic = inArithmeticScope()
                if ch == "#" && !inArithmetic {
                    let isWordStart = current.trimmingCharacters(in: .whitespaces).isEmpty
                        || (i > 0 && chars[i - 1].isWhitespace)
                    if isWordStart {
                        while i < chars.count && chars[i] != "\n" && chars[i] != "\r" {
                            i += 1
                        }
                        continue
                    }
                }
                if ch == "$", i + 1 < chars.count {
                    if chars[i + 1] == "(" {
                        if i + 2 < chars.count && chars[i + 2] == "(" {
                            scopeStack.append(.arithmetic(innerParens: 0))
                            current.append(contentsOf: "$((")
                            i += 3
                            continue
                        } else {
                            scopeStack.append(.commandSubst)
                            current.append(contentsOf: "$(")
                            i += 2
                            continue
                        }
                    } else if chars[i + 1] == "[" {
                        scopeStack.append(.bracketArithmetic(innerBrackets: 0))
                        current.append(contentsOf: "$[")
                        i += 2
                        continue
                    }
                }
                if ch == "(" {
                    if case .arithmetic(let innerParens) = scopeStack.last {
                        scopeStack[scopeStack.count - 1] = .arithmetic(innerParens: innerParens + 1)
                        current.append(ch)
                        i += 1
                        continue
                    }
                    if isArithmeticDoubleParenOpen(at: i) {
                        scopeStack.append(.arithmetic(innerParens: 0))
                        current.append(contentsOf: "((")
                        i += 2
                        continue
                    }
                    scopeStack.append(.subshell)
                    current.append(ch)
                    i += 1
                    continue
                }
                if ch == ")" {
                    switch scopeStack.last {
                    case .arithmetic(let innerParens):
                        if innerParens > 0 {
                            scopeStack[scopeStack.count - 1] = .arithmetic(innerParens: innerParens - 1)
                            current.append(ch)
                            i += 1
                            continue
                        } else if i + 1 < chars.count && chars[i + 1] == ")" {
                            scopeStack.removeLast()
                            current.append(contentsOf: "))")
                            i += 2
                            continue
                        }
                    case .commandSubst, .subshell:
                        scopeStack.removeLast()
                        current.append(ch)
                        i += 1
                        continue
                    case .bracketArithmetic, nil:
                        break
                    }
                }
                if ch == "[" {
                    if case .bracketArithmetic(let innerBrackets) = scopeStack.last {
                        scopeStack[scopeStack.count - 1] = .bracketArithmetic(innerBrackets: innerBrackets + 1)
                        current.append(ch)
                        i += 1
                        continue
                    }
                }
                if ch == "]" {
                    if case .bracketArithmetic(let innerBrackets) = scopeStack.last {
                        if innerBrackets > 0 {
                            scopeStack[scopeStack.count - 1] = .bracketArithmetic(innerBrackets: innerBrackets - 1)
                        } else {
                            scopeStack.removeLast()
                        }
                        current.append(ch)
                        i += 1
                        continue
                    }
                }
                if ch == "<" && i + 1 < chars.count && chars[i + 1] == "<" {
                    // Distinguish heredoc (`<<` / `<<-`) from here-string (`<<<`).
                    if i + 2 < chars.count && chars[i + 2] == "<" {
                        current.append(contentsOf: "<<<")
                        i += 3
                        continue
                    }
                    // Inside arithmetic `$((...))` / `((...))` / `$[...]`, `<<` / `<<=` is bit-shift, not heredoc.
                    if inArithmetic {
                        current.append(contentsOf: "<<")
                        i += 2
                        continue
                    }
                    current.append(contentsOf: "<<")
                    i += 2
                    var stripTabs = false
                    if i < chars.count && chars[i] == "-" {
                        stripTabs = true
                        current.append("-")
                        i += 1
                    }
                    while i < chars.count && (chars[i] == " " || chars[i] == "\t") {
                        current.append(chars[i])
                        i += 1
                    }
                    var delimiter = ""
                    var delimInSingle = false
                    var delimInDouble = false
                    var delimEscaped = false
                    while i < chars.count {
                        let dch = chars[i]
                        if delimEscaped {
                            delimiter.append(dch)
                            current.append(dch)
                            delimEscaped = false
                            i += 1
                            continue
                        }
                        if dch == "\\" && !delimInSingle {
                            delimEscaped = true
                            current.append(dch)
                            i += 1
                            continue
                        }
                        if dch == "'" && !delimInDouble {
                            delimInSingle.toggle()
                            current.append(dch)
                            i += 1
                            continue
                        }
                        if dch == "\"" && !delimInSingle {
                            delimInDouble.toggle()
                            current.append(dch)
                            i += 1
                            continue
                        }
                        if !delimInSingle && !delimInDouble &&
                            (dch.isWhitespace || dch == ";" || dch == "&" || dch == "|" || dch == "<" || dch == ">" || dch == "(" || dch == ")") {
                            break
                        }
                        delimiter.append(dch)
                        current.append(dch)
                        i += 1
                    }
                    if !delimiter.isEmpty {
                        pendingHeredocs.append(PendingHeredoc(delimiter: delimiter, stripTabs: stripTabs))
                    }
                    continue
                }
                if (ch == ";" && !inArithmetic) || ch == "\n" || ch == "\r" {
                    let trimmedSeg = current.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmedSeg.isEmpty {
                        segments.append(current)
                    }
                    current = ""
                    if ch == "\r" && i + 1 < chars.count && chars[i + 1] == "\n" {
                        i += 2
                    } else {
                        i += 1
                    }
                    if (ch == "\n" || ch == "\r") && !pendingHeredocs.isEmpty {
                        consumeHeredocBodies()
                    }
                    continue
                }
                if !inArithmetic, (ch == "&" || ch == "|"), i + 1 < chars.count, chars[i + 1] == ch {
                    let trimmedSeg = current.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmedSeg.isEmpty {
                        segments.append(current)
                    }
                    current = ""
                    i += 2
                    continue
                }
            }
            current.append(ch)
            i += 1
        }
        let trimmedSeg = current.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedSeg.isEmpty {
            segments.append(current)
        }
        return segments
    }

    private enum DirectoryCommand {
        case cd(String)
        case pushd(String?)
        case popd
    }

    private static func extractDirectoryCommand(from segment: String) -> DirectoryCommand? {
        let tokens = tokenizeShellWords(segment)
        guard let cmd = tokens.first?.value else { return nil }
        switch cmd {
        case "cd":
            var idx = 1
            while idx < tokens.count {
                let tok = tokens[idx]
                if tok.value == "--" && !tok.wasQuoted {
                    idx += 1
                    break
                }
                if tok.value.hasPrefix("-") && tok.value.count > 1 && !tok.wasQuoted {
                    idx += 1
                    continue
                }
                break
            }
            guard idx < tokens.count else { return .cd("~") }
            let target = tokens[idx]
            if target.containsUnquotedExpansion { return nil }
            if target.value.isEmpty {
                return target.wasQuoted ? nil : .cd("~")
            }
            return .cd(target.value)
        case "pushd":
            var idx = 1
            while idx < tokens.count {
                let tok = tokens[idx]
                if tok.value == "--" && !tok.wasQuoted {
                    idx += 1
                    break
                }
                if tok.value == "-n" && !tok.wasQuoted {
                    idx += 1
                    continue
                }
                break
            }
            guard idx < tokens.count else { return .pushd(nil) }
            let target = tokens[idx]
            if target.containsUnquotedExpansion { return nil }
            if target.value.isEmpty {
                return target.wasQuoted ? nil : .pushd(nil)
            }
            return .pushd(target.value)
        case "popd":
            return .popd
        default:
            return nil
        }
    }

    private struct ShellWordToken {
        let value: String
        let wasQuoted: Bool
        let containsUnquotedExpansion: Bool
    }

    private static func tokenizeShellWords(_ segment: String) -> [ShellWordToken] {
        var tokens: [ShellWordToken] = []
        var current = ""
        var inSingle = false
        var inDouble = false
        var escaped = false
        var hadContent = false
        var wasQuoted = false
        var hasExpansion = false

        for ch in segment {
            if escaped {
                current.append(ch)
                hadContent = true
                escaped = false
                continue
            }
            if ch == "\\" && !inSingle {
                escaped = true
                hadContent = true
                continue
            }
            if ch == "'" && !inDouble {
                inSingle.toggle()
                wasQuoted = true
                hadContent = true
                continue
            }
            if ch == "\"" && !inSingle {
                inDouble.toggle()
                wasQuoted = true
                hadContent = true
                continue
            }
            if !inSingle && !inDouble && (ch == " " || ch == "\t") {
                if hadContent {
                    tokens.append(ShellWordToken(
                        value: current,
                        wasQuoted: wasQuoted,
                        containsUnquotedExpansion: hasExpansion
                    ))
                    current = ""
                    hadContent = false
                    wasQuoted = false
                    hasExpansion = false
                }
                continue
            }
            if !inSingle && (ch == "$" || ch == "`") {
                hasExpansion = true
            }
            current.append(ch)
            hadContent = true
        }
        if hadContent {
            tokens.append(ShellWordToken(
                value: current,
                wasQuoted: wasQuoted,
                containsUnquotedExpansion: hasExpansion
            ))
        }
        return tokens
    }

    // MARK: - Private Locked Helpers

    private func backspaceLocked() {
        guard !_state.currentLine.isEmpty else { return }
        _state.currentLine.removeLast()
        if _state.currentLine.isEmpty {
            _state.isDismissedForCurrentLine = false
        }
    }

    private func wordBackspaceLocked() {
        guard !_state.currentLine.isEmpty else { return }
        while let last = _state.currentLine.last, last.isWhitespace {
            _state.currentLine.removeLast()
        }
        while let last = _state.currentLine.last, !last.isWhitespace {
            _state.currentLine.removeLast()
        }
        if _state.currentLine.isEmpty {
            _state.isDismissedForCurrentLine = false
        }
    }

    private func clearForNewLineLocked() {
        _state.currentLine = ""
        _state.isDismissedForCurrentLine = false
        _state.isPasswordPrompt = false
    }

    private func navigationInterruptLocked() {
        _state.currentLine = ""
        _state.isDismissedForCurrentLine = true
    }

    private func isPrintableCharacter(_ ch: Character) -> Bool {
        guard let firstScalar = ch.unicodeScalars.first else { return false }
        return firstScalar.value >= 0x20 && firstScalar.value != 0x7F
    }

    private func detectLastAltScreenTransition(in chunk: String) -> Bool? {
        // Single linear pass over UTF-8 bytes matching:
        // Enter: ESC [ ? (1049 | 47 | 1047) h
        // Exit:  ESC [ ? (1049 | 47 | 1047) l
        // Last occurrence in the chunk wins.
        func scan(_ buf: UnsafeBufferPointer<UInt8>) -> Bool? {
            let count = buf.count
            guard count >= 6, let base = buf.baseAddress else { return nil }
            var result: Bool? = nil
            var i = 0
            while i + 5 < count {
                if base[i] == 0x1B && base[i + 1] == 0x5B && base[i + 2] == 0x3F {
                    // Check "47h" / "47l" (6 bytes total)
                    if base[i + 3] == 0x34 && base[i + 4] == 0x37 {
                        let tail = base[i + 5]
                        if tail == 0x68 { // 'h'
                            result = true
                            i += 6
                            continue
                        } else if tail == 0x6C { // 'l'
                            result = false
                            i += 6
                            continue
                        }
                    }
                    // Check "1049h"/"1049l" or "1047h"/"1047l" (8 bytes total)
                    if i + 7 < count
                        && base[i + 3] == 0x31
                        && base[i + 4] == 0x30
                        && base[i + 5] == 0x34
                        && (base[i + 6] == 0x39 || base[i + 6] == 0x37) {
                        let tail = base[i + 7]
                        if tail == 0x68 { // 'h'
                            result = true
                            i += 8
                            continue
                        } else if tail == 0x6C { // 'l'
                            result = false
                            i += 8
                            continue
                        }
                    }
                }
                i += 1
            }
            return result
        }

        if let found = chunk.utf8.withContiguousStorageIfAvailable(scan) {
            return found
        }
        return Array(chunk.utf8).withUnsafeBufferPointer(scan)
    }

    private func trailingUTF8Slice(of input: String, maxBytes: Int) -> Substring {
        let utf8 = input.utf8
        guard utf8.count > maxBytes else { return input[...] }
        var start = utf8.index(utf8.endIndex, offsetBy: -maxBytes)
        // Advance to next valid UTF-8 scalar boundary if we landed mid-character.
        while start < utf8.endIndex && (utf8[start] & 0xC0) == 0x80 {
            start = utf8.index(after: start)
        }
        return input[start..<input.endIndex]
    }

    private func extractLastTwoNonEmptyLines(from text: String) -> (lastLine: Substring, previousLine: Substring?)? {
        guard !text.isEmpty else { return nil }
        var lineEnd = text.endIndex
        var foundLines: [Substring] = []

        while lineEnd > text.startIndex && foundLines.count < 2 {
            // Find the start of the current line by scanning backwards for newline.
            var cursor = lineEnd
            while cursor > text.startIndex {
                let prev = text.index(before: cursor)
                let ch = text[prev]
                if ch == "\n" || ch == "\r" || ch == "\r\n" {
                    break
                }
                cursor = prev
            }

            // Trim leading/trailing spaces & tabs on this line.
            var trimStart = cursor
            while trimStart < lineEnd && (text[trimStart] == " " || text[trimStart] == "\t") {
                trimStart = text.index(after: trimStart)
            }
            var trimEnd = lineEnd
            while trimEnd > trimStart {
                let prev = text.index(before: trimEnd)
                if text[prev] == " " || text[prev] == "\t" {
                    trimEnd = prev
                } else {
                    break
                }
            }

            if trimStart < trimEnd {
                foundLines.append(text[trimStart..<trimEnd])
            }

            // Step past the newline separating the previous line.
            if cursor == text.startIndex {
                break
            }
            lineEnd = text.index(before: cursor)
        }

        guard let last = foundLines.first else { return nil }
        let prev = foundLines.count > 1 ? foundLines[1] : nil
        return (last, prev)
    }

    private func isPasswordPromptLine(_ loweredLine: String) -> Bool {
        let keywords = [
            "password:",
            "password for",
            "passphrase",
            "enter pin",
            "pin:",
            "verification code:",
            "one-time password",
            "otp:",
            "mfa code:",
            "passcode:",
            "secret key:"
        ]
        for keyword in keywords {
            if loweredLine.contains(keyword) {
                return true
            }
        }
        return false
    }

    private static let ps2PromptPrefixes: Set<String> = [
        "", "quote", "dquote", "bquote", "heredoc", "cmdsubst", "pipe",
        "braceparam", "subsh", "math", "function", "for", "while", "until",
        "if", "then", "elif", "else", "case", "select", ">", ".."
    ]

    private struct ParsedPromptPrefix {
        let workingDirectory: String?
    }

    private static func looksLikeASCIIPromptPrefix(
        _ prefix: Substring,
        glyph: Character,
        hadTrailingSpace: Bool,
        hasSpaceBeforeGlyph: Bool
    ) -> Bool {
        parseASCIIPromptPrefix(
            prefix,
            glyph: glyph,
            hadTrailingSpace: hadTrailingSpace,
            hasSpaceBeforeGlyph: hasSpaceBeforeGlyph
        ) != nil
    }

    private static func parseASCIIPromptPrefix(
        _ prefix: Substring,
        glyph: Character,
        hadTrailingSpace: Bool,
        hasSpaceBeforeGlyph: Bool
    ) -> ParsedPromptPrefix? {
        let trimmed = prefix.trimmingCharacters(in: .whitespaces)
        if trimmed.isEmpty {
            return ParsedPromptPrefix(workingDirectory: nil)
        }
        guard let beforeLast = trimmed.last else { return nil }

        // Reject numeric percentages before `%` (e.g. "50%", "50 %", "alice@example.com 50 %").
        if glyph == "%",
           let lastToken = trimmed.split(whereSeparator: { $0.isWhitespace }).last,
           isNumericPercentageToken(lastToken) {
            return nil
        }

        // 1. Box-drawing / line-art prompts (e.g. "└─$", "╰─$", "├─#", "┌──(ops@prod)-[~/srv/app]").
        if trimmed.hasPrefix("└")
            || trimmed.hasPrefix("╰")
            || trimmed.hasPrefix("┌")
            || trimmed.hasPrefix("├")
            || beforeLast == "─" {
            return ParsedPromptPrefix(workingDirectory: extractBracketedPathSuffix(from: trimmed))
        }

        // 2. Leading parenthesized env/status prefix: "(venv) ops@prod:~/app $", "(base) ~ %", "(venv)$".
        if trimmed.hasPrefix("("), let closeIdx = trimmed.firstIndex(of: ")") {
            let inner = trimmed[trimmed.index(after: trimmed.startIndex)..<closeIdx]
                .trimmingCharacters(in: .whitespaces)
            let rest = trimmed[trimmed.index(after: closeIdx)...]
                .trimmingCharacters(in: .whitespaces)
            if rest.isEmpty {
                guard !inner.isEmpty,
                      !inner.contains(where: \.isWhitespace),
                      isPromptIdentifier(inner[...]) else {
                    return nil
                }
                return ParsedPromptPrefix(workingDirectory: nil)
            }
            guard isValidLeadingPromptTagPrefix(inner) else { return nil }
            return parseASCIIPromptPrefix(
                rest[...],
                glyph: glyph,
                hadTrailingSpace: hadTrailingSpace,
                hasSpaceBeforeGlyph: hasSpaceBeforeGlyph
            )
        }

        // 3. Leading bracketed prompt: "[ops@prod /var/log/nginx]$", "[user@host dir]$", "[prod] $".
        if trimmed.hasPrefix("["), let closeIdx = trimmed.firstIndex(of: "]") {
            let inner = trimmed[trimmed.index(after: trimmed.startIndex)..<closeIdx]
                .trimmingCharacters(in: .whitespaces)
            let rest = trimmed[trimmed.index(after: closeIdx)...]
                .trimmingCharacters(in: .whitespaces)
            if rest.isEmpty || isStandaloneBranchMarker(rest) {
                return parseBracketedPromptBody(inner)
            }
            guard isValidLeadingPromptTagPrefix(inner) else { return nil }
            return parseASCIIPromptPrefix(
                rest[...],
                glyph: glyph,
                hadTrailingSpace: hadTrailingSpace,
                hasSpaceBeforeGlyph: hasSpaceBeforeGlyph
            )
        }

        // 4. Strip trailing branch/git/Starship-branch suffixes (" git:(...)", " (...)", " [...]", " on  ...").
        let stripped = stripTrailingASCIIPromptSuffix(from: trimmed)
        let base = stripped.base
        let hadBranchSuffix = stripped.hadBranchSuffix
        guard !base.isEmpty else { return nil }

        // 4b. PowerShell prompt prefix when glyph is `>` (e.g. "PS > ", "PS /Users/ops> ", "PS ~/app> ", "PS C:\Users\ops> ").
        if glyph == ">", base == "PS" || base.hasPrefix("PS ") {
            let psTail = base.dropFirst(2).trimmingCharacters(in: .whitespaces)
            if psTail.isEmpty {
                return ParsedPromptPrefix(workingDirectory: nil)
            }
            if let cwd = validateStrictASCIIPromptPath(psTail) {
                return ParsedPromptPrefix(workingDirectory: cwd)
            }
            if psTail.count >= 3 {
                let chars = Array(psTail)
                if chars[0].isASCII && chars[0].isLetter && chars[1] == ":" && (chars[2] == "\\" || chars[2] == "/") {
                    return ParsedPromptPrefix(workingDirectory: nil)
                }
            }
            return nil
        }

        // 5. user@host[:path] or user@host <path>
        if let firstSpace = base.firstIndex(where: \.isWhitespace) {
            let firstToken = base[..<firstSpace]
            if firstToken.contains("@") {
                let afterFirst = String(base[firstSpace...]).trimmingCharacters(in: .whitespaces)
                return parseUserAtHostPrompt(
                    firstToken: firstToken,
                    trailingText: afterFirst,
                    allowSingleDirToken: false
                )
            }
        } else if base.contains("@") {
            return parseUserAtHostPrompt(
                firstToken: base[...],
                trailingText: "",
                allowSingleDirToken: false
            )
        }

        // 6. Strict path-only prompt (~, ~/..., /...).
        if base == "~" || base.hasPrefix("~/") || base.hasPrefix("/") {
            guard let cwd = validateStrictASCIIPromptPath(base) else { return nil }
            return ParsedPromptPrefix(workingDirectory: cwd)
        }

        // 7. host:path (e.g. "host:~ $ ", "host:/var/log $ ") — reject URLs like "https://..." and prose like "Price:".
        if !base.contains(where: \.isWhitespace), let colonIdx = base.firstIndex(of: ":") {
            let host = base[..<colonIdx]
            let afterColon = base[base.index(after: colonIdx)...]
            if isValidPromptHost(host),
               !afterColon.hasPrefix("//"),
               let cwd = validateStrictASCIIPromptPath(String(afterColon)) {
                return ParsedPromptPrefix(workingDirectory: cwd)
            }
            return nil
        }

        // 8. Single identifier prompt (e.g. "bash-3.2$ ", "sh-5.1# ", "macbook% ", "repo (main)$ ").
        if !base.contains(where: \.isWhitespace), isPromptIdentifier(base[...]) {
            if hadBranchSuffix || (!hasSpaceBeforeGlyph && hadTrailingSpace) {
                return ParsedPromptPrefix(workingDirectory: nil)
            }
        }

        return nil
    }

    private static let nonPromptTagKeywords: Set<String> = [
        "info", "warn", "warning", "error", "err", "debug", "trace",
        "fatal", "critical", "crit", "alert", "emerg", "notice",
        "log", "note", "audit", "ok", "fail", "failed", "status"
    ]

    private static func isValidLeadingPromptTagPrefix(_ inner: String) -> Bool {
        guard !inner.isEmpty, !inner.contains(where: \.isWhitespace) else {
            return false
        }
        return !nonPromptTagKeywords.contains(inner.lowercased())
    }

    private static func isNumericPercentageToken(_ token: Substring) -> Bool {
        guard !token.isEmpty else { return false }
        var hasDigit = false
        for ch in token {
            if ch.isASCII && ch.isNumber {
                hasDigit = true
            } else if ch != "." && ch != "," && ch != "-" && ch != "+" {
                return false
            }
        }
        return hasDigit
    }

    private static func isValidPromptUsername(_ s: Substring) -> Bool {
        guard !s.isEmpty else { return false }
        return s.allSatisfy { $0.isLetter || $0.isNumber || $0 == "_" || $0 == "-" || $0 == "." }
    }

    private static func isValidPromptHost(_ s: Substring) -> Bool {
        guard !s.isEmpty else { return false }
        return s.allSatisfy { $0.isLetter || $0.isNumber || $0 == "_" || $0 == "-" || $0 == "." }
    }

    private static func isPromptIdentifier(_ s: Substring) -> Bool {
        guard !s.isEmpty, s.contains(where: \.isLetter) else { return false }
        return s.allSatisfy { $0.isLetter || $0.isNumber || $0 == "_" || $0 == "-" || $0 == "." }
    }

    private static func parseUserAtHostPrompt(
        firstToken: Substring,
        trailingText: String,
        allowSingleDirToken: Bool
    ) -> ParsedPromptPrefix? {
        guard let atIdx = firstToken.firstIndex(of: "@") else { return nil }
        let user = firstToken[..<atIdx]
        let afterAt = firstToken[firstToken.index(after: atIdx)...]
        guard isValidPromptUsername(user), !afterAt.isEmpty else { return nil }

        if let colonIdx = afterAt.firstIndex(of: ":") {
            let host = afterAt[..<colonIdx]
            let attached = String(afterAt[afterAt.index(after: colonIdx)...])
            guard isValidPromptHost(host), !attached.hasPrefix("//") else { return nil }
            if attached.hasSuffix("/") && !trailingText.isEmpty {
                return nil
            }
            let fullTail = [attached, trailingText]
                .filter { !$0.isEmpty }
                .joined(separator: " ")
                .trimmingCharacters(in: .whitespaces)
            if fullTail.isEmpty {
                return ParsedPromptPrefix(workingDirectory: nil)
            }
            guard let cwd = validateStrictASCIIPromptPath(fullTail) else { return nil }
            return ParsedPromptPrefix(workingDirectory: cwd)
        }

        guard isValidPromptHost(afterAt) else { return nil }
        if trailingText.isEmpty {
            return ParsedPromptPrefix(workingDirectory: nil)
        }
        if trailingText == "~" || trailingText.hasPrefix("~/") || trailingText.hasPrefix("/") {
            guard let cwd = validateStrictASCIIPromptPath(trailingText) else { return nil }
            return ParsedPromptPrefix(workingDirectory: cwd)
        }
        if allowSingleDirToken,
           !trailingText.contains(where: \.isWhitespace),
           !isNumericPercentageToken(trailingText[...]) {
            return ParsedPromptPrefix(workingDirectory: nil)
        }
        return nil
    }

    private static func parseBracketedPromptBody(_ inner: String) -> ParsedPromptPrefix? {
        guard !inner.isEmpty else { return nil }
        var body = inner.trimmingCharacters(in: .whitespaces)
        if body.hasSuffix(")"), let openIdx = body.range(of: " (", options: .backwards) {
            let prefix = String(body[..<openIdx.lowerBound]).trimmingCharacters(in: .whitespaces)
            if !prefix.isEmpty {
                body = prefix
            }
        }
        if let firstSpace = body.firstIndex(where: \.isWhitespace) {
            let firstToken = body[..<firstSpace]
            let afterFirst = String(body[firstSpace...]).trimmingCharacters(in: .whitespaces)
            if firstToken.contains("@") {
                return parseUserAtHostPrompt(
                    firstToken: firstToken,
                    trailingText: afterFirst,
                    allowSingleDirToken: true
                )
            }
            if body.hasPrefix("~") || body.hasPrefix("/") {
                return validateStrictASCIIPromptPath(body).map { ParsedPromptPrefix(workingDirectory: $0) }
            }
            return nil
        }

        if body.contains("@") {
            return parseUserAtHostPrompt(
                firstToken: body[...],
                trailingText: "",
                allowSingleDirToken: true
            )
        }
        if body == "~" || body.hasPrefix("~/") || body.hasPrefix("/") {
            return validateStrictASCIIPromptPath(body).map { ParsedPromptPrefix(workingDirectory: $0) }
        }
        if isPromptIdentifier(body[...]) {
            return ParsedPromptPrefix(workingDirectory: nil)
        }
        return nil
    }

    private static func validateStrictASCIIPromptPath(_ candidate: String) -> String? {
        guard candidate == "~" || candidate.hasPrefix("~/") || candidate.hasPrefix("/") else {
            return nil
        }
        guard let normalized = normalizePathString(candidate) else { return nil }
        if !normalized.contains(where: \.isWhitespace) {
            return normalized
        }

        let body: Substring
        if normalized.hasPrefix("~/") {
            body = normalized.dropFirst(2)
        } else if normalized.hasPrefix("/") {
            body = normalized.dropFirst(1)
        } else {
            return nil
        }

        for component in body.split(separator: "/") where component.contains(where: \.isWhitespace) {
            let words = component.split(whereSeparator: \.isWhitespace)
            guard !words.isEmpty, words.count <= 3 else { return nil }
            guard let lastWord = words.last, !isNumericPercentageToken(lastWord) else { return nil }
            for word in words {
                if let dotIdx = word.lastIndex(of: ".") {
                    let ext = word[word.index(after: dotIdx)...]
                    if (2...5).contains(ext.count) && ext.allSatisfy({ $0.isASCII && $0.isLetter }) {
                        return nil
                    }
                }
                guard word.contains(where: \.isUppercase) else { return nil }
            }
        }
        return normalized
    }

    private static func isStandaloneBranchMarker(_ rest: String) -> Bool {
        let trimmed = rest.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return false }
        if trimmed.hasPrefix("(") && trimmed.hasSuffix(")") {
            let inner = trimmed.dropFirst().dropLast()
            return !inner.isEmpty && !inner.contains("(") && !inner.contains(")")
        }
        if trimmed.hasPrefix("git:(") && trimmed.hasSuffix(")") {
            let inner = trimmed.dropFirst(5).dropLast()
            return !inner.isEmpty && !inner.contains("(") && !inner.contains(")")
        }
        return false
    }

    private static func stripTrailingASCIIPromptSuffix(from line: String) -> (base: String, hadBranchSuffix: Bool) {
        var current = line.trimmingCharacters(in: .whitespaces)
        var hadBranchSuffix = false

        for _ in 0..<2 {
            var strippedThisPass = false
            if let range = current.range(of: " on  ", options: .backwards) {
                let prefix = String(current[..<range.lowerBound]).trimmingCharacters(in: .whitespaces)
                if !prefix.isEmpty {
                    current = prefix
                    hadBranchSuffix = true
                    strippedThisPass = true
                    continue
                }
            }
            for marker in [" git:(", " ("] {
                if current.hasSuffix(")"), let range = current.range(of: marker, options: .backwards) {
                    let prefix = String(current[..<range.lowerBound]).trimmingCharacters(in: .whitespaces)
                    if !prefix.isEmpty {
                        current = prefix
                        hadBranchSuffix = true
                        strippedThisPass = true
                        break
                    }
                }
            }
            if strippedThisPass { continue }
            if current.hasSuffix("]"), let openRange = current.range(of: " [", options: .backwards) {
                let inner = String(current[openRange.upperBound..<current.index(before: current.endIndex)])
                    .trimmingCharacters(in: .whitespaces)
                if !inner.isEmpty && !inner.contains(" ") && validatePromptPathCandidate(inner) == nil {
                    let prefix = String(current[..<openRange.lowerBound]).trimmingCharacters(in: .whitespaces)
                    if !prefix.isEmpty {
                        current = prefix
                        hadBranchSuffix = true
                        strippedThisPass = true
                    }
                }
            }
            if !strippedThisPass { break }
        }

        return (current, hadBranchSuffix)
    }

    private static func stripRightPrompt(from line: Substring) -> Substring {
        let dedicatedGlyphs: Set<Character> = ["❯", "➜", "λ", "»", "▶"]
        let asciiPromptChars: Set<Character> = ["$", "#", "%"]
        var idx = line.startIndex
        while idx < line.endIndex {
            let ch = line[idx]
            let isDedicated = dedicatedGlyphs.contains(ch)
            let isAscii = asciiPromptChars.contains(ch)
            if isDedicated || isAscii {
                let afterGlyph = line.index(after: idx)
                var spaceCount = 0
                var cursor = afterGlyph
                while cursor < line.endIndex && (line[cursor] == " " || line[cursor] == "\t") {
                    spaceCount += 1
                    cursor = line.index(after: cursor)
                }
                if spaceCount >= 2 && cursor < line.endIndex {
                    let tailTrimmed = line[cursor...].trimmingCharacters(in: .whitespaces)
                    if !tailTrimmed.isEmpty {
                        let beforeGlyph = line[..<idx]
                        let prefixTrimmed = beforeGlyph.trimmingCharacters(in: .whitespaces)
                        let shouldStrip: Bool
                        if isDedicated {
                            shouldStrip = true
                        } else if prefixTrimmed.isEmpty {
                            shouldStrip = spaceCount >= 4
                        } else {
                            let hasSpaceBefore = beforeGlyph.last?.isWhitespace == true
                            shouldStrip = looksLikeASCIIPromptPrefix(
                                prefixTrimmed[...],
                                glyph: ch,
                                hadTrailingSpace: true,
                                hasSpaceBeforeGlyph: hasSpaceBefore
                            )
                        }
                        if shouldStrip {
                            // Keep one trailing space after the glyph so trailing-space context is preserved.
                            let oneSpaceEnd = line.index(after: afterGlyph)
                            return line[..<oneSpaceEnd]
                        }
                    }
                }
            }
            idx = line.index(after: idx)
        }
        return line
    }

    private func looksLikeNormalShellPrompt(_ cleanedChunk: String) -> Bool {
        var end = cleanedChunk.endIndex
        while end > cleanedChunk.startIndex {
            let prev = cleanedChunk.index(before: end)
            let ch = cleanedChunk[prev]
            if ch == "\n" || ch == "\r" || ch == "\r\n" {
                end = prev
            } else {
                break
            }
        }
        let body = cleanedChunk[cleanedChunk.startIndex..<end]
        var lineStart = body.endIndex
        while lineStart > body.startIndex {
            let prev = body.index(before: lineStart)
            let ch = body[prev]
            if ch == "\n" || ch == "\r" || ch == "\r\n" {
                break
            }
            lineStart = prev
        }
        let rawLastLine = body[lineStart..<body.endIndex]
        let effectiveLine = Self.stripRightPrompt(from: rawLastLine)
        let hadTrailingSpace = effectiveLine.last == " " || effectiveLine.last == "\t"
        let trimmed = effectiveLine.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return false }

        // Reject Python REPL and shell PS2 continuation prompts.
        if trimmed == ">>>" || trimmed == "..." || trimmed == ">" {
            return false
        }
        guard let last = trimmed.last else { return false }

        let dedicatedGlyphs: Set<Character> = ["❯", "➜", "λ", "»", "▶"]
        if dedicatedGlyphs.contains(last) {
            if trimmed.count == 1 { return true }
            let beforeLast = trimmed[trimmed.index(before: trimmed.index(before: trimmed.endIndex))]
            return beforeLast.isWhitespace || "])─~/:-".contains(beforeLast)
        }

        let asciiPromptChars: Set<Character> = ["$", "#", "%", ">"]
        if asciiPromptChars.contains(last) {
            if last == ">" {
                // Reject XML/HTML tags and PS2 continuations ("dquote> ", "heredoc> ", etc.).
                if trimmed.hasPrefix("<") { return false }
                let beforeGt = trimmed.dropLast().trimmingCharacters(in: .whitespaces)
                let words = beforeGt.split(whereSeparator: { $0.isWhitespace })
                if !words.isEmpty && words.allSatisfy({ Self.ps2PromptPrefixes.contains(String($0).lowercased()) }) {
                    return false
                }
            }
            if trimmed.count == 1 { return true }
            let beforeGlyphIdx = trimmed.index(before: trimmed.endIndex)
            let beforeLast = trimmed[trimmed.index(before: beforeGlyphIdx)]
            if beforeLast == last { return false }
            return Self.looksLikeASCIIPromptPrefix(
                trimmed[..<beforeGlyphIdx],
                glyph: last,
                hadTrailingSpace: hadTrailingSpace,
                hasSpaceBeforeGlyph: beforeLast.isWhitespace
            )
        }

        return false
    }

    private func extractOSCTransitions(in chunk: String) -> (osc7Directory: String?, osc133PromptObserved: Bool) {
        let scalars = chunk.unicodeScalars
        var i = scalars.startIndex
        var lastOSC7: String?
        var osc133PromptObserved = false

        while i < scalars.endIndex {
            if scalars[i].value == 0x1B {
                let next = scalars.index(after: i)
                if next < scalars.endIndex && scalars[next] == "]" {
                    var j = scalars.index(after: next)
                    let payloadStart = j
                    var payloadEnd: String.UnicodeScalarView.Index?
                    while j < scalars.endIndex {
                        let v = scalars[j].value
                        if v == 0x0A || v == 0x0D {
                            break
                        }
                        if v == 0x07 {
                            payloadEnd = j
                            j = scalars.index(after: j)
                            break
                        }
                        if v == 0x1B {
                            let afterEsc = scalars.index(after: j)
                            if afterEsc < scalars.endIndex && scalars[afterEsc] == "\\" {
                                payloadEnd = j
                                j = scalars.index(after: afterEsc)
                                break
                            }
                        }
                        j = scalars.index(after: j)
                    }
                    if let payloadEnd {
                        let payload = String(scalars[payloadStart..<payloadEnd])
                        if payload.hasPrefix("7;") {
                            let rawDir = String(payload.dropFirst(2))
                            if let normalized = Self.normalizeWorkingDirectoryInput(rawDir) {
                                lastOSC7 = normalized
                            }
                        } else if payload.hasPrefix("133;") {
                            let body = payload.dropFirst(4)
                            let parts = body.split(separator: ";", omittingEmptySubsequences: false)
                            if let action = parts.first.map(String.init),
                               action == "A" || action == "B" || action == "N" || action == "P" {
                                let hasContinuationFlag = parts.dropFirst().contains { part in
                                    part == "k=c" || part == "k=r" || part.contains(":k=c") || part.contains(":k=r")
                                }
                                if !hasContinuationFlag {
                                    osc133PromptObserved = true
                                }
                            }
                        }
                        i = j
                        continue
                    }
                }
            }
            i = scalars.index(after: i)
        }

        return (lastOSC7, osc133PromptObserved)
    }

    private func stripANSISequences(_ input: Substring) -> String {
        var result = ""
        result.reserveCapacity(input.utf8.count)
        let scalars = input.unicodeScalars
        var i = scalars.startIndex

        while i < scalars.endIndex {
            let s = scalars[i]
            if s.value == 0x1B {
                let next = scalars.index(after: i)
                if next == scalars.endIndex {
                    // Trailing incomplete bare ESC at end of chunk: drop it cleanly.
                    i = next
                    continue
                }
                let introducer = scalars[next]
                if introducer.value == 0x1B {
                    // Doubled ESC before an escape sequence: skip the leading bare ESC.
                    i = next
                    continue
                }
                if introducer.value == 0x0A || introducer.value == 0x0D {
                    // Incomplete bare ESC before CR/LF: drop the lone ESC and preserve the line break.
                    i = next
                    continue
                }
                if introducer == "[" {
                    // CSI sequence: ESC [ ... final byte 0x40-0x7E; stop before CR/LF if unterminated.
                    var j = scalars.index(after: next)
                    while j < scalars.endIndex {
                        let v = scalars[j].value
                        if v == 0x0A || v == 0x0D {
                            break
                        }
                        j = scalars.index(after: j)
                        if v >= 0x40 && v <= 0x7E {
                            break
                        }
                    }
                    i = j
                    continue
                } else if introducer == "]" || introducer == "P" || introducer == "_" || introducer == "^" || introducer == "X" {
                    // OSC (]), DCS (P), APC (_), PM (^), SOS (X): terminated by BEL (0x07) or ST (ESC \);
                    // stop before CR/LF if unterminated.
                    var j = scalars.index(after: next)
                    while j < scalars.endIndex {
                        let v = scalars[j].value
                        if v == 0x0A || v == 0x0D {
                            break
                        }
                        if v == 0x07 {
                            j = scalars.index(after: j)
                            break
                        }
                        if v == 0x1B {
                            let afterEsc = scalars.index(after: j)
                            if afterEsc < scalars.endIndex && scalars[afterEsc] == "\\" {
                                j = scalars.index(after: afterEsc)
                                break
                            }
                        }
                        j = scalars.index(after: j)
                    }
                    i = j
                    continue
                } else if introducer.value >= 0x20 && introducer.value <= 0x2F {
                    // ECMA-48 nF escape sequence (e.g. ESC ( B from `tput sgr0`):
                    // zero or more intermediate bytes 0x20-0x2F followed by final byte 0x30-0x7E.
                    var j = scalars.index(after: next)
                    while j < scalars.endIndex {
                        let v = scalars[j].value
                        if v == 0x0A || v == 0x0D {
                            break
                        }
                        j = scalars.index(after: j)
                        if v >= 0x30 && v <= 0x7E {
                            break
                        }
                    }
                    i = j
                    continue
                } else if introducer.value >= 0x30 && introducer.value <= 0x7E {
                    // 2-byte ESC sequence (e.g. ESC = / ESC > from `tput smkx`/`rmkx`, ESC 7/8, ESC M).
                    i = scalars.index(after: next)
                    continue
                }
            }
            result.unicodeScalars.append(s)
            i = scalars.index(after: i)
        }
        return result
    }
}
