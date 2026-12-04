import SwiftUI
import AppKit
import SwiftTerm
import TermFlowCore
import TermFlowEngine

public extension HexColorParser {
    static func swiftTermColor(_ hex: String) -> SwiftTerm.Color {
        var cleaned = hex.trimmingCharacters(in: .whitespacesAndNewlines)
        if cleaned.hasPrefix("#") {
            cleaned.removeFirst()
        }
        guard cleaned.count == 6, let value = UInt64(cleaned, radix: 16) else {
            return SwiftTerm.Color(red8: 0xE2, green8: 0xE8, blue8: 0xF0)
        }
        let r = UInt16((value >> 16) & 0xFF)
        let g = UInt16((value >> 8) & 0xFF)
        let b = UInt16(value & 0xFF)
        return SwiftTerm.Color(red8: r, green8: g, blue8: b)
    }
}

// MARK: - Native SwiftTerm NSView Subclass

private final class WeakTermViewBox: @unchecked Sendable {
    weak var view: TermFlowSwiftTermView?
    init(_ view: TermFlowSwiftTermView) {
        self.view = view
    }
}

private final class OutputCoalescer: @unchecked Sendable {
    private let lock = NSLock()
    private var pending = false
    private var activeSentinelPath: String?
    private var hasPreSentinelBytesInBatch = false
    private var hasPostSentinelBytesInBatch = false

    func setActiveSentinelPath(_ path: String?) {
        lock.lock()
        activeSentinelPath = path
        hasPreSentinelBytesInBatch = false
        hasPostSentinelBytesInBatch = false
        lock.unlock()
    }

    func recordIncomingBytes() {
        lock.lock()
        let sentinel = activeSentinelPath
        lock.unlock()
        guard let sentinel else { return }
        let exists = FileManager.default.fileExists(atPath: sentinel)
        lock.lock()
        if exists {
            hasPostSentinelBytesInBatch = true
        } else {
            hasPreSentinelBytesInBatch = true
        }
        lock.unlock()
    }

    func consumeBatchHadPreSentinelBytesOnly() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        let preOnly = hasPreSentinelBytesInBatch && !hasPostSentinelBytesInBatch
        hasPreSentinelBytesInBatch = false
        hasPostSentinelBytesInBatch = false
        return preOnly
    }

    func trySchedule() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if pending { return false }
        pending = true
        return true
    }

    func markCompleted() {
        lock.lock()
        pending = false
        lock.unlock()
    }
}

@MainActor
public final class TermFlowSwiftTermView: LocalProcessTerminalView {
    private weak var paneController: TerminalPaneController?
    private weak var workspace: AppWorkspaceViewModel?
    private var delegateProxy: TermFlowProcessDelegateProxy?
    nonisolated(unsafe) private var keyMonitor: Any?
    private var hasStartedProcess = false
    private var didRunStartupSnippet = false
    private var didInjectDemoQuery = false
    private var appliedThemeId: String = ""
    private var appliedFontSignature: String = ""
    private var appliedLineHeight: Double?
    private var appliedCursorStyle: TermFlowCore.CursorStyle?
    private var rightClickToPasteEnabled: Bool = true
    private var didHandleRightClickPaste: Bool = false

    public var isPaneVisible: Bool = true {
        didSet {
            let becameVisible = !oldValue && isPaneVisible
            if oldValue != isPaneVisible || isHidden == isPaneVisible {
                isHidden = !isPaneVisible
                window?.invalidateCursorRects(for: self)
                if !isPaneVisible {
                    discardCursorRects()
                    NSCursor.arrow.set()
                }
            }
            if becameVisible && hasUnscannedOutputWhileHidden {
                processOutputBatch(ignoreVisibility: true)
            }
        }
    }
    private let outputCoalescer = OutputCoalescer()
    private var outputThrottleWorkItem: DispatchWorkItem?
    private var lastOutputScanTime: CFAbsoluteTime = 0
    private var askPassCleanupWorkItem: DispatchWorkItem?
    private var pendingAskPassCleanupOnFirstOutput: Bool = false
    private var pendingStartupSnippet: String?
    private var localShellPendingFlushWorkItem: DispatchWorkItem?
    private var launchGeneration: UInt64 = 0
    private var isSSHAuthConfirmed: Bool = false
    private var authPollTimer: DispatchSourceTimer?
    private var authTimeoutWorkItem: DispatchWorkItem?
    private var hasUnscannedOutputWhileHidden: Bool = false
    private var preAuthScreenSignature: String?
    private var sessionStartRow: Int = 0
    private var pendingKeyAdvanceColumns: Int = 0
    internal var onDidSendStartupSnippetForTesting: ((String) -> Void)?
    internal var onDidPasteTextForTesting: ((String) -> Void)?

    public init(
        frame: CGRect,
        controller: TerminalPaneController,
        workspace: AppWorkspaceViewModel
    ) {
        self.paneController = controller
        self.workspace = workspace
        super.init(frame: frame)
        configureView()
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        if let keyMonitor {
            NSEvent.removeMonitor(keyMonitor)
        }
        NotificationCenter.default.removeObserver(self)
    }

