import Foundation
import CoreGraphics
import SwiftUI
import TermFlowCore

public enum TerminalKeyEvent: Equatable, Sendable {
    case upArrow
    case downArrow
    case returnKey
    case tab
    case escape
    case backspace
    case wordBackspace
    case ctrlU
    case ctrlC
    case navigationInterrupt
    case printable(String)
}

public struct PendingSnippetVariables: Equatable, Sendable {
    public let snippet: Snippet
    public let variables: [SnippetVariable]
    public var values: [String: String]
    public let shouldExecute: Bool
    public let replaceTypedPrefix: Bool

    public init(
        snippet: Snippet,
        variables: [SnippetVariable],
        shouldExecute: Bool,
        replaceTypedPrefix: Bool = true
    ) {
        self.snippet = snippet
        self.variables = variables
        var defaults: [String: String] = [:]
        for variable in variables {
            defaults[variable.name] = variable.defaultValue ?? ""
        }
        self.values = defaults
        self.shouldExecute = shouldExecute
        self.replaceTypedPrefix = replaceTypedPrefix
    }

    public var expandedCommand: String {
        SnippetMatcher.expandVariables(in: snippet.command, values: values)
    }
}

@MainActor
public final class InlineSnippetOverlayState: ObservableObject {
    private var _completions: [TerminalCompletionItem] = []
    private var _matches: [SnippetMatch] = []
    private var _selectedMatchIndex: Int = 0
    private var _hasExplicitSelection: Bool = false
    private var _isPopoverVisible: Bool = false
    private var _cursorAnchorPoint: CGPoint = CGPoint(x: 32, y: 42)
    private var _cursorCellHeight: CGFloat = 18

    public var completions: [TerminalCompletionItem] {
        get { _completions }
        set {
            objectWillChange.send()
            _completions = newValue
        }
    }

    public var matches: [SnippetMatch] {
        get { _matches }
        set {
            objectWillChange.send()
            _matches = newValue
        }
    }

    public var selectedMatchIndex: Int {
        get { _selectedMatchIndex }
        set {
            objectWillChange.send()
            _selectedMatchIndex = newValue
        }
    }

    public var hasExplicitSelection: Bool {
        get { _hasExplicitSelection }
        set {
            objectWillChange.send()
            _hasExplicitSelection = newValue
        }
    }

    public var isPopoverVisible: Bool {
        get { _isPopoverVisible }
        set {
            objectWillChange.send()
            _isPopoverVisible = newValue
        }
    }

    public var cursorAnchorPoint: CGPoint {
        get { _cursorAnchorPoint }
        set {
            objectWillChange.send()
            _cursorAnchorPoint = newValue
        }
    }

    public var cursorCellHeight: CGFloat {
        get { _cursorCellHeight }
        set {
            objectWillChange.send()
            _cursorCellHeight = newValue
        }
    }

    public init() {}

    /// Atomically updates popover display state with a single SwiftUI invalidation.
    public func applyBatch(
        completions: [TerminalCompletionItem],
        matches: [SnippetMatch],
        selectedMatchIndex: Int,
        hasExplicitSelection: Bool,
        isPopoverVisible: Bool
    ) {
        if _completions == completions,
           _matches == matches,
           _selectedMatchIndex == selectedMatchIndex,
           _hasExplicitSelection == hasExplicitSelection,
           _isPopoverVisible == isPopoverVisible {
            return
        }
        objectWillChange.send()
        _completions = completions
        _matches = matches
        _selectedMatchIndex = selectedMatchIndex
        _hasExplicitSelection = hasExplicitSelection
        _isPopoverVisible = isPopoverVisible
    }

    /// Atomically updates selection index + explicit selection flag in a single invalidation.
    public func applySelection(index: Int, explicit: Bool) {
        if _selectedMatchIndex == index && _hasExplicitSelection == explicit {
            return
        }
        objectWillChange.send()
        _selectedMatchIndex = index
        _hasExplicitSelection = explicit
    }

    /// Atomically updates cursor anchor + cell height in a single invalidation.
    public func applyAnchor(point: CGPoint, cellHeight: CGFloat) {
        let pointChanged = abs(_cursorAnchorPoint.x - point.x) > 0.5 || abs(_cursorAnchorPoint.y - point.y) > 0.5
        let heightChanged = abs(_cursorCellHeight - cellHeight) > 0.5
        guard pointChanged || heightChanged else { return }
        objectWillChange.send()
        _cursorAnchorPoint = point
        _cursorCellHeight = cellHeight
    }

