import Foundation

public struct TerminalInputState: Hashable, Sendable {
    public var currentLine: String
    public var isAlternateScreen: Bool
    public var isPasswordPrompt: Bool
    public var isDismissedForCurrentLine: Bool
    public var hasObservedShellPrompt: Bool
    public var currentWorkingDirectory: String?
    public var minQueryLength: Int

    public init(
        currentLine: String = "",
        isAlternateScreen: Bool = false,
        isPasswordPrompt: Bool = false,
        isDismissedForCurrentLine: Bool = false,
        hasObservedShellPrompt: Bool = false,
        currentWorkingDirectory: String? = nil,
        minQueryLength: Int = 2
    ) {
        self.currentLine = currentLine
        self.isAlternateScreen = isAlternateScreen
        self.isPasswordPrompt = isPasswordPrompt
        self.isDismissedForCurrentLine = isDismissedForCurrentLine
        self.hasObservedShellPrompt = hasObservedShellPrompt
        self.currentWorkingDirectory = currentWorkingDirectory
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
        let hasEscape = outputChunk.utf8.contains(0x1B)
        if hasEscape {
            altScreenTransition = detectLastAltScreenTransition(in: outputChunk)
        } else {
            altScreenTransition = nil
        }

        // Only inspect the trailing <= 1024 UTF-8 bytes for prompt detection.
        let tailSlice = trailingUTF8Slice(of: outputChunk, maxBytes: 1024)
        let cleanedTail: String
        if hasEscape && tailSlice.utf8.contains(0x1B) {
            cleanedTail = stripANSISequences(tailSlice)
        } else {
            cleanedTail = String(tailSlice)
        }

        let lastNonEmptyLine = extractLastNonEmptyLine(from: cleanedTail)
        let isPasswordPrompt: Bool
        let isNormalShellPrompt: Bool
        let promptWorkingDirectory: String?
        if let lastLine = lastNonEmptyLine {
            isPasswordPrompt = isPasswordPromptLine(lastLine.lowercased())
            isNormalShellPrompt = isPasswordPrompt ? false : looksLikeNormalShellPrompt(cleanedTail)
            promptWorkingDirectory = isNormalShellPrompt ? Self.extractWorkingDirectoryFromPrompt(String(lastLine)) : nil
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

        guard lastNonEmptyLine != nil else { return }

        if isPasswordPrompt {
            _state.isPasswordPrompt = true
            _state.currentLine = ""
            _state.isDismissedForCurrentLine = false
        } else if isNormalShellPrompt {
            _state.hasObservedShellPrompt = true
            if _state.isPasswordPrompt {
                _state.isPasswordPrompt = false
            }
            if let promptWorkingDirectory {
                _state.currentWorkingDirectory = promptWorkingDirectory
            }
        }
    }

    public func updateWorkingDirectory(_ directory: String?) {
        let normalized = directory.flatMap { Self.normalizeWorkingDirectoryInput($0) }
        lock.lock()
        defer { lock.unlock() }
        if let normalized {
            _state.currentWorkingDirectory = normalized
        }
    }

    public func buildReplacementPayload(for command: String, execute: Bool) -> String {
        lock.lock()
        let deleteCount = _state.currentLine.count
        lock.unlock()

        let backspaces = deleteCount > 0 ? String(repeating: "\u{7f}", count: deleteCount) : ""
        return backspaces + command + (execute ? "\r" : "")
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
        for segment in segments {
            guard let target = Self.extractCDTarget(from: segment) else { continue }
            if target == "-" {
                // Unknown OLDPWD; wait for next shell prompt / OSC 7.
                continue
            }
            if let resolved = Self.resolvePath(target, relativeTo: cwd) {
                if resolved != _state.currentWorkingDirectory {
                    _state.currentWorkingDirectory = resolved
                    dirChanged = true
                }
                cwd = resolved
            }
        }
        return (dirChanged, mayMutate)
    }

    public func clearObservedShellPrompt() {
        lock.lock()
        defer { lock.unlock() }
        _state.hasObservedShellPrompt = false
    }

    public func reset() {
        lock.lock()
        defer { lock.unlock() }
        let minLen = _state.minQueryLength
        let cwd = _state.currentWorkingDirectory
        _state = TerminalInputState(currentWorkingDirectory: cwd, minQueryLength: minLen)
    }

    public func resetAll() {
        lock.lock()
        defer { lock.unlock() }
        let minLen = _state.minQueryLength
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
        var line = promptLine.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !line.isEmpty else { return nil }

        let promptChars: Set<Character> = ["$", "#", "%", "❯", "➜", ">"]
        if let last = line.last, promptChars.contains(last) {
            line.removeLast()
            line = line.trimmingCharacters(in: .whitespaces)
        } else {
            return nil
        }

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

    public static func resolvePath(_ path: String, relativeTo baseDirectory: String) -> String? {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty || trimmed == "~" {
            return "~"
        }
        if trimmed.hasPrefix("~/") {
            return normalizePathString(trimmed)
        }
        if trimmed.hasPrefix("/") {
            return normalizePathString(trimmed)
        }

        let base = normalizePathString(baseDirectory) ?? "~"
        let joined: String
        if base == "/" {
            joined = "/\(trimmed)"
        } else {
            joined = "\(base)/\(trimmed)"
        }
        return normalizePathString(joined)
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

    private static func splitShellSegments(_ command: String) -> [String] {
        var segments: [String] = []
        var current = ""
        var inSingleQuote = false
        var inDoubleQuote = false
        var escaped = false
        let chars = Array(command)
        var i = 0
        while i < chars.count {
            let ch = chars[i]
            if escaped {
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
                if ch == ";" {
                    segments.append(current)
                    current = ""
                    i += 1
                    continue
                }
                if (ch == "&" || ch == "|"), i + 1 < chars.count, chars[i + 1] == ch {
                    segments.append(current)
                    current = ""
                    i += 2
                    continue
                }
            }
            current.append(ch)
            i += 1
        }
        if !current.isEmpty {
            segments.append(current)
        }
        return segments
    }

    private static func extractCDTarget(from segment: String) -> String? {
        let trimmed = segment.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed == "cd" || trimmed.hasPrefix("cd ") || trimmed.hasPrefix("cd\t") else {
            return nil
        }
        var arg = String(trimmed.dropFirst(2)).trimmingCharacters(in: .whitespaces)
        if arg.isEmpty {
            return "~"
        }
        if arg.hasPrefix("-- ") {
            arg = String(arg.dropFirst(3)).trimmingCharacters(in: .whitespaces)
        }
        if (arg.hasPrefix("\"") && arg.hasSuffix("\"") && arg.count >= 2)
            || (arg.hasPrefix("'") && arg.hasSuffix("'") && arg.count >= 2) {
            arg = String(arg.dropFirst().dropLast())
        } else {
            arg = arg.replacingOccurrences(of: "\\ ", with: " ")
        }
        return arg.isEmpty ? "~" : arg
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

    private func extractLastNonEmptyLine(from text: String) -> Substring? {
        guard !text.isEmpty else { return nil }
        var lineEnd = text.endIndex

        while lineEnd > text.startIndex {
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
                return text[trimStart..<trimEnd]
            }

            // Step past the newline separating the previous line.
            if cursor == text.startIndex {
                break
            }
            lineEnd = text.index(before: cursor)
        }

        return nil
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
        let trimmedEnd = cleanedChunk[cleanedChunk.startIndex..<end]
        let promptSuffixes = ["$ ", "# ", "% ", "❯ ", "➜ ", "> "]
        return promptSuffixes.contains(where: { trimmedEnd.hasSuffix($0) })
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
                if next < scalars.endIndex {
                    let introducer = scalars[next]
                    if introducer == "[" {
                        // CSI sequence: ESC [ ... final byte 0x40-0x7E
                        var j = scalars.index(after: next)
                        while j < scalars.endIndex {
                            let v = scalars[j].value
                            j = scalars.index(after: j)
                            if v >= 0x40 && v <= 0x7E {
                                break
                            }
                        }
                        i = j
                        continue
                    } else if introducer == "]" {
                        // OSC sequence: ESC ] ... BEL (0x07) or ESC \
                        var j = scalars.index(after: next)
                        while j < scalars.endIndex {
                            if scalars[j].value == 0x07 {
                                j = scalars.index(after: j)
                                break
                            }
                            if scalars[j].value == 0x1B {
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
                    }
                }
            }
            result.unicodeScalars.append(s)
            i = scalars.index(after: i)
        }
        return result
    }
}