    private func configureView() {
        let proxy = TermFlowProcessDelegateProxy(owner: self)
        self.delegateProxy = proxy
        self.processDelegate = proxy
        self.allowMouseReporting = true
        self.caretViewTracksFocus = true
        let initialSettings = workspace?.vault.settings
        self.copyOnSelect = (initialSettings?.copyOnSelect ?? true) ? .clipboard : .off
        self.rightClickToPasteEnabled = initialSettings?.rightClickToPaste ?? true
        self.setAccessibilityIdentifier(TermFlowAccessibilityID.terminal)

        // Hook output batches with single-flight coalescing + ~32ms (~30Hz) throttle
        let box = WeakTermViewBox(self)
        let coalescer = self.outputCoalescer
        self.setProcessOutputHandler {
            coalescer.recordIncomingBytes()
            guard coalescer.trySchedule() else { return }
            DispatchQueue.main.async {
                box.view?.scheduleThrottledOutputBatch()
            }
        }

        // Bind controller actions to this native view
        paneController?.sendTextToTerminal = { [weak self] text in
            guard let self else { return }
            self.send(txt: text)
            if self.paneController?.overlayState.isPopoverVisible == true,
               self.paneController?.isLivePreviewActive == false {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.02) { [weak self] in
                    self?.syncCursorAnchor()
                }
            }
        }
        paneController?.focusTerminalHandler = { [weak self] in
            guard let self else { return }
            self.window?.makeFirstResponder(self)
        }
        paneController?.reconnectHandler = { [weak self] in
            self?.launchBackingProcess(forceRestart: true)
        }
        paneController?.terminateProcessHandler = { [weak self] in
            self?.shutdownCleanly()
        }
        paneController?.findActionHandler = { [weak self] query, forward in
            guard let self else { return false }
            if forward {
                return self.findNext(query)
            } else {
                return self.findPrevious(query)
            }
        }
        paneController?.clearSearchHandler = { [weak self] in
            self?.clearSearch()
        }
        paneController?.syncCursorAnchorHandler = { [weak self] in
            self?.syncCursorAnchor(advanceColumns: self?.pendingKeyAdvanceColumns ?? 0)
        }