    /// Atomically hides and clears the popover in a single invalidation.
    public func hideBatch() {
        guard _isPopoverVisible || !_completions.isEmpty || !_matches.isEmpty || _hasExplicitSelection || _selectedMatchIndex != 0 else {
            return
        }
        objectWillChange.send()
        _isPopoverVisible = false
        _completions = []
        _matches = []
        _hasExplicitSelection = false
        _selectedMatchIndex = 0
    }
}

@MainActor
public final class TerminalPaneController: ObservableObject, Identifiable {
    public let id: UUID
    public let hostId: UUID?
    public let host: TermFlowCore.Host?
    public let resolvedConfig: SSHResolvedConfig?

    private struct PendingCommandInjection {
        let command: String
        let snippetId: UUID
        let execute: Bool
        let replaceTypedPrefix: Bool
    }

    private var pendingInjection: PendingCommandInjection?

    public var hasPendingInjection: Bool {
        pendingInjection != nil
    }

    public func clearPendingInjection() {
        pendingInjection = nil
    }

    private var isSessionClosed: Bool {
        switch sessionStatus {
        case .disconnected, .failed:
            return true
        case .connecting, .connected:
            return false
        }
    }

    @Published public var title: String
    @Published public var sessionStatus: TerminalSessionStatus = .connecting
    @Published public var hostKeyMismatch: SSHHostKeyMismatch?
    @Published public var hostKeyMismatchErrorText: String?
    @Published public var isHostKeyMismatchPromptPresented: Bool = false
    @Published public var pendingVariablePrompt: PendingSnippetVariables?
    @Published public var isSearchBarVisible: Bool = false
    @Published public var searchQuery: String = ""
    @Published public var searchMatchFound: Bool?

    public let overlayState = InlineSnippetOverlayState()

    public var completions: [TerminalCompletionItem] {
        get { overlayState.completions }
        set { overlayState.completions = newValue }
    }

    public var matches: [SnippetMatch] {
        get { overlayState.matches }
        set { overlayState.matches = newValue }
    }

    public var selectedMatchIndex: Int {
        get { overlayState.selectedMatchIndex }
        set { overlayState.selectedMatchIndex = newValue }
    }

    public var hasExplicitSelection: Bool {
        get { overlayState.hasExplicitSelection }
        set { overlayState.hasExplicitSelection = newValue }
    }

    public var isPopoverVisible: Bool {
        get { overlayState.isPopoverVisible }
        set { overlayState.isPopoverVisible = newValue }
    }

    public var cursorAnchorPoint: CGPoint {
        get { overlayState.cursorAnchorPoint }
        set { overlayState.cursorAnchorPoint = newValue }
    }

    public var cursorCellHeight: CGFloat {
        get { overlayState.cursorCellHeight }
        set { overlayState.cursorCellHeight = newValue }
    }

    public let tracker: TerminalInputTracker
    public let matcher: SnippetMatcher
    public let completionEngine: TerminalCompletionEngine
    public let directoryCache: TerminalDirectoryCompletionCache

    public var isRemoteSession: Bool {
        hostId != nil || host != nil || resolvedConfig != nil
    }

    public var fallbackHostIdentifier: String? {
        if let target = host ?? resolvedConfig?.host {
            let formatted = SSHHostKeyMismatch.formatHostIdentifier(
                hostname: target.hostname,
                port: target.port
            )
            return formatted.isEmpty ? nil : formatted
        }
        return nil
    }

    public var hasActiveRemoteCompletionTasks: Bool {
        isRemoteSession && directoryCache.hasActiveTasks
    }

    public var lastLaunchSpec: SSHLaunchSpec?
    public var demoInitialQuery: String?

    /// Retained reference to the underlying AppKit `TermFlowSwiftTermView` so SwiftUI
    /// tab switches never destroy or recreate a live PTY session.
    internal var hostedTerminalView: AnyObject?

    public var sendTextToTerminal: ((String) -> Void)?
    public var focusTerminalHandler: (() -> Void)?
    public var reconnectHandler: (() -> Void)?
    public var terminateProcessHandler: (() -> Void)?
    public var findActionHandler: ((String, Bool) -> Bool)?
    public var clearSearchHandler: (() -> Void)?
    public var syncCursorAnchorHandler: (() -> Void)?
    public var directoryEntriesFetcher: (@Sendable (String) async throws -> [SFTPEntry])?
    public var resetCompletionSessionHandler: (() -> Void)?
    public var closeCompletionSessionSyncHandler: (() -> Void)?
    public var closeCompletionSessionAsyncHandler: (() async -> Void)?
    public var commandHistoryProvider: (() -> [String])?
    public var recordCommandHistoryHandler: ((String) -> Void)?
    public var snippetContextProvider: (() -> SnippetTargetContext)?