        installKeyEventMonitor()
    }

    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        NotificationCenter.default.removeObserver(
            self,
            name: NSWindow.didResignKeyNotification,
            object: nil
        )

        if let window {
            NotificationCenter.default.addObserver(
                self,
                selector: #selector(handleWindowDidResignKey(_:)),
                name: NSWindow.didResignKeyNotification,
                object: window
            )
            if !hasStartedProcess {
                launchBackingProcess(forceRestart: false)
            }
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.syncCursorAnchor()
                self.focusIfAppropriate()
            }
        }
    }

    @objc private func handleWindowDidResignKey(_ notification: Notification) {
        paneController?.hidePopover()
    }

    public override func mouseDown(with event: NSEvent) {
        if paneController?.overlayState.isPopoverVisible == true {
            paneController?.hidePopover()
        }
        if workspace?.isSnippetPickerOpen == true {
            workspace?.isSnippetPickerOpen = false
        }
        super.mouseDown(with: event)
    }

    public override func paste(_ sender: Any) {
        paneController?.hidePopover()
        paneController?.tracker.handleNavigationInterrupt()
        super.paste(sender)
    }

    public override func rightMouseDown(with event: NSEvent) {
        guard shouldInterceptRightClickForPaste(modifierFlags: event.modifierFlags) else {
            didHandleRightClickPaste = false
            super.rightMouseDown(with: event)
            return
        }
        didHandleRightClickPaste = true
        if workspace?.isSnippetPickerOpen == true {
            workspace?.isSnippetPickerOpen = false
        }
        if let paneId = paneController?.id {
            workspace?.focusPaneIfPresent(paneId: paneId)
        }
        if window?.firstResponder !== self {
            window?.makeFirstResponder(self)
        }
        _ = performRightClickPaste()
    }

    public override func rightMouseUp(with event: NSEvent) {
        if didHandleRightClickPaste {
            didHandleRightClickPaste = false
            return
        }
        super.rightMouseUp(with: event)
    }

    internal func shouldInterceptRightClickForPaste(
        modifierFlags: NSEvent.ModifierFlags,
        mouseModeOverride: Terminal.MouseMode? = nil
    ) -> Bool {
        guard rightClickToPasteEnabled else { return false }
        let effectiveMouseMode = mouseModeOverride ?? currentMouseMode
        if allowMouseReporting
            && effectiveMouseMode.sendButtonPress()
            && !modifierFlags.contains(.shift) {
            return false
        }
        return true
    }

    @discardableResult
    internal func performRightClickPaste(pasteboard: NSPasteboard = .general) -> Bool {
        guard rightClickToPasteEnabled else { return false }
        paneController?.hidePopover()
        if selectionActive {
            selectNone()
            setNeedsDisplay(bounds)
        }
        guard let text = pasteboard.string(forType: .string), !text.isEmpty else {
            return false
        }
        if pasteboard === NSPasteboard.general {
            paste(self)
        } else {
            paneController?.tracker.handleNavigationInterrupt()
            pasteText(text)
        }
        onDidPasteTextForTesting?(text)
        return true
    }

    public override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        if paneController?.overlayState.isPopoverVisible == true {
            syncCursorAnchor()
        }
    }

    public override func pointerCursor(modifiers: NSEvent.ModifierFlags) -> NSCursor {
        if let window, let contentView = window.contentView {
            let locationInWindow = window.mouseLocationOutsideOfEventStream
            if bounds.contains(convert(locationInWindow, from: nil)) {
                let point = contentView.superview?.convert(locationInWindow, from: nil) ?? locationInWindow
                if contentView.hitTest(point)?.isDescendant(of: self) != true {
                    return .arrow
                }
            }
        }
        return super.pointerCursor(modifiers: modifiers)
    }

    public nonisolated override func bufferActivated(source: Terminal) {
        super.bufferActivated(source: source)
        let isAlt = source.isCurrentBufferAlternate
        let box = WeakTermViewBox(self)
        Task { @MainActor in
            box.view?.paneController?.syncAlternateScreen(isAlt)
        }
    }

    // MARK: - Theme & Typography

    internal static func resolvedSelectionForegroundColor(for theme: TerminalTheme) -> NSColor {
        let (r, g, b) = HexColorParser.rgbComponents(theme.selectionHex)
        let perceivedLuminance = 0.2126 * r + 0.7152 * g + 0.0722 * b
        if perceivedLuminance < 0.55 {
            return NSColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: 1.0)
        }
        return theme.isDark
            ? NSColor(hex: theme.backgroundHex)
            : NSColor(hex: theme.foregroundHex)
    }

    public func applyAppearance(theme: TerminalTheme, settings: AppSettings) {
        let bgColor = NSColor(hex: theme.backgroundHex)
        wantsLayer = true
        layer?.backgroundColor = bgColor.cgColor

        if appliedThemeId != theme.id {
            appliedThemeId = theme.id
            nativeBackgroundColor = bgColor
            nativeForegroundColor = NSColor(hex: theme.foregroundHex)
            caretColor = NSColor(hex: theme.cursorHex)
            caretTextColor = bgColor
            selectedTextBackgroundColor = NSColor(hex: theme.selectionHex)
            selectedTextForegroundColor = Self.resolvedSelectionForegroundColor(for: theme)
            let paletteColors = theme.ansiPaletteHex.map { HexColorParser.swiftTermColor($0) }
            if paletteColors.count == 16 {
                installColors(paletteColors)
            }
            updateColorScheme(theme.isDark ? .dark : .light, notify: false)
        }

        let fontSig = "\(settings.fontFamily)-\(settings.fontSize)"
        if appliedFontSignature != fontSig {
            appliedFontSignature = fontSig
            let size = CGFloat(max(10, min(28, settings.fontSize)))
            let resolvedFont = NSFont(name: settings.fontFamily, size: size)
                ?? NSFont.monospacedSystemFont(ofSize: size, weight: .regular)
            font = resolvedFont
            syncCursorAnchor()
        }

        let clampedLineHeight = max(1.0, min(2.0, settings.lineHeight))
        if appliedLineHeight != clampedLineHeight {
            appliedLineHeight = clampedLineHeight
            lineSpacing = CGFloat(clampedLineHeight)
            syncCursorAnchor()
        }

        if appliedCursorStyle != settings.cursorStyle {
            appliedCursorStyle = settings.cursorStyle
            switch settings.cursorStyle {
            case .block:
                setCursorStyle(.steadyBlock)
            case .bar:
                setCursorStyle(.steadyBar)
            case .underline:
                setCursorStyle(.steadyUnderline)
            }
        }

        let targetCopyMode: CopyOnSelectMode = settings.copyOnSelect ? .clipboard : .off
        if copyOnSelect != targetCopyMode {
            copyOnSelect = targetCopyMode
        }
        rightClickToPasteEnabled = settings.rightClickToPaste
    }

    public func focusIfAppropriate() {
        guard let window, isPaneVisible, !isHidden else { return }
        guard workspace?.isCommandPalettePresented != true else { return }
        guard workspace?.isSnippetPickerOpen != true else { return }
        guard paneController?.isSearchBarVisible != true else { return }
        if let activeTab = workspace?.activeTerminalTab,
           activeTab.activePaneId != paneController?.id {
            return
        }
        if window.firstResponder !== self {
            window.makeFirstResponder(self)
        }
    }

    // MARK: - Process Launch & Cleanup

    public func launchBackingProcess(forceRestart: Bool) {
        guard let controller = paneController, let workspace else { return }
        if hasStartedProcess && !forceRestart { return }

        cancelAuthMonitoring()
        launchGeneration &+= 1
        let gen = launchGeneration
        isSSHAuthConfirmed = false
        hasUnscannedOutputWhileHidden = false
        preAuthScreenSignature = nil
        outputCoalescer.setActiveSentinelPath(nil)
        localShellPendingFlushWorkItem?.cancel()
        localShellPendingFlushWorkItem = nil
        pendingStartupSnippet = nil
        if forceRestart {
            controller.clearPendingInjection()
        }

        if let previousSpec = controller.lastLaunchSpec {
            workspace.services.launchBuilder.cleanup(previousSpec)
            controller.lastLaunchSpec = nil
        }

        hasStartedProcess = true
        didRunStartupSnippet = false
        controller.clearHostKeyMismatch()
        controller.sessionStatus = .connecting
        if forceRestart {
            feed(text: "\r\n")
        }
        if let snap = terminalContentSnapshot(region: .history(maximumScrollbackRows: 0), buffer: .normal) {
            sessionStartRow = max(0, snap.cursorRow)
        } else {
            sessionStartRow = 0
        }

        do {
            let spec: SSHLaunchSpec
            let isLocalShell: Bool
            if let hostId = controller.hostId {
                guard let latestHost = workspace.vault.hosts.first(where: { $0.id == hostId }) else {
                    controller.clearPendingInjection()
                    controller.sessionStatus = .failed("目标主机已不存在，无法建立连接")
                    feed(text: "\r\n[TermFlow] 目标主机已不存在，无法建立连接。\r\n")
                    return
                }
                if controller.title != latestHost.label {
                    controller.title = latestHost.label
                }
                let latestConfig = workspace.resolveSSHConfig(for: latestHost)
                let trimmedStartup = latestHost.startupSnippet?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                pendingStartupSnippet = trimmedStartup.isEmpty ? nil : trimmedStartup
                let hasManagedSecret = (latestConfig.password?.isEmpty == false)
                    || (latestConfig.passphrase?.isEmpty == false)
                    || (latestConfig.jump?.password?.isEmpty == false)
                    || (latestConfig.jump?.passphrase?.isEmpty == false)
                let requiresSentinel = hasManagedSecret || (pendingStartupSnippet != nil)
                spec = try workspace.services.launchBuilder.buildInteractiveSSHLaunch(
                    config: latestConfig,
                    requiresAuthSentinel: requiresSentinel
                )
                isLocalShell = false
            } else if let resolvedConfig = controller.resolvedConfig {
                let trimmedStartup = controller.host?.startupSnippet?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                pendingStartupSnippet = trimmedStartup.isEmpty ? nil : trimmedStartup
                let hasManagedSecret = (resolvedConfig.password?.isEmpty == false)
                    || (resolvedConfig.passphrase?.isEmpty == false)
                    || (resolvedConfig.jump?.password?.isEmpty == false)
                    || (resolvedConfig.jump?.passphrase?.isEmpty == false)
                let requiresSentinel = hasManagedSecret || (pendingStartupSnippet != nil)
                spec = try workspace.services.launchBuilder.buildInteractiveSSHLaunch(
                    config: resolvedConfig,
                    requiresAuthSentinel: requiresSentinel
                )
                isLocalShell = false
            } else {
                spec = workspace.services.launchBuilder.buildLocalShellLaunch(
                    shellPath: workspace.vault.settings.defaultShell,
                    workingDirectory: FileManager.default.homeDirectoryForCurrentUser.path
                )
                isLocalShell = true
            }

            controller.lastLaunchSpec = spec
            controller.tracker.updateWorkingDirectory(
                isLocalShell ? FileManager.default.homeDirectoryForCurrentUser.path : "~"
            )
            outputCoalescer.setActiveSentinelPath(isLocalShell ? nil : spec.authSentinelPath)
            let envArray = buildEnvironmentArray(merging: spec.environment)
            let execName = URL(fileURLWithPath: spec.executablePath).lastPathComponent
            let cwd = isLocalShell ? FileManager.default.homeDirectoryForCurrentUser.path : nil

            startProcess(
                executable: spec.executablePath,
                args: spec.arguments,
                environment: envArray,
                execName: execName,
                currentDirectory: cwd
            )

            if isLocalShell || spec.authSentinelPath == nil {
                isSSHAuthConfirmed = true
                controller.sessionStatus = .connected
                controller.prefetchInitialDirectoriesIfPossible()
                armEarlyAskPassCleanupIfNeeded(spec: spec)
            } else {
                isSSHAuthConfirmed = false
                controller.sessionStatus = .connecting
                startAuthSentinelMonitoring(expectedGeneration: gen)
            }

            DispatchQueue.main.async { [weak self] in
                self?.focusIfAppropriate()
            }

            if isLocalShell && controller.hasPendingInjection {
                let flushWork = DispatchWorkItem { [weak self] in
                    guard let self,
                          let controller = self.paneController,
                          let workspace = self.workspace,
                          controller.sessionStatus.isConnected,
                          !controller.tracker.state.isPasswordPrompt else { return }
                    self.localShellPendingFlushWorkItem = nil
                    controller.flushPendingInjectionIfReady { snippetId in
                        workspace.vault.recordSnippetUsage(id: snippetId)
                    }
                }
                localShellPendingFlushWorkItem = flushWork
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.15, execute: flushWork)
            }

            if let demoQuery = controller.demoInitialQuery, !didInjectDemoQuery {
                didInjectDemoQuery = true
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) { [weak self] in
                    guard let self, let controller = self.paneController, let workspace = self.workspace else { return }
                    self.send(txt: demoQuery)
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { [weak self] in
                        guard let self else { return }
                        self.syncCursorAnchor()
                        controller.configureDemoSnippetPreview(
                            query: demoQuery,
                            snippets: workspace.vault.snippets,
                            settings: workspace.vault.settings
                        )
                    }
                }
            }
        } catch {
            controller.sessionStatus = .failed(error.localizedDescription)
            feed(text: "\r\n[TermFlow] 会话启动失败：\(error.localizedDescription)\r\n")
        }
    }

    public func shutdownCleanly() {
        cancelAuthMonitoring()
        launchGeneration &+= 1
        preAuthScreenSignature = nil
        outputCoalescer.setActiveSentinelPath(nil)
        outputThrottleWorkItem?.cancel()
        outputThrottleWorkItem = nil
        localShellPendingFlushWorkItem?.cancel()
        localShellPendingFlushWorkItem = nil
        pendingStartupSnippet = nil
        paneController?.clearPendingInjection()
        askPassCleanupWorkItem?.cancel()
        askPassCleanupWorkItem = nil
        pendingAskPassCleanupOnFirstOutput = false
        setProcessOutputHandler(nil)
        if let keyMonitor {
            NSEvent.removeMonitor(keyMonitor)
            self.keyMonitor = nil
        }
        terminate()
    }

    private func cancelAuthMonitoring() {
        authPollTimer?.setEventHandler {}
        authPollTimer?.cancel()
        authPollTimer = nil
        authTimeoutWorkItem?.cancel()
        authTimeoutWorkItem = nil
    }

    private func startAuthSentinelMonitoring(expectedGeneration gen: UInt64) {
        cancelAuthMonitoring()

        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + .milliseconds(50), repeating: .milliseconds(50))
        timer.setEventHandler { [weak self] in
            _ = self?.consumeAuthSentinelIfPresent(expectedGeneration: gen)
        }
        authPollTimer = timer
        timer.resume()

        let timeoutWork = DispatchWorkItem { [weak self] in
            guard let self else { return }
            if self.consumeAuthSentinelIfPresent(expectedGeneration: gen) {
                return
            }
            guard self.launchGeneration == gen,
                  let controller = self.paneController,
                  controller.sessionStatus == .connecting else {
                return
            }
            self.cancelAuthMonitoring()
            self.pendingStartupSnippet = nil
            controller.clearPendingInjection()
            self.terminate()
            if let workspace = self.workspace, let spec = controller.lastLaunchSpec {
                workspace.services.launchBuilder.cleanup(spec)
                controller.lastLaunchSpec = nil
            }
            controller.sessionStatus = .failed("连接在 30 秒内未完成认证确认")
            self.feed(text: "\r\n[TermFlow] 连接在 30 秒内未完成认证确认，已终止会话。\r\n")
        }
        authTimeoutWorkItem = timeoutWork
        DispatchQueue.main.asyncAfter(deadline: .now() + 30.0, execute: timeoutWork)
    }

    @discardableResult
    private func consumeAuthSentinelIfPresent(expectedGeneration: UInt64) -> Bool {
        if isSSHAuthConfirmed {
            return true
        }
        guard launchGeneration == expectedGeneration else {
            return false
        }
        guard let controller = paneController,
              let sentinelPath = controller.lastLaunchSpec?.authSentinelPath,
              FileManager.default.fileExists(atPath: sentinelPath) else {
            return false
        }
        cancelAuthMonitoring()
        isSSHAuthConfirmed = true
        controller.tracker.clearObservedShellPrompt()
        controller.sessionStatus = .connected
        controller.prefetchInitialDirectoriesIfPossible()
        if let cleanupPath = controller.lastLaunchSpec?.askPassCleanupPath, !cleanupPath.isEmpty {
            SSHLaunchBuilder.scrubAskPassSecretsPreservingDirectory(at: cleanupPath)
        }
        return true
    }

    internal func triggerAuthPollNowForTesting() -> Bool {
        consumeAuthSentinelIfPresent(expectedGeneration: launchGeneration)
    }

    internal func flushHiddenOutputIfNeeded() {
        if hasUnscannedOutputWhileHidden {
            processOutputBatch(ignoreVisibility: true)
        }
    }

    private func armEarlyAskPassCleanupIfNeeded(spec: SSHLaunchSpec) {
        askPassCleanupWorkItem?.cancel()
        askPassCleanupWorkItem = nil
        guard spec.askPassCleanupPath != nil else {
            pendingAskPassCleanupOnFirstOutput = false
            return
        }
        pendingAskPassCleanupOnFirstOutput = true
        let work = DispatchWorkItem { [weak self] in
            self?.performEarlyAskPassCleanupIfNeeded()
        }
        askPassCleanupWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 30.0, execute: work)
    }

    private func performEarlyAskPassCleanupIfNeeded() {
        guard pendingAskPassCleanupOnFirstOutput else { return }
        pendingAskPassCleanupOnFirstOutput = false
        askPassCleanupWorkItem?.cancel()
        askPassCleanupWorkItem = nil
        guard let controller = paneController,
              let workspace,
              let spec = controller.lastLaunchSpec,
              spec.askPassCleanupPath != nil else {
            return
        }
        workspace.services.launchBuilder.cleanup(spec)
        controller.lastLaunchSpec?.askPassCleanupPath = nil
    }

    // MARK: - Output & Cursor Observation

    private func scheduleThrottledOutputBatch() {
        let now = CFAbsoluteTimeGetCurrent()
        let elapsed = now - lastOutputScanTime
        let minInterval: CFAbsoluteTime = 0.032

        if elapsed >= minInterval {
            outputCoalescer.markCompleted()
            lastOutputScanTime = now
            handleProcessOutputBatch()
            return
        }

        let delay = minInterval - elapsed
        outputThrottleWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.outputThrottleWorkItem = nil
            self.outputCoalescer.markCompleted()
            self.lastOutputScanTime = CFAbsoluteTimeGetCurrent()
            self.handleProcessOutputBatch()
        }
        outputThrottleWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func handleProcessOutputBatch() {
        processOutputBatch(ignoreVisibility: false)
    }

    internal func processOutputNowForTesting() {
        processOutputBatch(ignoreVisibility: true)
    }

    internal func simulateProcessOutputReceived() {
        processOutputBatch(ignoreVisibility: false)
    }

    private func processOutputBatch(ignoreVisibility: Bool) {
        let batchHadPreSentinelBytesOnly = outputCoalescer.consumeBatchHadPreSentinelBytesOnly()
        _ = consumeAuthSentinelIfPresent(expectedGeneration: launchGeneration)

        guard let controller = paneController, let workspace else { return }

        if !ignoreVisibility {
            let isHiddenInHierarchy = !isPaneVisible || isHiddenOrHasHiddenAncestor
            if isHiddenInHierarchy {
                let canDeferWhileHidden = isSSHAuthConfirmed
                    && pendingStartupSnippet == nil
                    && !controller.hasPendingInjection
                if canDeferWhileHidden {
                    hasUnscannedOutputWhileHidden = true
                    return
                }
            }
        }
        hasUnscannedOutputWhileHidden = false

        let combined: String
        let cursorRowTag: String
        if let snap = terminalContentSnapshot(region: .history(maximumScrollbackRows: 0), buffer: .active) {
            controller.syncAlternateScreen(snap.inputState.isAlternateBuffer)
            if snap.inputState.isAlternateBuffer {
                return
            }
            let minRow = max(snap.liveTopRow, snap.cursorRow - 3)
            let maxRow = snap.cursorRow
            let nearRows = snap.rows.filter { $0.absoluteRow >= minRow && $0.absoluteRow <= maxRow }
            combined = nearRows.map(\.text).joined(separator: "\n")
            cursorRowTag = "\(snap.cursorRow):\(snap.cursorColumn)"
        } else {
            if let inputSnapshot = terminalInputStateSnapshot() {
                controller.syncAlternateScreen(inputSnapshot.isAlternateBuffer)
                if inputSnapshot.isAlternateBuffer {
                    return
                }
            }
            let dims = terminalDimensions
            cursorRowTag = "\(dims.rows)"
            if dims.rows > 0 {
                let startRow = max(0, dims.rows - 4)
                combined = visibleRowsText(startRow..<dims.rows).joined(separator: "\n")
            } else {
                combined = ""
            }
        }

        let currentScreenSignature = "\(cursorRowTag)\n\(combined)"

        if !combined.isEmpty {
            controller.observeTerminalOutput(
                combined,
                snippets: workspace.vault.snippets,
                settings: workspace.vault.settings
            )
        }

        var isStalePreAuthScreen = false
        if !isSSHAuthConfirmed {
            preAuthScreenSignature = currentScreenSignature
            controller.tracker.clearObservedShellPrompt()
            isStalePreAuthScreen = true
        } else if batchHadPreSentinelBytesOnly {
            preAuthScreenSignature = currentScreenSignature
            controller.tracker.clearObservedShellPrompt()
            isStalePreAuthScreen = true
        } else if let preSig = preAuthScreenSignature {
            if currentScreenSignature == preSig {
                controller.tracker.clearObservedShellPrompt()
                isStalePreAuthScreen = true
            } else {
                preAuthScreenSignature = nil
            }
        }

        if !isStalePreAuthScreen && controller.tracker.state.hasObservedShellPrompt && !controller.tracker.state.isPasswordPrompt {
            performEarlyAskPassCleanupIfNeeded()
            if !didRunStartupSnippet,
               let startup = pendingStartupSnippet,
               controller.sessionStatus.isConnected {
                didRunStartupSnippet = true
                pendingStartupSnippet = nil
                let payload = startup + "\r"
                send(txt: payload)
                onDidSendStartupSnippetForTesting?(payload)
            }
            localShellPendingFlushWorkItem?.cancel()
            localShellPendingFlushWorkItem = nil
            controller.flushPendingInjectionIfReady { snippetId in
                workspace.vault.recordSnippetUsage(id: snippetId)
            }
        }

        if !ignoreVisibility && controller.overlayState.isPopoverVisible {
            syncCursorAnchorIfRowChanged()
        }
    }

    public func syncCursorAnchor(advanceColumns: Int = 0) {
        guard let controller = paneController else { return }
        let frame = caretFrame
        guard frame.height > 0, bounds.height > 0 else { return }

        // AppKit NSView has origin at bottom-left; SwiftUI overlay has origin at top-left.
        let cellWidth = frame.width > 0 ? frame.width : max(7.0, frame.height * 0.5)
        let topLeftX = frame.minX + CGFloat(advanceColumns) * cellWidth
        let bottomOfCaretInTopLeftCoords = bounds.height - frame.minY
        let clampedX = max(8, min(topLeftX, max(8, bounds.width - 16)))
        let clampedY = max(frame.height, min(bottomOfCaretInTopLeftCoords, bounds.height))

        controller.overlayState.applyAnchor(
            point: CGPoint(x: clampedX, y: clampedY),
            cellHeight: frame.height
        )
    }

    /// Updates popover anchor during output batches only if the cursor moved to a different row,
    /// keeping the popover horizontally rock-steady while typing within a token (matching Termius).
    private func syncCursorAnchorIfRowChanged() {
        guard let controller = paneController else { return }
        let frame = caretFrame
        guard frame.height > 0, bounds.height > 0 else { return }
        let bottomOfCaretInTopLeftCoords = bounds.height - frame.minY
        let clampedY = max(frame.height, min(bottomOfCaretInTopLeftCoords, bounds.height))
        if abs(controller.cursorAnchorPoint.y - clampedY) > 0.5 {
            if controller.isLivePreviewActive {
                controller.overlayState.applyAnchor(
                    point: CGPoint(x: controller.cursorAnchorPoint.x, y: clampedY),
                    cellHeight: frame.height
                )
            } else {
                syncCursorAnchor()
            }
        }
    }

    // MARK: - Scoped Keyboard Interception

    private func installKeyEventMonitor() {
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return event }
            return self.interceptKeyDownIfFocused(event)
        }
    }

    private func interceptKeyDownIfFocused(_ event: NSEvent) -> NSEvent? {
        guard let window = self.window,
              window.isKeyWindow,
              let controller = paneController,
              let workspace else {
            return event
        }
        guard window.firstResponder === self else {
            if controller.overlayState.isPopoverVisible {
                controller.hidePopover()
            }
            return event
        }

        // Let Command shortcuts pass straight to SwiftUI / menu bar
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if flags.contains(.command) {
            return event
        }

        // Hide mouse pointer while typing in the terminal until mouse moves
        NSCursor.setHiddenUntilMouseMoves(true)

        // Sync any deferred output produced while this pane was hidden before handling keystrokes
        if hasUnscannedOutputWhileHidden {
            processOutputBatch(ignoreVisibility: true)
        }

        guard let mapped = mapNSEventToTerminalKey(event, flags: flags) else {
            return event
        }

        // Predict 1-cell cursor advance on printable keydown (before SwiftTerm renders the keystroke)
        // so opening the popover anchors immediately at the post-keystroke caret with zero delayed jump.
        if case .printable(let text) = mapped {
            pendingKeyAdvanceColumns = text.count
        } else {
            pendingKeyAdvanceColumns = 0
        }
        defer { pendingKeyAdvanceColumns = 0 }

        let consumed = controller.handleKeyEvent(
            mapped,
            snippets: workspace.vault.snippets,
            settings: workspace.vault.settings
        ) { snippetId in
            workspace.vault.recordSnippetUsage(id: snippetId)
        }

        if consumed {
            return nil
        }

        return event
    }

    private func mapNSEventToTerminalKey(_ event: NSEvent, flags: NSEvent.ModifierFlags) -> TerminalKeyEvent? {
        if flags.contains(.control) {
            let chars = event.charactersIgnoringModifiers?.lowercased() ?? ""
            switch chars {
            case "c": return .ctrlC
            case "u": return .ctrlU
            case "w": return .wordBackspace
            case "a", "e", "r", "l", "d": return .navigationInterrupt
            default: return nil
            }
        }

        if flags.contains(.option), event.keyCode == 51 {
            return .wordBackspace
        }

        switch event.keyCode {
        case 126: return .upArrow
        case 125: return .downArrow
        case 123, 124, 115, 119: return .navigationInterrupt // Left, Right, Home, End
        case 36, 76: return .returnKey
        case 48: return .tab
        case 53: return .escape
        case 51: return .backspace
        default:
            break
        }

        guard !flags.contains(.option),
              let text = event.characters,
              !text.isEmpty else {
            return nil
        }
        return .printable(text)
    }

    private func buildEnvironmentArray(merging overrides: [String: String]) -> [String] {
        var merged = ProcessInfo.processInfo.environment
        if merged["TERM"] == nil || merged["TERM"]?.isEmpty == true {
            merged["TERM"] = "xterm-256color"
        }
        if merged["COLORTERM"] == nil {
            merged["COLORTERM"] = "truecolor"
        }
        if merged["LANG"] == nil {
            merged["LANG"] = "en_US.UTF-8"
        }
        for (k, v) in overrides {
            merged[k] = v
        }
        return merged.map { "\($0.key)=\($0.value)" }
    }
}

// MARK: - LocalProcessTerminalViewDelegate Proxy

@MainActor
private final class TermFlowProcessDelegateProxy: LocalProcessTerminalViewDelegate {
    private weak var owner: TermFlowSwiftTermView?

    init(owner: TermFlowSwiftTermView) {
        self.owner = owner
    }

    func sizeChanged(source: LocalProcessTerminalView, newCols: Int, newRows: Int) {
        owner?.handleSizeChanged()
    }

    func setTerminalTitle(source: LocalProcessTerminalView, title: String) {
        owner?.handleTerminalTitleChanged(title)
    }

    func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {
        owner?.handleCurrentDirectoryUpdated(directory)
    }

    func processTerminated(source: TerminalView, exitCode: Int32?) {
        owner?.handleProcessTerminated(exitCode: exitCode)
    }

    func processFailedToStart(source: TerminalView, error: LocalProcessError) {
        owner?.handleProcessFailedToStart(error: error)
    }
}

extension TermFlowSwiftTermView {
    fileprivate func handleSizeChanged() {
        if paneController?.overlayState.isPopoverVisible == true {
            syncCursorAnchor()
        }
    }

    fileprivate func handleTerminalTitleChanged(_ title: String) {
        guard let controller = paneController else { return }
        if controller.host == nil && !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && controller.demoInitialQuery == nil {
            if controller.title != title {
                controller.title = title
            }
        }
    }