    public var resolvedSnippetContext: SnippetTargetContext {
        if let provider = snippetContextProvider {
            return provider()
        }
        if let host {
            return .host(id: host.id, groupId: host.groupId)
        }
        if let hostId {
            return .host(id: hostId, groupId: nil)
        }
        return .local
    }

    private var lastKnownSnippets: [Snippet] = []
    private var lastKnownSettings: AppSettings = AppSettings()
    private var lastAnchoredLookupDirectory: String?
    private var didPrefetchInitialDirectories: Bool = false
    private var livePreviewOriginalLine: String?
    private var livePreviewActiveItemId: String?
    private var livePreviewDisplayedLine: String?

    public var isLivePreviewActive: Bool {
        livePreviewOriginalLine != nil
    }

    public init(
        id: UUID = UUID(),
        title: String,
        hostId: UUID? = nil,
        host: TermFlowCore.Host? = nil,
        resolvedConfig: SSHResolvedConfig? = nil,
        minQueryLength: Int = 2
    ) {
        self.id = id
        self.title = title
        self.hostId = hostId ?? host?.id
        self.host = host
        self.resolvedConfig = resolvedConfig
        self.tracker = TerminalInputTracker(minQueryLength: minQueryLength)
        self.matcher = SnippetMatcher()
        self.completionEngine = TerminalCompletionEngine()
        let isRemote = (hostId ?? host?.id) != nil || host != nil || resolvedConfig != nil
        self.directoryCache = TerminalDirectoryCompletionCache(
            ttlSeconds: isRemote ? 15.0 : 4.0,
            staleTTLSeconds: isRemote ? 120.0 : 20.0,
            errorBackoffSeconds: 8.0
        )
    }

    // MARK: - Inline Snippet Keyboard State Machine

    /// Processes a terminal key event.
    /// Returns `true` if the inline snippet popover consumed the key (caller must NOT forward to PTY).
    /// Returns `false` if SwiftTerm should process the key normally.
    @discardableResult
    public func handleKeyEvent(
        _ event: TerminalKeyEvent,
        snippets: [Snippet],
        settings: AppSettings,
        onSnippetUsed: (UUID) -> Void
    ) -> Bool {
        lastKnownSnippets = snippets
        lastKnownSettings = settings
        tracker.minQueryLength = max(1, settings.inlineSnippetMinChars)

        // Never intercept when variable prompt is open or in alternate screen / password prompt
        let currentState = tracker.state
        if pendingVariablePrompt != nil || !settings.inlineSnippetsEnabled || currentState.isAlternateScreen || currentState.isPasswordPrompt {
            hidePopover()
            if case .returnKey = event {
                handleSubmittedCommandSideEffects(rawLine: currentState.currentLine, isSensitive: currentState.isPasswordPrompt || currentState.isAlternateScreen)
            }
            updateTracker(for: event)
            return false
        }

        // Active popup interception: ONLY Up, Down, Return, Tab, Escape
        if isPopoverVisible && !completions.isEmpty {
            switch event {
            case .upArrow:
                let nextIndex: Int
                if !hasExplicitSelection {
                    nextIndex = completions.count - 1
                } else {
                    nextIndex = (selectedMatchIndex - 1 + completions.count) % completions.count
                }
                overlayState.applySelection(index: nextIndex, explicit: true)
                applyLivePreview(for: completions[nextIndex])
                return true
            case .downArrow:
                let nextIndex: Int
                if !hasExplicitSelection {
                    nextIndex = 0
                } else {
                    nextIndex = (selectedMatchIndex + 1) % completions.count
                }
                overlayState.applySelection(index: nextIndex, explicit: true)
                applyLivePreview(for: completions[nextIndex])
                return true
            case .escape:
                restoreLivePreviewIfNeeded()
                tracker.dismissCurrentLine()
                hidePopover()
                return true
            case .tab:
                if let item = currentSelectedCompletion {
                    applyCompletion(
                        item,
                        execute: false,
                        triggerSubdirectoryRefresh: true,
                        snippets: snippets,
                        settings: settings,
                        onSnippetUsed: onSnippetUsed
                    )
                }
                return true
            case .returnKey:
                if hasExplicitSelection, let item = currentSelectedCompletion {
                    applyCompletion(
                        item,
                        execute: false,
                        triggerSubdirectoryRefresh: false,
                        snippets: snippets,
                        settings: settings,
                        onSnippetUsed: onSnippetUsed
                    )
                    return true
                }
                clearLivePreviewState()
                hidePopover()
                handleSubmittedCommandSideEffects(rawLine: currentState.currentLine, isSensitive: false)
                updateTracker(for: .returnKey)
                return false
            default:
                if isLivePreviewActive {
                    let previewedSnippetId = (livePreviewActiveItemId != nil) ? currentSelectedCompletion?.snippet?.id : nil
                    clearLivePreviewState()
                    hidePopover()
                    switch event {
                    case .ctrlU, .ctrlC:
                        updateTracker(for: event)
                        return false
                    default:
                        if let snippetId = previewedSnippetId {
                            onSnippetUsed(snippetId)
                        }
                        updateTracker(for: event)
                        tracker.dismissCurrentLine()
                        return false
                    }
                }
                break
            }
        }

        if case .returnKey = event {
            handleSubmittedCommandSideEffects(rawLine: currentState.currentLine, isSensitive: false)
        }

        // Normal key passthrough: update input tracker and recompute inline matches
        updateTracker(for: event)
        refreshMatches(snippets: snippets, settings: settings)
        return false
    }

    public func refreshMatches(snippets: [Snippet], settings: AppSettings) {
        lastKnownSnippets = snippets
        lastKnownSettings = settings
        tracker.minQueryLength = max(1, settings.inlineSnippetMinChars)
        guard settings.inlineSnippetsEnabled, pendingVariablePrompt == nil else {
            hidePopover()
            return
        }

        let state = tracker.state
        guard !state.isAlternateScreen, !state.isPasswordPrompt, !state.isDismissedForCurrentLine else {
            hidePopover()
            return
        }

        let pathContext = TerminalPathContext.extract(
            from: state.currentLine,
            currentDirectory: state.currentWorkingDirectory
        )

        guard state.shouldShowPopup || pathContext != nil else {
            hidePopover()
            return
        }

        var directoryEntries: [SFTPEntry]?
        if let pathContext {
            if let cached = directoryCache.cachedEntries(for: pathContext.lookupDirectory) {
                directoryEntries = cached
                // Stale-while-revalidate: serve cached entries instantly (0ms), refresh quietly if stale.
                if !directoryCache.isFresh(for: pathContext.lookupDirectory) {
                    requestDirectoryListingIfPossible(directory: pathContext.lookupDirectory)
                }
            } else {
                requestDirectoryListingIfPossible(directory: pathContext.lookupDirectory)
            }
        }

        let limit = max(1, min(settings.inlineSnippetMaxResults, 12))
        let history = commandHistoryProvider?() ?? []
        let newItems = completionEngine.complete(
            currentLine: state.currentLine,
            activeQuery: state.activeQuery,
            pathContext: pathContext,
            directoryEntries: directoryEntries,
            commandHistory: history,
            snippets: snippets,
            limit: limit,
            snippetContext: resolvedSnippetContext
        )

        // Speculative 1-step drill-down prefetch: if user typed a prefix matching a top directory
        // (e.g. `cd /srv/de` -> `deploy`), warm its children so pressing Tab or `/` is 0ms instant.
        if let pathContext,
           !pathContext.namePrefix.isEmpty,
           let first = newItems.first,
           case .directory(let entry, _, _) = first.kind,
           entry.name.lowercased().hasPrefix(pathContext.namePrefix.lowercased()) {
            let childDir = entry.fullPath
            if !childDir.isEmpty && directoryCache.cachedEntries(for: childDir) == nil {
                requestDirectoryListingIfPossible(directory: childDir)
            }
        }

        if newItems.isEmpty {
            hidePopover()
        } else {
            let lookupDirKey = pathContext?.lookupDirectory
            let shouldReanchor = !isPopoverVisible || (lookupDirKey != lastAnchoredLookupDirectory)
            if shouldReanchor {
                syncCursorAnchorHandler?()
                lastAnchoredLookupDirectory = lookupDirKey
            }
            overlayState.applyBatch(
                completions: newItems,
                matches: newItems.compactMap { Self.legacySnippetMatch(from: $0) },
                selectedMatchIndex: 0,
                hasExplicitSelection: false,
                isPopoverVisible: true
            )
        }
    }

    public var currentSelectedCompletion: TerminalCompletionItem? {
        guard !completions.isEmpty, selectedMatchIndex >= 0, selectedMatchIndex < completions.count else {
            return completions.first
        }
        return completions[selectedMatchIndex]
    }

    public var currentSelectedMatch: SnippetMatch? {
        if let item = currentSelectedCompletion, let snippetMatch = Self.legacySnippetMatch(from: item) {
            return snippetMatch
        }
        guard !matches.isEmpty, selectedMatchIndex >= 0, selectedMatchIndex < matches.count else {
            return matches.first
        }
        return matches[selectedMatchIndex]
    }