    fileprivate func handleCurrentDirectoryUpdated(_ directory: String?) {
        paneController?.updateWorkingDirectory(directory)
    }

    internal func simulateProcessTerminatedForTesting(exitCode: Int32?, outputOverride: String? = nil) {
        handleProcessTerminated(exitCode: exitCode, outputOverride: outputOverride)
    }

    private func detectHostKeyMismatchFromRecentOutput(
        outputOverride: String?,
        defaultKnownHostsPath: String
    ) -> SSHHostKeyMismatch? {
        let recentOutput: String
        if let outputOverride {
            recentOutput = outputOverride
        } else if let snap = terminalContentSnapshot(region: .history(maximumScrollbackRows: 60), buffer: .normal) {
            let scopedRows = snap.rows.filter { $0.absoluteRow >= sessionStartRow }
            recentOutput = SSHHostKeyMismatchParser.unwrapTerminalRows(
                scopedRows.map { (text: $0.text, isWrapped: $0.isWrapped) }
            )
        } else {
            let dims = terminalDimensions
            if dims.rows > 0 {
                recentOutput = visibleRowsText(0..<dims.rows).joined(separator: "\n")
            } else {
                recentOutput = ""
            }
        }
        return SSHHostKeyMismatchParser.parse(
            from: recentOutput,
            defaultKnownHostsPath: defaultKnownHostsPath
        )
    }