    public func selectMatch(
        at index: Int,
        execute: Bool,
        onSnippetUsed: (UUID) -> Void
    ) {
        guard index >= 0, index < completions.count else { return }
        selectedMatchIndex = index
        let item = completions[index]
        let effectiveExecute: Bool
        switch item.kind {
        case .directory, .file:
            effectiveExecute = false
        case .history, .snippet:
            effectiveExecute = execute
        }
        applyCompletion(
            item,
            execute: effectiveExecute,
            triggerSubdirectoryRefresh: item.isDirectoryItem,
            snippets: lastKnownSnippets,
            settings: lastKnownSettings,
            onSnippetUsed: onSnippetUsed
        )
    }

    private func applyCompletion(
        _ item: TerminalCompletionItem,
        execute: Bool,
        triggerSubdirectoryRefresh: Bool,
        snippets: [Snippet],
        settings: AppSettings,
        onSnippetUsed: (UUID) -> Void
    ) {
        let savedOriginalLine = livePreviewOriginalLine
        let alreadyOnScreen = (livePreviewActiveItemId == item.id && livePreviewDisplayedLine == tracker.state.currentLine)
        clearLivePreviewState()

        switch item.kind {
        case .directory(_, let replacementToken, let typedTokenLength):
            hidePopover()
            guard !isSessionClosed, sessionStatus.isConnected, let send = sendTextToTerminal else { return }
            if !alreadyOnScreen {
                if let originalLine = savedOriginalLine {
                    let removeCount = min(max(0, typedTokenLength), originalLine.count)
                    let targetLine = String(originalLine.dropLast(removeCount)) + replacementToken
                    let payload = tracker.buildReplacementPayload(for: targetLine, execute: false)
                    send(payload)
                    tracker.replaceCurrentLine(with: targetLine, dismiss: false)
                } else {
                    let payload = tracker.buildTokenReplacementPayload(
                        typedTokenLength: typedTokenLength,
                        replacement: replacementToken,
                        execute: false
                    )
                    send(payload)
                    tracker.replaceTrailingToken(typedTokenLength: typedTokenLength, with: replacementToken)
                }
            }
            if triggerSubdirectoryRefresh {
                refreshMatches(snippets: snippets, settings: settings)
            } else {
                tracker.dismissCurrentLine()
            }

        case .file(_, let replacementToken, let typedTokenLength):
            hidePopover()
            guard !isSessionClosed, sessionStatus.isConnected, let send = sendTextToTerminal else { return }
            if !alreadyOnScreen {
                if let originalLine = savedOriginalLine {
                    let removeCount = min(max(0, typedTokenLength), originalLine.count)
                    let targetLine = String(originalLine.dropLast(removeCount)) + replacementToken
                    let payload = tracker.buildReplacementPayload(for: targetLine, execute: false)
                    send(payload)
                    tracker.replaceCurrentLine(with: targetLine, dismiss: false)
                } else {
                    let payload = tracker.buildTokenReplacementPayload(
                        typedTokenLength: typedTokenLength,
                        replacement: replacementToken,
                        execute: false
                    )
                    send(payload)
                    tracker.replaceTrailingToken(typedTokenLength: typedTokenLength, with: replacementToken)
                }
            }
            tracker.dismissCurrentLine()

        case .history(let command):
            hidePopover()
            guard !isSessionClosed, sessionStatus.isConnected, let send = sendTextToTerminal else { return }
            if alreadyOnScreen && !execute {
                tracker.dismissCurrentLine()
            } else {
                let payload = tracker.buildReplacementPayload(for: command, execute: execute)
                send(payload)
                if execute {
                    handleSubmittedCommandSideEffects(rawLine: command, isSensitive: false)
                    tracker.handleEnter()
                } else {
                    tracker.replaceCurrentLine(with: command, dismiss: true)
                }
            }

        case .snippet(let snippet):
            let variables = SnippetMatcher.extractVariables(from: snippet.command)
            if variables.isEmpty && alreadyOnScreen && !execute {
                hidePopover()
                guard !isSessionClosed else { return }
                tracker.dismissCurrentLine()
                onSnippetUsed(snippet.id)
            } else {
                applySnippet(snippet, execute: execute, replaceTypedPrefix: true, onSnippetUsed: onSnippetUsed)
            }
        }
    }

    private func livePreviewLine(for item: TerminalCompletionItem, originalLine: String) -> String? {
        switch item.kind {
        case .snippet(let snippet):
            let cmd = snippet.command
            guard !cmd.contains("\n"), !cmd.contains("\r") else { return nil }
            return cmd
        case .history(let command):
            guard !command.contains("\n"), !command.contains("\r") else { return nil }
            return command
        case .directory(_, let replacementToken, let typedTokenLength),
             .file(_, let replacementToken, let typedTokenLength):
            guard !replacementToken.contains("\n"), !replacementToken.contains("\r") else { return nil }
            let removeCount = min(max(0, typedTokenLength), originalLine.count)
            return String(originalLine.dropLast(removeCount)) + replacementToken
        }
    }