    fileprivate func handleProcessTerminated(exitCode: Int32?, outputOverride: String? = nil) {
        cancelAuthMonitoring()
        launchGeneration &+= 1
        preAuthScreenSignature = nil
        outputCoalescer.setActiveSentinelPath(nil)
        pendingStartupSnippet = nil
        localShellPendingFlushWorkItem?.cancel()
        localShellPendingFlushWorkItem = nil
        guard let controller = paneController, let workspace else { return }
        controller.clearPendingInjection()
        if case .failed = controller.sessionStatus {
            // Preserve existing failure reason (e.g. 30s auth timeout)
        } else {
            controller.sessionStatus = .disconnected(exitCode: exitCode)
            if controller.isRemoteSession && exitCode != 0 {
                let latestFallbackHost: String? = {
                    if let hostId = controller.hostId,
                       let latestHost = workspace.vault.hosts.first(where: { $0.id == hostId }) {
                        let formatted = SSHHostKeyMismatch.formatHostIdentifier(
                            hostname: latestHost.hostname,
                            port: latestHost.port
                        )
                        return formatted.isEmpty ? controller.fallbackHostIdentifier : formatted
                    }
                    return controller.fallbackHostIdentifier
                }()
                if let parsed = detectHostKeyMismatchFromRecentOutput(
                    outputOverride: outputOverride,
                    defaultKnownHostsPath: workspace.services.knownHosts.fileURL.path
                ) {
                    controller.hostKeyMismatch = parsed.withFallbackHostIdentifier(latestFallbackHost)
                    controller.hostKeyMismatchErrorText = nil
                    controller.isHostKeyMismatchPromptPresented = true
                }
            }
        }
        controller.hidePopover()
        if let spec = controller.lastLaunchSpec {
            workspace.services.launchBuilder.cleanup(spec)
            controller.lastLaunchSpec = nil
        }
    }