    private func applyLivePreview(for item: TerminalCompletionItem) {
        guard !isSessionClosed, sessionStatus.isConnected, let send = sendTextToTerminal else { return }
        if livePreviewOriginalLine == nil {
            livePreviewOriginalLine = tracker.state.currentLine
        }
        let originalLine = livePreviewOriginalLine ?? tracker.state.currentLine
        let candidateLine = livePreviewLine(for: item, originalLine: originalLine)
        let targetLine = candidateLine ?? originalLine

        if tracker.state.currentLine != targetLine {
            let payload = tracker.buildIncrementalReplacementPayload(for: targetLine, execute: false)
            send(payload)
            tracker.replaceCurrentLine(with: targetLine, dismiss: false)
        }

        if let candidateLine {
            livePreviewActiveItemId = item.id
            livePreviewDisplayedLine = candidateLine
        } else {
            livePreviewActiveItemId = nil
            livePreviewDisplayedLine = nil
        }
    }

    private func restoreLivePreviewIfNeeded() {
        guard let originalLine = livePreviewOriginalLine else { return }
        clearLivePreviewState()
        guard !isSessionClosed, sessionStatus.isConnected, let send = sendTextToTerminal else { return }
        if tracker.state.currentLine != originalLine {
            let payload = tracker.buildIncrementalReplacementPayload(for: originalLine, execute: false)
            send(payload)
            tracker.replaceCurrentLine(with: originalLine, dismiss: false)
        }
    }

    private func clearLivePreviewState() {
        livePreviewOriginalLine = nil
        livePreviewActiveItemId = nil
        livePreviewDisplayedLine = nil
    }

    private static func legacySnippetMatch(from item: TerminalCompletionItem) -> SnippetMatch? {
        guard case .snippet(let snippet) = item.kind else { return nil }
        let showsCommandFallback = snippet.label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        return SnippetMatch(
            snippet: snippet,
            score: item.score,
            commandMatchRanges: showsCommandFallback ? item.matchRanges : [],
            labelMatchRanges: showsCommandFallback ? [] : item.matchRanges
        )
    }

    private func handleSubmittedCommandSideEffects(rawLine: String, isSensitive: Bool) {
        guard !isSensitive else { return }
        let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        recordCommandHistoryHandler?(rawLine)
        let previousDir = tracker.state.currentWorkingDirectory ?? "~"
        let effect = tracker.applySubmittedCommand(rawLine)
        if effect.mayMutateDirectory {
            directoryCache.invalidate(directory: previousDir)
            if let newDir = tracker.state.currentWorkingDirectory, newDir != previousDir {
                directoryCache.invalidate(directory: newDir)
            }
        }
        if effect.directoryChanged, let newDir = tracker.state.currentWorkingDirectory {
            requestDirectoryListingIfPossible(directory: newDir)
        }
    }

    public func updateWorkingDirectory(_ directory: String?) {
        let previous = tracker.state.currentWorkingDirectory
        tracker.updateWorkingDirectory(directory)
        if let updated = tracker.state.currentWorkingDirectory, updated != previous {
            requestDirectoryListingIfPossible(directory: updated)
        }
    }

    public func prefetchCurrentWorkingDirectoryIfPossible() {
        let dir = tracker.state.currentWorkingDirectory ?? "~"
        requestDirectoryListingIfPossible(directory: dir)
    }

    /// Pre-warms the persistent SFTP session plus both home (`~` / CWD) and root (`/`) on connect
    /// so `cd ` and `cd /` pop up instantaneously (0ms) as soon as the user starts typing.
    public func prefetchInitialDirectoriesIfPossible() {
        guard !didPrefetchInitialDirectories else { return }
        guard lastKnownSettings.inlineSnippetsEnabled,
              sessionStatus.isConnected,
              directoryEntriesFetcher != nil else {
            return
        }
        didPrefetchInitialDirectories = true
        let cwd = tracker.state.currentWorkingDirectory ?? "~"
        requestDirectoryListingIfPossible(directory: cwd)
        if cwd != "/" {
            requestDirectoryListingIfPossible(directory: "/")
        }
    }

    private func requestDirectoryListingIfPossible(directory: String) {
        guard lastKnownSettings.inlineSnippetsEnabled,
              sessionStatus.isConnected,
              !tracker.state.isAlternateScreen,
              !tracker.state.isPasswordPrompt,
              let fetcher = directoryEntriesFetcher else {
            return
        }
        directoryCache.fetchIfNeeded(directory: directory, fetcher: fetcher) { [weak self] loadedDir, _ in
            guard let self, !self.isLivePreviewActive else { return }
            let state = self.tracker.state
            guard !state.isAlternateScreen, !state.isPasswordPrompt, !state.isDismissedForCurrentLine else { return }
            if let activeContext = TerminalPathContext.extract(
                from: state.currentLine,
                currentDirectory: state.currentWorkingDirectory
            ), activeContext.lookupDirectory == loadedDir {
                self.refreshMatches(snippets: self.lastKnownSnippets, settings: self.lastKnownSettings)
            }
        }
    }