    fileprivate func handleProcessFailedToStart(error: LocalProcessError) {
        cancelAuthMonitoring()
        launchGeneration &+= 1
        pendingStartupSnippet = nil
        localShellPendingFlushWorkItem?.cancel()
        localShellPendingFlushWorkItem = nil
        guard let controller = paneController, let workspace else { return }
        controller.clearPendingInjection()
        controller.sessionStatus = .failed(String(describing: error))
        controller.hidePopover()
        if let spec = controller.lastLaunchSpec {
            workspace.services.launchBuilder.cleanup(spec)
            controller.lastLaunchSpec = nil
        }
    }
}

// MARK: - SwiftUI Bridge

public struct TermFlowTerminalRepresentable: NSViewRepresentable {
    @ObservedObject public var controller: TerminalPaneController
    @ObservedObject public var workspace: AppWorkspaceViewModel
    public let theme: TerminalTheme
    public let isPaneVisible: Bool

    public init(
        controller: TerminalPaneController,
        workspace: AppWorkspaceViewModel,
        theme: TerminalTheme,
        isPaneVisible: Bool = true
    ) {
        self.controller = controller
        self.workspace = workspace
        self.theme = theme
        self.isPaneVisible = isPaneVisible
    }

    public func makeNSView(context: Context) -> TermFlowSwiftTermView {
        if let existing = controller.hostedTerminalView as? TermFlowSwiftTermView {
            existing.isPaneVisible = isPaneVisible
            existing.isHidden = !isPaneVisible
            existing.applyAppearance(theme: theme, settings: workspace.vault.settings)
            return existing
        }
        let view = TermFlowSwiftTermView(
            frame: NSRect(x: 0, y: 0, width: 800, height: 500),
            controller: controller,
            workspace: workspace
        )
        view.isPaneVisible = isPaneVisible
        view.isHidden = !isPaneVisible
        view.applyAppearance(theme: theme, settings: workspace.vault.settings)
        controller.hostedTerminalView = view
        return view
    }

    public func updateNSView(_ nsView: TermFlowSwiftTermView, context: Context) {
        let wasHidden = nsView.isHidden
        nsView.isPaneVisible = isPaneVisible
        nsView.isHidden = !isPaneVisible
        nsView.applyAppearance(theme: theme, settings: workspace.vault.settings)
        if wasHidden && isPaneVisible {
            nsView.flushHiddenOutputIfNeeded()
            DispatchQueue.main.async {
                nsView.focusIfAppropriate()
            }
        }
    }
}