    /// Triggered from the Snippets Drawer, Snippets Manager, or Command Palette.
    public func triggerExternalSnippet(
        _ snippet: Snippet,
        execute: Bool,
        onSnippetUsed: (UUID) -> Void
    ) {
        guard !isSessionClosed else { return }
        applySnippet(snippet, execute: execute, replaceTypedPrefix: false, onSnippetUsed: onSnippetUsed)
    }

    public func applySnippet(
        _ snippet: Snippet,
        execute: Bool,
        replaceTypedPrefix: Bool,
        onSnippetUsed: (UUID) -> Void
    ) {
        hidePopover()
        guard !isSessionClosed else { return }
        let variables = SnippetMatcher.extractVariables(from: snippet.command)

        if !variables.isEmpty {
            pendingVariablePrompt = PendingSnippetVariables(
                snippet: snippet,
                variables: variables,
                shouldExecute: execute,
                replaceTypedPrefix: replaceTypedPrefix
            )
            return
        }

        injectCommand(
            snippet.command,
            snippetId: snippet.id,
            execute: execute,
            replaceTypedPrefix: replaceTypedPrefix,
            onSnippetUsed: onSnippetUsed
        )
    }

    public func updateVariablePromptValue(for name: String, value: String) {
        guard pendingVariablePrompt != nil else { return }
        pendingVariablePrompt?.values[name] = value
    }

    public func submitVariablePrompt(
        executeOverride: Bool? = nil,
        onSnippetUsed: (UUID) -> Void
    ) {
        guard let prompt = pendingVariablePrompt else { return }
        pendingVariablePrompt = nil
        guard !isSessionClosed else {
            requestFocus()
            return
        }
        let command = prompt.expandedCommand
        let execute = executeOverride ?? prompt.shouldExecute
        let snippetId = prompt.snippet.id
        let shouldReplace = prompt.replaceTypedPrefix

        injectCommand(
            command,
            snippetId: snippetId,
            execute: execute,
            replaceTypedPrefix: shouldReplace,
            onSnippetUsed: onSnippetUsed
        )
        requestFocus()
    }

    public func cancelVariablePrompt() {
        pendingVariablePrompt = nil
        requestFocus()
    }

    public func syncAlternateScreen(_ isAlternate: Bool) {
        tracker.updateAlternateScreen(isAlternate)
        if isAlternate {
            hidePopover()
        }
    }

    public func observeTerminalOutput(_ chunk: String, snippets: [Snippet], settings: AppSettings) {
        lastKnownSnippets = snippets
        lastKnownSettings = settings
        let prevState = tracker.state
        let wasPassword = prevState.isPasswordPrompt
        let previousCWD = prevState.currentWorkingDirectory
        let hadObservedPrompt = prevState.hasObservedShellPrompt
        tracker.observeTerminalOutput(chunk)
        let state = tracker.state
        if state.isAlternateScreen || state.isPasswordPrompt {
            hidePopover()
        } else {
            if state.hasObservedShellPrompt && (!hadObservedPrompt || state.currentWorkingDirectory != previousCWD) {
                if !didPrefetchInitialDirectories {
                    prefetchInitialDirectoriesIfPossible()
                } else {
                    prefetchCurrentWorkingDirectoryIfPossible()
                }
            }
            if wasPassword && !state.isPasswordPrompt {
                refreshMatches(snippets: snippets, settings: settings)
            }
        }
    }

    public func hidePopover() {
        clearLivePreviewState()
        lastAnchoredLookupDirectory = nil
        overlayState.hideBatch()
    }

    // MARK: - Search & Lifecycle

    public func toggleSearchBar() {
        isSearchBarVisible.toggle()
        if !isSearchBarVisible {
            searchQuery = ""
            searchMatchFound = nil
            clearSearchHandler?()
            requestFocus()
        }
    }

    public func closeSearchBar() {
        isSearchBarVisible = false
        searchQuery = ""
        searchMatchFound = nil
        clearSearchHandler?()
        requestFocus()
    }

    public func findNext() {
        guard !searchQuery.isEmpty else {
            searchMatchFound = nil
            return
        }
        searchMatchFound = findActionHandler?(searchQuery, true)
    }

    public func findPrevious() {
        guard !searchQuery.isEmpty else {
            searchMatchFound = nil
            return
        }
        searchMatchFound = findActionHandler?(searchQuery, false)
    }

    public func requestFocus() {
        focusTerminalHandler?()
    }

    public func clearHostKeyMismatch() {
        hostKeyMismatch = nil
        hostKeyMismatchErrorText = nil
        isHostKeyMismatchPromptPresented = false
    }

    @discardableResult
    public func resolveHostKeyMismatchAndReconnect(using knownHosts: KnownHostsManager) -> Bool {
        guard let mismatch = hostKeyMismatch else { return false }
        do {
            _ = try knownHosts.removeConflictingEntries(
                for: mismatch,
                fallbackHostIdentifier: fallbackHostIdentifier
            )
            clearHostKeyMismatch()
            reconnect()
            return true
        } catch {
            hostKeyMismatchErrorText = "移除旧主机指纹失败：\(error.localizedDescription)"
            return false
        }
    }

    public func reconnect() {
        clearHostKeyMismatch()
        sessionStatus = .connecting
        didPrefetchInitialDirectories = false
        directoryCache.invalidateAll()
        resetCompletionSessionHandler?()
        tracker.resetAll()
        hidePopover()
        reconnectHandler?()
    }

    public func terminateSession(using launchBuilder: any SSHLaunchBuilderProtocol) {
        pendingVariablePrompt = nil
        directoryCache.cancelAll()
        closeCompletionSessionSyncHandler?()
        terminateProcessHandler?()
        if let spec = lastLaunchSpec {
            launchBuilder.cleanup(spec)
            lastLaunchSpec = nil
        }
        hostedTerminalView = nil
    }

    @discardableResult
    public func cancelAndAwaitRemoteCompletionTasks(timeoutNanoseconds: UInt64 = 1_500_000_000) async -> Bool {
        guard isRemoteSession else {
            directoryCache.cancelAll()
            return true
        }
        let tasksFinished = await directoryCache.cancelAndAwaitAll(timeoutNanoseconds: timeoutNanoseconds)
        if let closeAsync = closeCompletionSessionAsyncHandler {
            await closeAsync()
        }
        return tasksFinished
    }

    // MARK: - Deterministic Demo Preview

    public func configureDemoSnippetPreview(query: String, snippets: [Snippet], settings: AppSettings) {
        demoInitialQuery = query
        tracker.reset()
        tracker.handleUserInputText(query)
        refreshMatches(snippets: snippets, settings: settings)
        if !matches.isEmpty {
            hasExplicitSelection = true
            selectedMatchIndex = 0
        }
    }

    // MARK: - Private Helpers

    private func updateTracker(for event: TerminalKeyEvent) {
        switch event {
        case .printable(let str):
            tracker.handleUserInputText(str)
        case .backspace:
            tracker.handleBackspace()
        case .wordBackspace:
            tracker.handleWordBackspace()
        case .ctrlU, .ctrlC:
            tracker.handleClearLine()
        case .returnKey:
            tracker.handleEnter()
        case .navigationInterrupt, .upArrow, .downArrow:
            tracker.handleNavigationInterrupt()
        case .tab:
            tracker.handleNavigationInterrupt()
        case .escape:
            break
        }
    }

    public func flushPendingInjectionIfReady(onSnippetUsed: (UUID) -> Void) {
        if isSessionClosed {
            pendingInjection = nil
            return
        }
        guard sessionStatus.isConnected, sendTextToTerminal != nil, let pending = pendingInjection else { return }
        pendingInjection = nil
        injectCommand(
            pending.command,
            snippetId: pending.snippetId,
            execute: pending.execute,
            replaceTypedPrefix: pending.replaceTypedPrefix,
            onSnippetUsed: onSnippetUsed
        )
    }

    private func injectCommand(
        _ command: String,
        snippetId: UUID,
        execute: Bool,
        replaceTypedPrefix: Bool,
        onSnippetUsed: (UUID) -> Void
    ) {
        guard !isSessionClosed else { return }
        guard sessionStatus.isConnected, let send = sendTextToTerminal else {
            pendingInjection = PendingCommandInjection(
                command: command,
                snippetId: snippetId,
                execute: execute,
                replaceTypedPrefix: replaceTypedPrefix
            )
            return
        }
        let payload: String
        if replaceTypedPrefix {
            payload = tracker.buildReplacementPayload(for: command, execute: execute)
        } else {
            payload = command + (execute ? "\r" : "")
        }
        send(payload)

        if execute {
            handleSubmittedCommandSideEffects(rawLine: command, isSensitive: false)
            tracker.handleEnter()
        } else {
            tracker.reset()
            tracker.handleUserInputText(command)
            tracker.dismissCurrentLine()
        }
        onSnippetUsed(snippetId)
    }
}
