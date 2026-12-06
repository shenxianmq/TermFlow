import XCTest
import Combine
import AppKit
import SwiftUI
import QuartzCore
import Darwin
@testable import TermFlowUI
import TermFlowCore

// MARK: - Test Doubles (Protocol-Only, Zero Real Network / Keychain)

private struct MockLaunchBuilder: SSHLaunchBuilderProtocol {
    func buildSSHLaunch(config: SSHResolvedConfig) throws -> SSHLaunchSpec {
        SSHLaunchSpec(executablePath: "/usr/bin/ssh", arguments: ["\(config.host.username)@\(config.host.hostname)"])
    }

    func buildLocalShellLaunch(shellPath: String, workingDirectory: String?) -> SSHLaunchSpec {
        SSHLaunchSpec(executablePath: shellPath, arguments: ["-l"])
    }

    func cleanup(_ spec: SSHLaunchSpec) {}

    func cleanupOrphanAskPassDirectories() {}
}

private struct MockSFTPService: SFTPServiceProtocol {
    func listDirectory(config: SSHResolvedConfig, remotePath: String) async throws -> [SFTPEntry] { [] }
    func upload(config: SSHResolvedConfig, localURL: URL, remotePath: String, progress: (@Sendable (SFTPTransferProgress) -> Void)?) async throws {}
    func download(config: SSHResolvedConfig, remotePath: String, localURL: URL, progress: (@Sendable (SFTPTransferProgress) -> Void)?) async throws {}
    func makeDirectory(config: SSHResolvedConfig, remotePath: String) async throws {}
    func rename(config: SSHResolvedConfig, oldPath: String, newPath: String) async throws {}
    func remove(config: SSHResolvedConfig, remotePath: String, isDirectory: Bool) async throws {}
    func chmod(config: SSHResolvedConfig, remotePath: String, octalPermissions: String) async throws {}
    func readTextFile(config: SSHResolvedConfig, remotePath: String, maxBytes: Int) async throws -> String { "" }
    func writeTextFile(config: SSHResolvedConfig, remotePath: String, content: String) async throws {}
}

private actor ControllableSFTPService: SFTPServiceProtocol {
    private var uploadContinuation: CheckedContinuation<Void, Never>?
    private var uploadStartedContinuation: CheckedContinuation<Void, Never>?
    private var isUploadWaiting = false

    func listDirectory(config: SSHResolvedConfig, remotePath: String) async throws -> [SFTPEntry] {
        [
            SFTPEntry(name: "config.yml", fullPath: "/etc/config.yml", isDirectory: false, size: 128, permissions: "-rw-r--r--")
        ]
    }

    func upload(config: SSHResolvedConfig, localURL: URL, remotePath: String, progress: (@Sendable (SFTPTransferProgress) -> Void)?) async throws {
        isUploadWaiting = true
        uploadStartedContinuation?.resume()
        uploadStartedContinuation = nil
        await withCheckedContinuation { continuation in
            uploadContinuation = continuation
        }
        isUploadWaiting = false
    }

    func waitUntilUploadStarted() async {
        if isUploadWaiting { return }
        await withCheckedContinuation { continuation in
            uploadStartedContinuation = continuation
        }
    }

    func finishUpload() {
        uploadContinuation?.resume()
        uploadContinuation = nil
    }

    func download(config: SSHResolvedConfig, remotePath: String, localURL: URL, progress: (@Sendable (SFTPTransferProgress) -> Void)?) async throws {}
    func makeDirectory(config: SSHResolvedConfig, remotePath: String) async throws {}
    func rename(config: SSHResolvedConfig, oldPath: String, newPath: String) async throws {}
    func remove(config: SSHResolvedConfig, remotePath: String, isDirectory: Bool) async throws {}
    func chmod(config: SSHResolvedConfig, remotePath: String, octalPermissions: String) async throws {}
    func readTextFile(config: SSHResolvedConfig, remotePath: String, maxBytes: Int) async throws -> String { "" }
    func writeTextFile(config: SSHResolvedConfig, remotePath: String, content: String) async throws {}
}

private actor MockPortForwardService: PortForwardServiceProtocol {
    private var statuses: [UUID: TunnelStatus] = [:]
    private(set) var startCallCount: Int = 0
    private(set) var stoppedRuleIds: [UUID] = []

    func start(rule: PortForwardRule, config: SSHResolvedConfig) async throws -> TunnelStatus {
        startCallCount += 1
        let status = TunnelStatus.running(pid: 4242)
        statuses[rule.id] = status
        return status
    }

    func stop(ruleId: UUID) async {
        stoppedRuleIds.append(ruleId)
        statuses[ruleId] = .stopped
    }

    func stopAll() async {
        statuses.removeAll()
    }

    nonisolated func stopAllSynchronously() {}

    func status(for ruleId: UUID) async -> TunnelStatus {
        statuses[ruleId] ?? .stopped
    }

    func allStatuses() async -> [UUID: TunnelStatus] {
        statuses
    }
}

private struct MockKeyGenerator: SSHKeyGeneratorProtocol {
    func generateKeyPair(label: String, type: String, destinationDirectory: URL, passphrase: String?) async throws -> SSHKeyEntry {
        SSHKeyEntry(
            label: label,
            privateKeyPath: destinationDirectory.appendingPathComponent(label).path,
            publicKeyContent: "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIMockKey \(label)",
            keyType: type,
            fingerprint: "SHA256:mockfingerprint"
        )
    }

    func inspectPublicKey(at privateKeyPath: String) async throws -> (publicKey: String, fingerprint: String, keyType: String) {
        ("ssh-ed25519 AAAAC3Mock", "SHA256:mock", "ed25519")
    }
}

// MARK: - Test Suite

@MainActor
final class TermFlowUITests: XCTestCase {

    private func makeIsolatedWorkspace() -> (AppWorkspaceViewModel, URL) {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("TermFlowUITests-\(UUID().uuidString)", isDirectory: true)
        let vault = VaultStore(
            dataDirectory: tempDir,
            secrets: InMemorySecretStore(),
            seedSampleDataIfEmpty: true
        )
        let services = TermFlowServices(
            launchBuilder: MockLaunchBuilder(),
            sftp: MockSFTPService(),
            portForwards: MockPortForwardService(),
            keyGenerator: MockKeyGenerator(),
            knownHosts: KnownHostsManager(fileURL: tempDir.appendingPathComponent("known_hosts"))
        )
        return (AppWorkspaceViewModel(vault: vault, services: services), tempDir)
    }

    // MARK: - 1. Titlebar & Window Layout Metrics

    func testTitlebarLayoutConstantsMeetMacOSStandards() {
        XCTAssertGreaterThanOrEqual(WindowChromeMetrics.dragRegionMinWidth, 96, "Draggable region must be at least 96pt wide")
        XCTAssertEqual(WindowChromeMetrics.titlebarHeight, 42)
        XCTAssertEqual(WindowChromeMetrics.trafficLightCenterY, WindowChromeMetrics.titlebarHeight / 2.0, accuracy: 0.5)
        XCTAssertGreaterThanOrEqual(WindowChromeMetrics.trafficLightsLeadingInset, 72)
    }

    func testAllSevenThemesProduceValidChromePalettesAndSwiftTermColors() {
        XCTAssertEqual(ThemeCatalog.all.count, 7)
        for theme in ThemeCatalog.all {
            let palette = AppChromePalette(theme: theme)
            XCTAssertEqual(palette.isDark, theme.isDark)
            XCTAssertEqual(theme.ansiPaletteHex.count, 16)
            for hex in theme.ansiPaletteHex {
                _ = HexColorParser.swiftTermColor(hex)
            }
        }
        let light = AppChromePalette(theme: ThemeCatalog.theme(id: "clean-light"))
        XCTAssertFalse(light.isDark)
    }

    // MARK: - 2. Workspace Tabs, Split Panes & Config Resolution

    func testTabAndSplitPaneManagementLifecycle() {
        let (workspace, tempDir) = makeIsolatedWorkspace()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let tab = workspace.openLocalShell(title: "Zsh")
        XCTAssertEqual(workspace.tabs.count, 1)
        XCTAssertEqual(workspace.destination, .terminal(tabId: tab.id))
        let originalPaneId = tab.activePaneId

        // Horizontal split
        let secondPaneId = workspace.splitActivePane(axis: .horizontal)
        XCTAssertNotNil(secondPaneId)
        XCTAssertEqual(workspace.tabs[0].rootNode.allPaneIds.count, 2)
        XCTAssertEqual(workspace.tabs[0].activePaneId, secondPaneId)

        // Vertical split
        let thirdPaneId = workspace.splitActivePane(axis: .vertical)
        XCTAssertNotNil(thirdPaneId)
        XCTAssertEqual(workspace.tabs[0].rootNode.allPaneIds.count, 3)

        // Close third pane -> 2 panes left
        workspace.closePane(tabId: tab.id, paneId: thirdPaneId!)
        XCTAssertEqual(workspace.tabs[0].rootNode.allPaneIds.count, 2)

        // Focus original pane and close remaining panes -> closes tab and returns to vaults
        workspace.focusPane(tabId: tab.id, paneId: originalPaneId)
        XCTAssertEqual(workspace.tabs[0].activePaneId, originalPaneId)
        workspace.closeTab(id: tab.id)
        XCTAssertTrue(workspace.tabs.isEmpty)
        XCTAssertEqual(workspace.destination, .vaults)
        XCTAssertTrue(workspace.paneControllers.isEmpty)
    }

    func testSplitPaneNodeEqualizesSpaceAcrossSplitsAndRebalancesOnRemove() throws {
        func axisFractions(
            _ node: SplitPaneNode,
            along axis: SplitAxis,
            span: CGFloat = 1.0
        ) -> [UUID: CGFloat] {
            switch node {
            case .leaf(let id):
                return [id: span]
            case .split(_, let nodeAxis, let first, let second, let ratio):
                if nodeAxis == axis {
                    var result = axisFractions(first, along: axis, span: span * ratio)
                    for (k, v) in axisFractions(second, along: axis, span: span * (1.0 - ratio)) {
                        result[k] = v
                    }
                    return result
                } else {
                    var result = axisFractions(first, along: axis, span: span)
                    for (k, v) in axisFractions(second, along: axis, span: span) {
                        result[k] = v
                    }
                    return result
                }
            }
        }

        let p1 = UUID()
        let p2 = UUID()
        let p3 = UUID()
        let p4 = UUID()
        let p5 = UUID()
        let p6 = UUID()

        // 3-way horizontal split -> 1/3 each
        var tree = SplitPaneNode.leaf(paneId: p1)
            .splitting(targetPaneId: p1, newPaneId: p2, axis: .horizontal)
            .splitting(targetPaneId: p2, newPaneId: p3, axis: .horizontal)
        let fractions3 = axisFractions(tree, along: .horizontal)
        XCTAssertEqual(fractions3[p1] ?? 0, 1.0 / 3.0, accuracy: 0.0001)
        XCTAssertEqual(fractions3[p2] ?? 0, 1.0 / 3.0, accuracy: 0.0001)
        XCTAssertEqual(fractions3[p3] ?? 0, 1.0 / 3.0, accuracy: 0.0001)

        // 4-way horizontal split -> 1/4 each
        tree = tree.splitting(targetPaneId: p3, newPaneId: p4, axis: .horizontal)
        let fractions4 = axisFractions(tree, along: .horizontal)
        for id in [p1, p2, p3, p4] {
            XCTAssertEqual(fractions4[id] ?? 0, 0.25, accuracy: 0.0001)
        }

        // 6-way horizontal split -> 1/6 each (verifies no 0.2...0.8 clamp distorts >4 panes)
        let sixWay = tree
            .splitting(targetPaneId: p4, newPaneId: p5, axis: .horizontal)
            .splitting(targetPaneId: p5, newPaneId: p6, axis: .horizontal)
        let fractions6 = axisFractions(sixWay, along: .horizontal)
        for id in [p1, p2, p3, p4, p5, p6] {
            XCTAssertEqual(fractions6[id] ?? 0, 1.0 / 6.0, accuracy: 0.0001)
        }

        // Removing panes along the same axis rebalances back to 1/3 each, then 1/2 each
        let backTo3 = try XCTUnwrap(tree.removing(paneId: p4))
        let backTo3Fractions = axisFractions(backTo3, along: .horizontal)
        for id in [p1, p2, p3] {
            XCTAssertEqual(backTo3Fractions[id] ?? 0, 1.0 / 3.0, accuracy: 0.0001)
        }

        let backTo2 = try XCTUnwrap(backTo3.removing(paneId: p2))
        let backTo2Fractions = axisFractions(backTo2, along: .horizontal)
        XCTAssertEqual(backTo2Fractions[p1] ?? 0, 0.5, accuracy: 0.0001)
        XCTAssertEqual(backTo2Fractions[p3] ?? 0, 0.5, accuracy: 0.0001)

        // Mixed-axis split: outer horizontal split keeps custom ratio (0.3) while inner vertical splits equalize
        let rootSplitId = UUID()
        let v1 = UUID()
        let v2 = UUID()
        let v3 = UUID()
        let mixed = SplitPaneNode.split(
            id: rootSplitId,
            axis: .horizontal,
            first: .leaf(paneId: p1),
            second: .leaf(paneId: v1),
            ratio: 0.3
        )
        .splitting(targetPaneId: v1, newPaneId: v2, axis: .vertical)
        .splitting(targetPaneId: v2, newPaneId: v3, axis: .vertical)

        guard case .split(_, .horizontal, _, let rightSubtree, let outerRatio) = mixed else {
            return XCTFail("Expected horizontal root split")
        }
        XCTAssertEqual(outerRatio, 0.3, accuracy: 0.0001)
        let verticalFractions = axisFractions(rightSubtree, along: .vertical)
        for id in [v1, v2, v3] {
            XCTAssertEqual(verticalFractions[id] ?? 0, 1.0 / 3.0, accuracy: 0.0001)
        }

        // Removing one vertical pane rebalances vertical subtree to 0.5/0.5 while preserving outer horizontal 0.3
        let afterVerticalRemove = try XCTUnwrap(mixed.removing(paneId: v3))
        guard case .split(_, .horizontal, _, let rightAfterOneRemove, let ratioAfterOneRemove) = afterVerticalRemove else {
            return XCTFail("Expected horizontal root split")
        }
        XCTAssertEqual(ratioAfterOneRemove, 0.3, accuracy: 0.0001)
        let verticalFractions2 = axisFractions(rightAfterOneRemove, along: .vertical)
        XCTAssertEqual(verticalFractions2[v1] ?? 0, 0.5, accuracy: 0.0001)
        XCTAssertEqual(verticalFractions2[v2] ?? 0, 0.5, accuracy: 0.0001)

        // Collapsing the vertical split completely stops propagation at horizontal ancestor and preserves 0.3
        let afterVerticalCollapse = try XCTUnwrap(afterVerticalRemove.removing(paneId: v2))
        guard case .split(_, .horizontal, .leaf(p1), .leaf(v1), let ratioAfterCollapse) = afterVerticalCollapse else {
            return XCTFail("Expected collapsed horizontal root split")
        }
        XCTAssertEqual(ratioAfterCollapse, 0.3, accuracy: 0.0001)
    }

    func testSSHConfigResolutionIncludesJumpHostAndSecrets() throws {
        let (workspace, tempDir) = makeIsolatedWorkspace()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let jumpHost = TermFlowCore.Host(label: "Bastion", hostname: "bastion.example.com", port: 2222, username: "jump")
        workspace.vault.upsertHost(jumpHost)

        let secretKey = "host-pw-test"
        try workspace.vault.secrets.saveSecret("s3cr3t!", forKey: secretKey)
        let targetHost = TermFlowCore.Host(
            label: "Internal DB",
            hostname: "10.0.0.5",
            port: 22,
            username: "admin",
            authMethod: .password,
            passwordSecretId: secretKey,
            jumpHostId: jumpHost.id
        )
        workspace.vault.upsertHost(targetHost)

        let resolved = workspace.resolveSSHConfig(for: targetHost)
        XCTAssertEqual(resolved.jumpHost?.id, jumpHost.id)
        XCTAssertEqual(resolved.password, "s3cr3t!")
    }

    // MARK: - 3. Inline Snippet Popover State & Keyboard Interception

    func testInlineSnippetPopoverTypingNavigationEnterTabEscape() {
        let (workspace, tempDir) = makeIsolatedWorkspace()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let controller = TerminalPaneController(title: "Demo VPS", minQueryLength: 2)
        controller.sessionStatus = .connected
        var sentPayloads: [String] = []
        var usedIds: [UUID] = []
        controller.sendTextToTerminal = { sentPayloads.append($0) }

        let snippets = workspace.vault.snippets
        var settings = workspace.vault.settings
        settings.inlineSnippetsEnabled = true
        settings.inlineSnippetMinChars = 2
        settings.snippetEnterBehavior = .insertAndRun

        // Type 'p' -> below minChars (2), no popup
        XCTAssertFalse(controller.handleKeyEvent(.printable("p"), snippets: snippets, settings: settings, onSnippetUsed: { usedIds.append($0) }))
        XCTAssertFalse(controller.isPopoverVisible)

        // Type 'u' -> query is "pu", popup appears with screenshot parity commands, without explicit selection
        XCTAssertFalse(controller.handleKeyEvent(.printable("u"), snippets: snippets, settings: settings, onSnippetUsed: { usedIds.append($0) }))
        XCTAssertTrue(controller.isPopoverVisible)
        XCTAssertFalse(controller.hasExplicitSelection)
        XCTAssertGreaterThanOrEqual(controller.matches.count, 4)
        XCTAssertEqual(controller.selectedMatchIndex, 0)

        // First Down arrow explicitly selects index 0 and live-previews on screen; second Down moves to index 1; Up returns to index 0
        let firstMatchCmd = controller.matches[0].snippet.command
        let secondMatchCmd = controller.matches[1].snippet.command
        XCTAssertTrue(controller.handleKeyEvent(.downArrow, snippets: snippets, settings: settings, onSnippetUsed: { usedIds.append($0) }))
        XCTAssertTrue(controller.hasExplicitSelection)
        XCTAssertEqual(controller.selectedMatchIndex, 0)
        XCTAssertEqual(controller.tracker.state.currentLine, firstMatchCmd)
        XCTAssertTrue(controller.handleKeyEvent(.downArrow, snippets: snippets, settings: settings, onSnippetUsed: { usedIds.append($0) }))
        XCTAssertEqual(controller.selectedMatchIndex, 1)
        XCTAssertEqual(controller.tracker.state.currentLine, secondMatchCmd)
        XCTAssertTrue(controller.handleKeyEvent(.upArrow, snippets: snippets, settings: settings, onSnippetUsed: { usedIds.append($0) }))
        XCTAssertEqual(controller.selectedMatchIndex, 0)
        XCTAssertEqual(controller.tracker.state.currentLine, firstMatchCmd)

        // Escape restores original typed prefix ("pu"), dismisses popup for the rest of the current line and is intercepted
        XCTAssertTrue(controller.handleKeyEvent(.escape, snippets: snippets, settings: settings, onSnippetUsed: { usedIds.append($0) }))
        XCTAssertFalse(controller.isPopoverVisible)
        XCTAssertFalse(controller.hasExplicitSelection)
        XCTAssertEqual(controller.tracker.state.currentLine, "pu")

        // Continuing to type on the dismissed line does NOT re-activate the popup
        XCTAssertFalse(controller.handleKeyEvent(.printable("s"), snippets: snippets, settings: settings, onSnippetUsed: { usedIds.append($0) }))
        XCTAssertFalse(controller.isPopoverVisible)

        // While dismissed, arrow keys are NOT intercepted
        XCTAssertFalse(controller.handleKeyEvent(.downArrow, snippets: snippets, settings: settings, onSnippetUsed: { usedIds.append($0) }))

        // Pressing Enter starts a new line and re-enables inline matching
        sentPayloads.removeAll()
        XCTAssertFalse(controller.handleKeyEvent(.returnKey, snippets: snippets, settings: settings, onSnippetUsed: { usedIds.append($0) }))
        XCTAssertFalse(controller.handleKeyEvent(.printable("pu"), snippets: snippets, settings: settings, onSnippetUsed: { usedIds.append($0) }))
        XCTAssertTrue(controller.isPopoverVisible)
        XCTAssertFalse(controller.hasExplicitSelection)
        let firstCmd = controller.matches[0].snippet.command

        // Pressing Return WITHOUT explicit selection passes through (returns false), hides popover, injects nothing
        XCTAssertFalse(controller.handleKeyEvent(.returnKey, snippets: snippets, settings: settings, onSnippetUsed: { usedIds.append($0) }))
        XCTAssertFalse(controller.isPopoverVisible)
        XCTAssertTrue(sentPayloads.isEmpty)
        XCTAssertTrue(usedIds.isEmpty)

        // New line + type "pu" + Tab inserts first match WITHOUT explicit selection and WITHOUT newline
        _ = controller.handleKeyEvent(.printable("pu"), snippets: snippets, settings: settings, onSnippetUsed: { usedIds.append($0) })
        XCTAssertTrue(controller.isPopoverVisible)
        XCTAssertFalse(controller.hasExplicitSelection)
        XCTAssertTrue(controller.handleKeyEvent(.tab, snippets: snippets, settings: settings, onSnippetUsed: { usedIds.append($0) }))
        XCTAssertFalse(controller.isPopoverVisible)
        XCTAssertEqual(sentPayloads.last, "\u{7f}\u{7f}\(firstCmd)")
        XCTAssertEqual(usedIds.count, 1)

        // Explicit Down arrow live-previews on screen, then Enter confirms on command line WITHOUT executing (\r)
        controller.tracker.reset()
        sentPayloads.removeAll()
        _ = controller.handleKeyEvent(.printable("pu"), snippets: snippets, settings: settings, onSnippetUsed: { usedIds.append($0) })
        XCTAssertTrue(controller.handleKeyEvent(.downArrow, snippets: snippets, settings: settings, onSnippetUsed: { usedIds.append($0) }))
        XCTAssertTrue(controller.hasExplicitSelection)
        XCTAssertEqual(controller.selectedMatchIndex, 0)
        XCTAssertEqual(sentPayloads.last, "\u{7f}\u{7f}\(firstCmd)")
        let payloadCountAfterPreview = sentPayloads.count
        XCTAssertTrue(controller.handleKeyEvent(.returnKey, snippets: snippets, settings: settings, onSnippetUsed: { usedIds.append($0) }))
        XCTAssertFalse(controller.isPopoverVisible)
        XCTAssertEqual(sentPayloads.count, payloadCountAfterPreview, "Confirming an already-previewed item must not re-send or append \\r")
        XCTAssertEqual(controller.tracker.state.currentLine, firstCmd)
        XCTAssertEqual(usedIds.count, 2)
    }

    func testAlternateScreenAndPasswordPromptSuppressPopoverAndInterception() {
        let (workspace, tempDir) = makeIsolatedWorkspace()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let controller = TerminalPaneController(title: "Demo VPS", minQueryLength: 2)
        let snippets = workspace.vault.snippets
        let settings = workspace.vault.settings

        // Enter alternate screen (vim/htop/tmux)
        controller.syncAlternateScreen(true)
        XCTAssertFalse(controller.handleKeyEvent(.printable("pu"), snippets: snippets, settings: settings, onSnippetUsed: { _ in }))
        XCTAssertFalse(controller.isPopoverVisible)
        XCTAssertFalse(controller.handleKeyEvent(.returnKey, snippets: snippets, settings: settings, onSnippetUsed: { _ in }))

        // Exit alternate screen -> works again
        controller.syncAlternateScreen(false)
        _ = controller.handleKeyEvent(.printable("pu"), snippets: snippets, settings: settings, onSnippetUsed: { _ in })
        XCTAssertTrue(controller.isPopoverVisible)

        // Password prompt detected in terminal output -> immediately hides & suppresses
        controller.observeTerminalOutput("ubuntu@cloud-vps's password: ", snippets: snippets, settings: settings)
        XCTAssertFalse(controller.isPopoverVisible)
        XCTAssertFalse(controller.handleKeyEvent(.printable("pu"), snippets: snippets, settings: settings, onSnippetUsed: { _ in }))
        XCTAssertFalse(controller.isPopoverVisible)
    }

    func testVariablePlaceholderSnippetOpensInlinePromptAndExpands() {
        let controller = TerminalPaneController(title: "Demo VPS", minQueryLength: 2)
        controller.sessionStatus = .connected
        var sentPayloads: [String] = []
        var usedIds: [UUID] = []
        controller.sendTextToTerminal = { sentPayloads.append($0) }

        let templateSnippet = Snippet(
            label: "Docker Tail Logs",
            command: "docker compose logs -f --tail={{lines:100}} {{service}}",
            category: "Docker"
        )
        let settings = AppSettings()

        _ = controller.handleKeyEvent(.printable("dock"), snippets: [templateSnippet], settings: settings, onSnippetUsed: { usedIds.append($0) })
        XCTAssertTrue(controller.isPopoverVisible)
        XCTAssertFalse(controller.hasExplicitSelection)

        // Select item explicitly (live-previews template on command line), then Enter opens variable prompt instead of executing
        XCTAssertTrue(controller.handleKeyEvent(.downArrow, snippets: [templateSnippet], settings: settings, onSnippetUsed: { usedIds.append($0) }))
        XCTAssertTrue(controller.hasExplicitSelection)
        XCTAssertEqual(controller.tracker.state.currentLine, templateSnippet.command)
        XCTAssertTrue(controller.handleKeyEvent(.returnKey, snippets: [templateSnippet], settings: settings, onSnippetUsed: { usedIds.append($0) }))
        XCTAssertFalse(controller.isPopoverVisible)
        XCTAssertNotNil(controller.pendingVariablePrompt)
        XCTAssertEqual(controller.pendingVariablePrompt?.values["lines"], "100")
        XCTAssertEqual(controller.pendingVariablePrompt?.shouldExecute, false)

        controller.updateVariablePromptValue(for: "service", value: "api")
        controller.submitVariablePrompt { usedIds.append($0) }

        XCTAssertNil(controller.pendingVariablePrompt)
        let expectedBackspaces = String(repeating: "\u{7f}", count: templateSnippet.command.count)
        XCTAssertEqual(sentPayloads.last, "\(expectedBackspaces)docker compose logs -f --tail=100 api")
        XCTAssertEqual(usedIds, [templateSnippet.id])
    }

    func testInlineSnippetReturnPassthroughEscapeSuppressionAndShortQueryPrecision() {
        let controller = TerminalPaneController(title: "Local", minQueryLength: 2)
        controller.sessionStatus = .connected
        var sentPayloads: [String] = []
        var usedIds: [UUID] = []
        controller.sendTextToTerminal = { sentPayloads.append($0) }

        let snippets = [
            Snippet(label: "List Open Ports", command: "lsof -i", category: "Net"),
            Snippet(label: "List All Files", command: "ls -la", category: "Files"),
            Snippet(label: "Health Check", command: "curl -sS -o /dev/null https://example.com", category: "Net"),
            Snippet(label: "Pull Service", command: "git pull origin main", category: "Git"),
            Snippet(label: "Docker Live Stats", command: "docker stats --no-stream", category: "Docker")
        ]
        var settings = AppSettings()
        settings.inlineSnippetsEnabled = true
        settings.inlineSnippetMinChars = 2
        settings.snippetEnterBehavior = .insertAndRun

        // 1. Short query "ls" only matches contiguous "ls" snippets, not fuzzy subsequences
        XCTAssertFalse(controller.handleKeyEvent(.printable("ls"), snippets: snippets, settings: settings, onSnippetUsed: { usedIds.append($0) }))
        XCTAssertTrue(controller.isPopoverVisible)
        XCTAssertFalse(controller.hasExplicitSelection)
        XCTAssertEqual(Set(controller.matches.map(\.snippet.command)), ["lsof -i", "ls -la"])

        // 2. Pressing Return without ↑↓ passes through to terminal, hides popover, injects nothing
        XCTAssertFalse(controller.handleKeyEvent(.returnKey, snippets: snippets, settings: settings, onSnippetUsed: { usedIds.append($0) }))
        XCTAssertFalse(controller.isPopoverVisible)
        XCTAssertTrue(sentPayloads.isEmpty)
        XCTAssertTrue(usedIds.isEmpty)

        // 3. Pressing ↓ live-previews index 0, pressing ↓ again live-previews index 1, then Return confirms index 1 on screen (no \r)
        XCTAssertFalse(controller.handleKeyEvent(.printable("ls"), snippets: snippets, settings: settings, onSnippetUsed: { usedIds.append($0) }))
        XCTAssertTrue(controller.isPopoverVisible)
        let secondMatchCommand = controller.matches[1].snippet.command
        XCTAssertTrue(controller.handleKeyEvent(.downArrow, snippets: snippets, settings: settings, onSnippetUsed: { usedIds.append($0) }))
        XCTAssertTrue(controller.hasExplicitSelection)
        XCTAssertEqual(controller.selectedMatchIndex, 0)
        XCTAssertTrue(controller.handleKeyEvent(.downArrow, snippets: snippets, settings: settings, onSnippetUsed: { usedIds.append($0) }))
        XCTAssertEqual(controller.selectedMatchIndex, 1)
        XCTAssertEqual(controller.tracker.state.currentLine, secondMatchCommand)
        XCTAssertTrue(controller.handleKeyEvent(.returnKey, snippets: snippets, settings: settings, onSnippetUsed: { usedIds.append($0) }))
        XCTAssertFalse(controller.isPopoverVisible)
        XCTAssertEqual(controller.tracker.state.currentLine, secondMatchCommand)
        XCTAssertFalse(sentPayloads.last?.hasSuffix("\r") ?? true)
        XCTAssertEqual(usedIds.count, 1)

        // Start a fresh line before testing Esc dismissal
        XCTAssertFalse(controller.handleKeyEvent(.returnKey, snippets: snippets, settings: settings, onSnippetUsed: { usedIds.append($0) }))

        // 4. Pressing Esc dismisses for the rest of the line even when typing " -la"; Return or clear line re-enables
        XCTAssertFalse(controller.handleKeyEvent(.printable("ls"), snippets: snippets, settings: settings, onSnippetUsed: { usedIds.append($0) }))
        XCTAssertTrue(controller.isPopoverVisible)
        XCTAssertTrue(controller.handleKeyEvent(.escape, snippets: snippets, settings: settings, onSnippetUsed: { usedIds.append($0) }))
        XCTAssertFalse(controller.isPopoverVisible)

        XCTAssertFalse(controller.handleKeyEvent(.printable(" -la"), snippets: snippets, settings: settings, onSnippetUsed: { usedIds.append($0) }))
        XCTAssertFalse(controller.isPopoverVisible)

        // Clear line via Ctrl+U restores inline matching
        XCTAssertFalse(controller.handleKeyEvent(.ctrlU, snippets: snippets, settings: settings, onSnippetUsed: { usedIds.append($0) }))
        XCTAssertFalse(controller.handleKeyEvent(.printable("ls"), snippets: snippets, settings: settings, onSnippetUsed: { usedIds.append($0) }))
        XCTAssertTrue(controller.isPopoverVisible)

        // Tab without explicit selection inserts first match without executing
        let firstMatchCommand = controller.matches[0].snippet.command
        XCTAssertFalse(controller.hasExplicitSelection)
        XCTAssertTrue(controller.handleKeyEvent(.tab, snippets: snippets, settings: settings, onSnippetUsed: { usedIds.append($0) }))
        XCTAssertFalse(controller.isPopoverVisible)
        XCTAssertEqual(sentPayloads.last, "\u{7f}\u{7f}\(firstMatchCommand)")
        XCTAssertEqual(usedIds.count, 2)
    }

    func testVariablePromptSnapshotValueUpdateAndCloseNeverForceUnwrapsNilBinding() {
        let controller = TerminalPaneController(title: "VarSafe", minQueryLength: 2)
        controller.sessionStatus = .connected
        var sentPayloads: [String] = []
        controller.sendTextToTerminal = { sentPayloads.append($0) }

        // Updating variable value when pendingVariablePrompt is nil must be a safe no-op
        XCTAssertNil(controller.pendingVariablePrompt)
        controller.updateVariablePromptValue(for: "service", value: "stale-edit")
        XCTAssertNil(controller.pendingVariablePrompt)

        let snippet = Snippet(label: "Restart", command: "systemctl restart {{service:nginx}}", category: "Ops")
        controller.triggerExternalSnippet(snippet, execute: true) { _ in }
        guard let promptSnapshot = controller.pendingVariablePrompt else {
            return XCTFail("Expected pendingVariablePrompt to be set")
        }

        let palette = AppChromePalette(theme: ThemeCatalog.theme(id: "termflow-midnight"))
        let promptView = InlineVariablePromptView(
            prompt: promptSnapshot,
            palette: palette,
            onValueChange: { name, value in
                controller.updateVariablePromptValue(for: name, value: value)
            },
            onSubmit: { execute in
                controller.submitVariablePrompt(executeOverride: execute) { _ in }
            },
            onCancel: {
                controller.cancelVariablePrompt()
            }
        )

        // Mount in a real NSHostingView, mutate value, close prompt (setting pendingVariablePrompt = nil),
        // and force a layout pass to verify no BindingOperations.ForceUnwrapping crash can occur.
        let hostingView = NSHostingView(rootView: promptView)
        hostingView.frame = NSRect(x: 0, y: 0, width: 520, height: 320)
        hostingView.layoutSubtreeIfNeeded()

        controller.updateVariablePromptValue(for: "service", value: "caddy")
        XCTAssertEqual(controller.pendingVariablePrompt?.values["service"], "caddy")

        controller.cancelVariablePrompt()
        XCTAssertNil(controller.pendingVariablePrompt)
        XCTAssertTrue(sentPayloads.isEmpty)

        // Late callback after dismissal + layout pass must remain completely safe
        controller.updateVariablePromptValue(for: "service", value: "after-cancel")
        hostingView.layoutSubtreeIfNeeded()
        XCTAssertNil(controller.pendingVariablePrompt)
    }

    func testMultiPaneVariablePromptMountsAtWorkspaceOverlayAndSurvivesClosingSiblingPanes() {
        let (workspace, tempDir) = makeIsolatedWorkspace()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let tab = workspace.openLocalShell()
        let firstPaneId = tab.activePaneId
        guard let secondPaneId = workspace.splitActivePane(axis: .horizontal),
              let thirdPaneId = workspace.splitActivePane(axis: .horizontal),
              let firstController = workspace.paneControllers[firstPaneId]
        else {
            return XCTFail("Expected multi-pane split setup to succeed")
        }

        workspace.focusPane(tabId: tab.id, paneId: firstPaneId)
        firstController.sessionStatus = .connected

        let snippet = Snippet(
            label: "Docker Buildx ARM64",
            command: "docker buildx build --platform linux/arm64 -t {{image}}:{{tag:latest}} .",
            category: "Docker"
        )
        workspace.runSnippetInActiveTerminal(snippet, execute: true)
        XCTAssertNotNil(firstController.pendingVariablePrompt)

        let palette = AppChromePalette(theme: ThemeCatalog.theme(id: "termflow-midnight"))
        guard let currentTab = workspace.tabs.first(where: { $0.id == tab.id }) else {
            return XCTFail("Expected active terminal tab")
        }
        let hostingView = NSHostingView(
            rootView: TerminalWorkspaceView(
                tab: currentTab,
                workspace: workspace,
                palette: palette,
                isTabVisible: true
            )
        )
        hostingView.frame = NSRect(x: 0, y: 0, width: 960, height: 600)
        hostingView.layoutSubtreeIfNeeded()

        // Closing sibling panes while the variable prompt is open and then dismissing must remain safe
        workspace.closePane(tabId: tab.id, paneId: thirdPaneId)
        workspace.closePane(tabId: tab.id, paneId: secondPaneId)
        hostingView.layoutSubtreeIfNeeded()
        XCTAssertNotNil(firstController.pendingVariablePrompt)

        firstController.cancelVariablePrompt()
        hostingView.layoutSubtreeIfNeeded()
        XCTAssertNil(firstController.pendingVariablePrompt)

        // Closing a pane while its variable prompt is active must clear pending state
        firstController.triggerExternalSnippet(snippet, execute: true) { _ in }
        XCTAssertNotNil(firstController.pendingVariablePrompt)
        workspace.closePane(tabId: tab.id, paneId: firstPaneId)
        XCTAssertNil(firstController.pendingVariablePrompt)
    }

    // MARK: - 4. Command Palette & Demo Launch Mode

    func testCommandPaletteFindsHostsSnippetsAndActions() {
        let (workspace, tempDir) = makeIsolatedWorkspace()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let demoResults = workspace.searchCommandPalette(query: "demo cloud")
        XCTAssertTrue(demoResults.contains(where: { item in
            if case .connectHost(let h) = item.kind { return h.label.contains("Demo Cloud") }
            return false
        }))

        let snippetResults = workspace.searchCommandPalette(query: "docker pull")
        XCTAssertTrue(snippetResults.contains(where: { item in
            if case .runSnippet(let s) = item.kind { return s.command.contains("docker pull") }
            return false
        }))
    }

    func testLaunchEnvironmentTerminalSnippetDemoMode() {
        let (workspace, tempDir) = makeIsolatedWorkspace()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        workspace.applyLaunchEnvironmentIfNeeded(environment: ["TERMFLOW_INITIAL_VIEW": "terminal-snippet-demo"])
        XCTAssertEqual(workspace.tabs.count, 1)
        XCTAssertEqual(workspace.tabs[0].title, "Demo VPS")
        let pane = workspace.activePaneController
        XCTAssertNotNil(pane)
        XCTAssertTrue(pane?.isPopoverVisible == true)
        XCTAssertGreaterThanOrEqual(pane?.matches.count ?? 0, 4)
    }

    func testPortForwardToggleUpdatesLiveStatus() async {
        let (workspace, tempDir) = makeIsolatedWorkspace()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        guard let rule = workspace.vault.portForwards.first else {
            return XCTFail("Expected seeded port forward rule")
        }

        await workspace.toggleTunnel(rule)
        XCTAssertEqual(workspace.tunnelStatuses[rule.id], .running(pid: 4242))

        await workspace.toggleTunnel(rule)
        XCTAssertEqual(workspace.tunnelStatuses[rule.id], .stopped)
    }

    // MARK: - 5. Round 2 Regressions (Tab Status Reactivity & Locale-Safe Port Formatting)

    func testTabSessionStatusChangePropagatesReactively() {
        let (workspace, tempDir) = makeIsolatedWorkspace()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let tab = workspace.openLocalShell(title: "Demo VPS")
        guard let controller = workspace.paneControllers[tab.activePaneId] else {
            return XCTFail("Expected pane controller for tab")
        }

        XCTAssertEqual(workspace.tabStatus(for: tab), .connecting)

        var notifications = 0
        let cancellable = workspace.objectWillChange.sink { _ in
            notifications += 1
        }
        defer { cancellable.cancel() }

        controller.sessionStatus = .connected
        XCTAssertEqual(workspace.tabStatus(for: tab), .connected)
        XCTAssertGreaterThanOrEqual(notifications, 1)

        controller.sessionStatus = .disconnected(exitCode: 0)
        XCTAssertEqual(workspace.tabStatus(for: tab), .disconnected(exitCode: 0))
        XCTAssertGreaterThanOrEqual(notifications, 2)

        controller.sessionStatus = .failed("Connection refused")
        XCTAssertEqual(workspace.tabStatus(for: tab), .failed("Connection refused"))
        XCTAssertGreaterThanOrEqual(notifications, 3)
    }

    func testPortFormattingNeverInsertsThousandsCommas() {
        let bastion = TermFlowCore.Host(
            label: "Jump Bastion",
            hostname: "bastion.example.com",
            port: 2222,
            username: "ops"
        )
        let endpoint = TermFlowFormatting.hostEndpoint(bastion)
        XCTAssertEqual(endpoint, "ops@bastion.example.com:2222")
        XCTAssertFalse(endpoint.contains(","))

        let highPortHost = TermFlowCore.Host(
            label: "High Port",
            hostname: "10.0.0.10",
            port: 15432,
            username: "admin"
        )
        let highEndpoint = TermFlowFormatting.hostEndpoint(highPortHost)
        XCTAssertEqual(highEndpoint, "admin@10.0.0.10:15432")
        XCTAssertFalse(highEndpoint.contains(","))

        let tunnel = PortForwardRule(
            label: "Postgres",
            hostId: bastion.id,
            direction: .local,
            bindAddress: "127.0.0.1",
            localPort: 15432,
            remoteHost: "127.0.0.1",
            remotePort: 5432
        )
        let summary = TermFlowFormatting.portMapping(tunnel)
        XCTAssertEqual(summary, "127.0.0.1:15432 → 127.0.0.1:5432")
        XCTAssertFalse(summary.contains(","))
    }

    // MARK: - 6. Flat Button Style & Simplified Chinese Localization

    func testFlatButtonStyleAndSimplifiedChineseSidebarTitles() {
        let style: TermFlowFlatButtonStyle = .termFlowFlat
        XCTAssertNotNil(style)

        XCTAssertEqual(VaultSidebarSection.hosts.title, "主机")
        XCTAssertEqual(VaultSidebarSection.snippets.title, "代码片段")
        XCTAssertEqual(VaultSidebarSection.keychain.title, "密钥管理")
        XCTAssertEqual(VaultSidebarSection.portForwarding.title, "端口转发")
        XCTAssertEqual(VaultSidebarSection.knownHosts.title, "已知主机")
        XCTAssertEqual(VaultSidebarSection.settings.title, "设置")

        let (workspace, tempDir) = makeIsolatedWorkspace()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let localShellItems = workspace.searchCommandPalette(query: "本地终端")
        XCTAssertTrue(localShellItems.contains(where: { item in
            if case .newLocalShell = item.kind { return item.title == "新建本地终端" && item.category == "操作" }
            return false
        }))
    }

    // MARK: - 7. SFTPController, Tunnel Re-entrancy, Cascade Delete & Overlay Isolation

    func testSFTPControllerResetsRemoteStateOnHostSwitchAndBlocksWhileTransferInFlight() async {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("TermFlowUITests-SFTP-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let hostA = TermFlowCore.Host(label: "Host A", hostname: "10.0.0.1", username: "ops")
        let hostB = TermFlowCore.Host(label: "Host B", hostname: "10.0.0.2", username: "ops")
        let sftpMock = ControllableSFTPService()

        let controller = SFTPController(
            sftpService: sftpMock,
            initialHostId: hostA.id,
            hostResolver: { id in
                if id == hostA.id { return hostA }
                if id == hostB.id { return hostB }
                return nil
            },
            configResolver: { SSHResolvedConfig(host: $0) }
        )

        controller.connectAndLoadRemote(path: "/etc")
        for _ in 0..<20 where !controller.isRemoteConnected {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertTrue(controller.isRemoteConnected)
        XCTAssertEqual(controller.remotePath, "/etc")
        XCTAssertEqual(controller.remoteEntries.count, 1)
        controller.selectedRemoteId = controller.remoteEntries.first?.id
        controller.renameTarget = controller.remoteEntries.first?.entry

        // Start an in-flight upload -> switching host must be rejected
        let dummyFile = tempDir.appendingPathComponent("upload.txt")
        controller.enqueueUploads([dummyFile])
        await sftpMock.waitUntilUploadStarted()

        XCTAssertTrue(controller.isTransferInFlight)
        XCTAssertFalse(controller.selectHost(hostB.id))
        XCTAssertEqual(controller.selectedHostId, hostA.id)

        // Complete upload -> switching host now succeeds and resets remote state
        await sftpMock.finishUpload()
        for _ in 0..<20 where controller.isTransferInFlight {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertFalse(controller.isTransferInFlight)
        XCTAssertTrue(controller.selectHost(hostB.id))
        XCTAssertEqual(controller.selectedHostId, hostB.id)
        XCTAssertFalse(controller.isRemoteConnected)
        XCTAssertEqual(controller.remotePath, ".")
        XCTAssertTrue(controller.remoteEntries.isEmpty)
        XCTAssertNil(controller.selectedRemoteId)
        XCTAssertNil(controller.renameTarget)
    }

    func testToggleTunnelPreventsReentrancyWhileStarting() async {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("TermFlowUITests-Tunnel-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let vault = VaultStore(dataDirectory: tempDir, secrets: InMemorySecretStore(), seedSampleDataIfEmpty: true)
        let pfMock = MockPortForwardService()
        let services = TermFlowServices(
            launchBuilder: MockLaunchBuilder(),
            sftp: MockSFTPService(),
            portForwards: pfMock,
            keyGenerator: MockKeyGenerator(),
            knownHosts: KnownHostsManager(fileURL: tempDir.appendingPathComponent("known_hosts"))
        )
        let workspace = AppWorkspaceViewModel(vault: vault, services: services)

        guard let rule = workspace.vault.portForwards.first else {
            return XCTFail("Expected seeded port forward rule")
        }

        workspace.tunnelStatuses[rule.id] = .starting
        await workspace.toggleTunnel(rule)
        let startCount = await pfMock.startCallCount
        XCTAssertEqual(startCount, 0, "toggleTunnel must ignore re-entrant calls while status is .starting")
        XCTAssertEqual(workspace.tunnelStatuses[rule.id], .starting)
    }

    func testDeleteHostStopsAssociatedTunnelsAndClearsStatuses() async {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("TermFlowUITests-DelHost-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let vault = VaultStore(dataDirectory: tempDir, secrets: InMemorySecretStore(), seedSampleDataIfEmpty: true)
        let pfMock = MockPortForwardService()
        let services = TermFlowServices(
            launchBuilder: MockLaunchBuilder(),
            sftp: MockSFTPService(),
            portForwards: pfMock,
            keyGenerator: MockKeyGenerator(),
            knownHosts: KnownHostsManager(fileURL: tempDir.appendingPathComponent("known_hosts"))
        )
        let workspace = AppWorkspaceViewModel(vault: vault, services: services)

        guard let rule = workspace.vault.portForwards.first else {
            return XCTFail("Expected seeded port forward rule")
        }

        await workspace.toggleTunnel(rule)
        XCTAssertEqual(workspace.tunnelStatuses[rule.id], .running(pid: 4242))

        await workspace.deleteHost(id: rule.hostId)
        let stoppedIds = await pfMock.stoppedRuleIds
        XCTAssertTrue(stoppedIds.contains(rule.id))
        XCTAssertNil(workspace.tunnelStatuses[rule.id])
        XCTAssertFalse(workspace.vault.hosts.contains(where: { $0.id == rule.hostId }))
    }

    func testTerminalPaneControllerOverlayUpdatesDoNotTriggerControllerObjectWillChange() {
        let controller = TerminalPaneController(title: "PerfTest", minQueryLength: 2)
        var controllerChanges = 0
        var overlayChanges = 0

        let c1 = controller.objectWillChange.sink { _ in controllerChanges += 1 }
        let c2 = controller.overlayState.objectWillChange.sink { _ in overlayChanges += 1 }
        defer {
            c1.cancel()
            c2.cancel()
        }

        let sample = Snippet(label: "Docker PS", command: "docker ps", category: "Docker")
        let match = SnippetMatch(snippet: sample, score: 90, commandMatchRanges: [], labelMatchRanges: [])

        controller.cursorAnchorPoint = CGPoint(x: 120, y: 240)
        controller.cursorCellHeight = 20
        controller.matches = [match]
        controller.selectedMatchIndex = 0
        controller.isPopoverVisible = true

        XCTAssertEqual(controllerChanges, 0, "Updating overlay state must not trigger TerminalPaneController.objectWillChange")
        XCTAssertGreaterThanOrEqual(overlayChanges, 5, "Updating overlay state must notify overlayState subscribers")
    }

    // MARK: - 8. Pre-Release P0/P1 Regressions

    func testSFTPEditorCrossHostRacePreventsStaleSheetAndWrongHostWrite() async {
        let hostA = TermFlowCore.Host(label: "Host A", hostname: "10.0.1.1", username: "ops")
        let hostB = TermFlowCore.Host(label: "Host B", hostname: "10.0.1.2", username: "ops")
        let entry = SFTPEntry(name: "nginx.conf", fullPath: "/etc/nginx/nginx.conf", isDirectory: false, size: 64, permissions: "-rw-r--r--")
        let sftpMock = EditorRaceSFTPService()

        let controller = SFTPController(
            sftpService: sftpMock,
            initialHostId: hostA.id,
            hostResolver: { id in
                if id == hostA.id { return hostA }
                if id == hostB.id { return hostB }
                return nil
            },
            configResolver: { SSHResolvedConfig(host: $0) }
        )

        // Start reading on Host A (suspended)
        controller.openQuickEditor(entry)
        await sftpMock.waitUntilReadStarted()
        XCTAssertTrue(controller.isReadingEditor)

        // Switch to Host B while Host A's read is still in-flight
        XCTAssertTrue(controller.selectHost(hostB.id))
        XCTAssertEqual(controller.selectedHostId, hostB.id)
        XCTAssertFalse(controller.isReadingEditor)

        // Complete Host A's stale read -> must NOT open editor or bind session
        await sftpMock.finishRead(with: "server { listen 80; }")
        for _ in 0..<10 {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertNil(controller.editorTarget)
        XCTAssertNil(controller.editorSession)

        // Attempting to save must write 0 times to Host B
        controller.saveEditorContent()
        try? await Task.sleep(nanoseconds: 20_000_000)
        let writesAfterRace = await sftpMock.recordedWrites
        XCTAssertEqual(writesAfterRace.filter { $0.hostId == hostB.id }.count, 0)

        // Normal flow on Host A: open, edit, save -> writes to Host A only
        XCTAssertTrue(controller.selectHost(hostA.id))
        controller.openQuickEditor(entry)
        await sftpMock.waitUntilReadStarted()
        await sftpMock.finishRead(with: "original content")
        for _ in 0..<20 where controller.editorTarget == nil {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(controller.editorTarget?.id, entry.id)
        XCTAssertEqual(controller.editorSession?.hostId, hostA.id)

        controller.editorContent = "updated content"
        controller.saveEditorContent()
        for _ in 0..<20 where controller.isSavingEditor || controller.editorTarget != nil {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }

        let finalWrites = await sftpMock.recordedWrites
        XCTAssertEqual(finalWrites.count, 1)
        XCTAssertEqual(finalWrites.first?.hostId, hostA.id)
        XCTAssertEqual(finalWrites.first?.content, "updated content")
        XCTAssertEqual(finalWrites.filter { $0.hostId == hostB.id }.count, 0)
    }

    func testSSHConfigResolutionIncludesDualCredentialsForTargetAndJumpHost() throws {
        let (workspace, tempDir) = makeIsolatedWorkspace()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let jumpPassphraseSecretId = "key-passphrase-jump-test"
        try workspace.vault.secrets.saveSecret("jump-passphrase-123", forKey: jumpPassphraseSecretId)
        let jumpKey = SSHKeyEntry(
            label: "Bastion Key",
            privateKeyPath: "/tmp/bastion_id_ed25519",
            publicKeyContent: "ssh-ed25519 AAAA",
            keyType: "ed25519",
            passphraseSecretId: jumpPassphraseSecretId
        )
        workspace.vault.upsertKey(jumpKey)

        let jumpHost = TermFlowCore.Host(
            label: "Bastion",
            hostname: "bastion.example.com",
            port: 2222,
            username: "jumpuser",
            authMethod: .privateKey,
            keyId: jumpKey.id
        )
        workspace.vault.upsertHost(jumpHost)

        let targetPasswordSecretId = "host-pw-target-test"
        try workspace.vault.secrets.saveSecret("target-secret-456", forKey: targetPasswordSecretId)
        let targetHost = TermFlowCore.Host(
            label: "Private DB",
            hostname: "10.20.0.8",
            port: 22,
            username: "dbadmin",
            authMethod: .password,
            passwordSecretId: targetPasswordSecretId,
            jumpHostId: jumpHost.id
        )
        workspace.vault.upsertHost(targetHost)

        let resolved = workspace.resolveSSHConfig(for: targetHost)
        XCTAssertEqual(resolved.password, "target-secret-456")
        XCTAssertEqual(resolved.jumpHost?.id, jumpHost.id)
        XCTAssertEqual(resolved.jump?.host.id, jumpHost.id)
        XCTAssertEqual(resolved.jump?.privateKeyPath, "/tmp/bastion_id_ed25519")
        XCTAssertEqual(resolved.jump?.passphrase, "jump-passphrase-123")
        XCTAssertNil(resolved.jump?.password)
    }

    func testReconnectAndSplitReadLatestHostConfigAndRejectDeletedHost() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("TermFlowUITests-Reconnect-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let vault = VaultStore(dataDirectory: tempDir, secrets: InMemorySecretStore(), seedSampleDataIfEmpty: false)
        let builder = RecordingLaunchBuilder()
        let services = TermFlowServices(
            launchBuilder: builder,
            sftp: MockSFTPService(),
            portForwards: MockPortForwardService(),
            keyGenerator: MockKeyGenerator(),
            knownHosts: KnownHostsManager(fileURL: tempDir.appendingPathComponent("known_hosts"))
        )
        let workspace = AppWorkspaceViewModel(vault: vault, services: services)

        let pwKey = "host-pw-live"
        try vault.secrets.saveSecret("old-pw", forKey: pwKey)
        var host = TermFlowCore.Host(
            label: "Prod",
            hostname: "10.0.0.9",
            port: 22,
            username: "ops",
            authMethod: .password,
            passwordSecretId: pwKey
        )
        vault.upsertHost(host)

        let tab = workspace.connectToHost(host)
        guard let originalPane = workspace.paneControllers[tab.activePaneId] else {
            return XCTFail("Expected pane controller")
        }
        let view = TermFlowSwiftTermView(
            frame: NSRect(x: 0, y: 0, width: 800, height: 600),
            controller: originalPane,
            workspace: workspace
        )
        defer { view.shutdownCleanly() }

        view.launchBackingProcess(forceRestart: false)
        XCTAssertEqual(builder.lastSSHConfig?.host.port, 22)
        XCTAssertEqual(builder.lastSSHConfig?.password, "old-pw")

        // Mutate host port & password in vault
        host.port = 2222
        try vault.secrets.saveSecret("new-pw", forKey: pwKey)
        vault.upsertHost(host)

        // Reconnect original pane -> must pick up latest port & password
        originalPane.reconnect()
        XCTAssertEqual(builder.lastSSHConfig?.host.port, 2222)
        XCTAssertEqual(builder.lastSSHConfig?.password, "new-pw")

        // Split active pane -> new pane must pick up latest port & password
        guard let splitPaneId = workspace.splitActivePane(axis: .horizontal),
              let splitPane = workspace.paneControllers[splitPaneId] else {
            return XCTFail("Expected split pane")
        }
        XCTAssertEqual(splitPane.resolvedConfig?.host.port, 2222)
        XCTAssertEqual(splitPane.resolvedConfig?.password, "new-pw")

        // Delete host -> reconnect & split launch must fail instead of falling back to local shell
        await workspace.deleteHost(id: host.id)
        let localCallsBefore = builder.localShellCallCount

        originalPane.reconnect()
        if case .failed = originalPane.sessionStatus {
            // Expected
        } else {
            XCTFail("Expected .failed status when reconnecting deleted host, got \(originalPane.sessionStatus)")
        }

        guard let deletedSplitId = workspace.splitActivePane(axis: .vertical),
              let deletedSplitPane = workspace.paneControllers[deletedSplitId] else {
            return XCTFail("Expected split pane for deleted host")
        }
        let deletedSplitView = TermFlowSwiftTermView(
            frame: NSRect(x: 0, y: 0, width: 800, height: 600),
            controller: deletedSplitPane,
            workspace: workspace
        )
        defer { deletedSplitView.shutdownCleanly() }
        deletedSplitView.launchBackingProcess(forceRestart: false)
        if case .failed = deletedSplitPane.sessionStatus {
            // Expected
        } else {
            XCTFail("Expected .failed status when splitting deleted host, got \(deletedSplitPane.sessionStatus)")
        }
        XCTAssertEqual(builder.localShellCallCount, localCallsBefore, "Deleted host must never fall back to local shell")
    }

    func testHostEditorPreservesSortOrderAndBlocksOnSecretSaveFailure() throws {
        let (workspace, tempDir) = makeIsolatedWorkspace()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let existing = TermFlowCore.Host(
            label: "Ordered Host",
            hostname: "10.0.0.20",
            port: 22,
            username: "admin",
            authMethod: .sshAgent,
            sortOrder: 3
        )
        workspace.vault.upsertHost(existing)

        // Secret write failure throws and must not mutate vault.hosts
        let failingSecrets = FailingSecretStore()
        XCTAssertThrowsError(try HostEditorSheet.buildSavedHost(
            existingHost: existing,
            label: "Ordered Host Updated",
            hostname: "10.0.0.20",
            portText: "2222",
            username: "admin",
            authMethod: .password,
            keyId: nil,
            passwordInput: "my-secret",
            groupId: nil,
            jumpHostId: nil,
            tagsText: "",
            startupSnippet: "",
            themeId: "",
            keepAliveText: "30",
            compression: false,
            isFavorite: false,
            notes: "",
            secrets: failingSecrets
        )) { error in
            guard case HostEditorError.secretSaveFailed = error else {
                return XCTFail("Expected secretSaveFailed, got \(error)")
            }
        }
        XCTAssertEqual(workspace.vault.hosts.first(where: { $0.id == existing.id })?.port, 22)

        // Successful edit preserves sortOrder
        let saved = try HostEditorSheet.buildSavedHost(
            existingHost: existing,
            label: "Ordered Host Renamed",
            hostname: "10.0.0.20",
            portText: "2222",
            username: "admin",
            authMethod: .password,
            keyId: nil,
            passwordInput: "good-secret",
            groupId: nil,
            jumpHostId: nil,
            tagsText: "prod",
            startupSnippet: "",
            themeId: "",
            keepAliveText: "30",
            compression: false,
            isFavorite: true,
            notes: "edited",
            secrets: workspace.vault.secrets
        )
        XCTAssertEqual(saved.sortOrder, 3)
        XCTAssertEqual(saved.port, 2222)
        XCTAssertNotNil(saved.passwordSecretId)
    }

    func testHostEditorLoadsExistingPasswordAndSkipsRedundantSecretWrite() throws {
        let (workspace, tempDir) = makeIsolatedWorkspace()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let secretKey = "host-password-existing"
        try workspace.vault.secrets.saveSecret("P@ss0O1lI!", forKey: secretKey)
        let host = TermFlowCore.Host(
            label: "Prod DB",
            hostname: "10.0.0.50",
            port: 22,
            username: "root",
            authMethod: .password,
            passwordSecretId: secretKey
        )
        workspace.vault.upsertHost(host)

        // 1. Existing password host loads stored secret for reveal/copy
        XCTAssertEqual(
            HostEditorSheet.loadExistingPassword(for: host, secrets: workspace.vault.secrets),
            .loaded("P@ss0O1lI!")
        )

        // 2. Saving with unchanged loaded password must not rewrite secret store
        let unchanged = try HostEditorSheet.buildSavedHost(
            existingHost: host,
            label: "Prod DB Renamed",
            hostname: "10.0.0.50",
            portText: "22",
            username: "root",
            authMethod: .password,
            keyId: nil,
            passwordInput: "P@ss0O1lI!",
            originalLoadedPassword: "P@ss0O1lI!",
            groupId: nil,
            jumpHostId: nil,
            tagsText: "",
            startupSnippet: "",
            themeId: "",
            keepAliveText: "30",
            compression: false,
            isFavorite: false,
            notes: "renamed only",
            secrets: FailingSecretStore()
        )
        XCTAssertEqual(unchanged.passwordSecretId, secretKey)
        XCTAssertEqual(try workspace.vault.secrets.loadSecret(forKey: secretKey), "P@ss0O1lI!")

        // 3. Modifying password writes new secret
        let updated = try HostEditorSheet.buildSavedHost(
            existingHost: host,
            label: "Prod DB Renamed",
            hostname: "10.0.0.50",
            portText: "22",
            username: "root",
            authMethod: .password,
            keyId: nil,
            passwordInput: "NewPass#99",
            originalLoadedPassword: "P@ss0O1lI!",
            groupId: nil,
            jumpHostId: nil,
            tagsText: "",
            startupSnippet: "",
            themeId: "",
            keepAliveText: "30",
            compression: false,
            isFavorite: false,
            notes: "",
            secrets: workspace.vault.secrets
        )
        XCTAssertEqual(updated.passwordSecretId, secretKey)
        XCTAssertEqual(try workspace.vault.secrets.loadSecret(forKey: secretKey), "NewPass#99")

        // 4. Missing or failing secret read returns .unavailable and non-password returns .none
        let missingHost = TermFlowCore.Host(
            label: "Missing Secret",
            hostname: "10.0.0.51",
            port: 22,
            username: "root",
            authMethod: .password,
            passwordSecretId: "non-existent-key"
        )
        XCTAssertEqual(
            HostEditorSheet.loadExistingPassword(for: missingHost, secrets: workspace.vault.secrets),
            .unavailable
        )
        let agentHost = TermFlowCore.Host(
            label: "Agent Host",
            hostname: "10.0.0.52",
            port: 22,
            username: "root",
            authMethod: .sshAgent
        )
        XCTAssertEqual(
            HostEditorSheet.loadExistingPassword(for: agentHost, secrets: workspace.vault.secrets),
            .none
        )
    }

    func testTopOfScreenPasswordPromptSuppressionPendingSnippetFlushPrefixPreservationAndMaxResults10() {
        let (workspace, tempDir) = makeIsolatedWorkspace()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        // 1. Top-of-screen sudo password prompt detection via real TermFlowSwiftTermView
        let pane = TerminalPaneController(title: "Local", minQueryLength: 2)
        let termView = TermFlowSwiftTermView(
            frame: NSRect(x: 0, y: 0, width: 800, height: 600),
            controller: pane,
            workspace: workspace
        )
        defer { termView.shutdownCleanly() }

        termView.feed(text: "sudo ls\r\nPassword: ")
        termView.processOutputNowForTesting()
        XCTAssertTrue(pane.tracker.state.isPasswordPrompt, "Password prompt on row 2 of empty screen must be detected")
        XCTAssertFalse(pane.handleKeyEvent(
            .printable("pu"),
            snippets: workspace.vault.snippets,
            settings: workspace.vault.settings,
            onSnippetUsed: { _ in }
        ))
        XCTAssertFalse(pane.isPopoverVisible, "Inline snippet popover must be suppressed during password prompt")

        // 2. Running snippet with no open tabs queues delivery until terminal is ready and records usage once
        XCTAssertTrue(workspace.tabs.isEmpty)
        let snippet = Snippet(label: "Check Disk", command: "df -h", category: "System")
        workspace.vault.upsertSnippet(snippet)
        let initialUsage = workspace.vault.snippets.first(where: { $0.id == snippet.id })?.usageCount ?? 0

        workspace.runSnippetInActiveTerminal(snippet, execute: true)
        XCTAssertEqual(workspace.tabs.count, 1)
        guard let newPane = workspace.activePaneController else {
            return XCTFail("Expected newly opened local shell pane")
        }
        XCTAssertTrue(newPane.hasPendingInjection)
        XCTAssertEqual(
            workspace.vault.snippets.first(where: { $0.id == snippet.id })?.usageCount,
            initialUsage,
            "Usage count must not increment before snippet is delivered"
        )

        var delivered: [String] = []
        newPane.sendTextToTerminal = { delivered.append($0) }
        newPane.sessionStatus = .connected
        newPane.flushPendingInjectionIfReady { workspace.vault.recordSnippetUsage(id: $0) }
        XCTAssertFalse(newPane.hasPendingInjection)
        XCTAssertEqual(delivered, ["df -h\r"])
        XCTAssertEqual(
            workspace.vault.snippets.first(where: { $0.id == snippet.id })?.usageCount,
            initialUsage + 1
        )

        // 3. External variable snippet preserves already typed prefix ("sudo ") without sending backspaces
        let extPane = TerminalPaneController(title: "Ext", minQueryLength: 2)
        extPane.sessionStatus = .connected
        var extSent: [String] = []
        extPane.sendTextToTerminal = { extSent.append($0) }
        extPane.tracker.handleUserInputText("sudo ")
        let varSnippet = Snippet(label: "Restart Service", command: "systemctl restart {{svc}}", category: "Ops")
        extPane.triggerExternalSnippet(varSnippet, execute: true) { _ in }
        XCTAssertNotNil(extPane.pendingVariablePrompt)
        XCTAssertEqual(extPane.pendingVariablePrompt?.replaceTypedPrefix, false)
        extPane.pendingVariablePrompt?.values["svc"] = "nginx"
        extPane.submitVariablePrompt { _ in }
        XCTAssertEqual(extSent.last, "systemctl restart nginx\r")
        XCTAssertFalse(extSent.last?.contains("\u{7f}") ?? true)

        // 4. inlineSnippetMaxResults = 10 matches controller and InlineSnippetPopoverView height
        let twelveSnippets = (1...12).map { i in
            Snippet(label: "Deploy \(i)", command: "deploy-app-\(i) --env prod", category: "Deploy")
        }
        var settings = workspace.vault.settings
        settings.inlineSnippetsEnabled = true
        settings.inlineSnippetMinChars = 2
        settings.inlineSnippetMaxResults = 10

        let maxPane = TerminalPaneController(title: "Max10", minQueryLength: 2)
        _ = maxPane.handleKeyEvent(.printable("deploy"), snippets: twelveSnippets, settings: settings, onSnippetUsed: { _ in })
        XCTAssertEqual(maxPane.matches.count, 10)
        let popover = InlineSnippetPopoverView(
            overlay: maxPane.overlayState,
            enterBehavior: settings.snippetEnterBehavior,
            palette: workspace.palette,
            onSelect: { _, _ in },
            onHover: { _ in }
        )
        let visibleRows = min(10, InlineSnippetPopoverView.maxVisibleRows)
        let expectedHeight = CGFloat(visibleRows) * InlineSnippetPopoverView.rowHeight
            + CGFloat(max(0, visibleRows - 1))
            + InlineSnippetPopoverView.verticalPadding
        XCTAssertEqual(popover.estimatedHeight, expectedHeight)
    }

    func testTerminalPathCompletionDirectoryFirstAndNoFalseSnippetsOrTabTrap() async {
        let controller = TerminalPaneController(title: "Demo", minQueryLength: 2)
        controller.sessionStatus = .connected
        var sentPayloads: [String] = []
        controller.sendTextToTerminal = { sentPayloads.append($0) }

        var recordedHistory: [String] = ["cd test", "cd Service-Backend/", "cd worker-assistant"]
        controller.commandHistoryProvider = { recordedHistory }
        controller.recordCommandHistoryHandler = { cmd in
            recordedHistory.insert(cmd, at: 0)
        }

        let remoteDirs: [String: [SFTPEntry]] = [
            "/": [
                SFTPEntry(name: "boot", fullPath: "/boot", isDirectory: true, size: 4096, permissions: "drwxr-xr-x"),
                SFTPEntry(name: "dev", fullPath: "/dev", isDirectory: true, size: 4096, permissions: "drwxr-xr-x"),
                SFTPEntry(name: "etc", fullPath: "/etc", isDirectory: true, size: 4096, permissions: "drwxr-xr-x"),
                SFTPEntry(name: "home", fullPath: "/home", isDirectory: true, size: 4096, permissions: "drwxr-xr-x"),
                SFTPEntry(name: "mnt", fullPath: "/mnt", isDirectory: true, size: 4096, permissions: "drwxr-xr-x")
            ],
            "/srv/deploy": [
                SFTPEntry(name: "Service-Backend", fullPath: "/srv/deploy/Service-Backend", isDirectory: true, size: 4096, permissions: "drwxr-xr-x"),
                SFTPEntry(name: "Service-Push", fullPath: "/srv/deploy/Service-Push", isDirectory: true, size: 4096, permissions: "drwxr-xr-x"),
                SFTPEntry(name: "Service-arm", fullPath: "/srv/deploy/Service-arm", isDirectory: true, size: 4096, permissions: "drwxr-xr-x"),
                SFTPEntry(name: "release-bundle-1001.zip", fullPath: "/srv/deploy/release-bundle-1001.zip", isDirectory: false, size: 1024, permissions: "-rw-r--r--")
            ]
        ]

        controller.directoryEntriesFetcher = { dir in
            remoteDirs[dir] ?? []
        }

        let snippets = [
            Snippet(label: "Deploy Service", command: "cd /srv/deploy/Service-Backend && git pull && bash deploy.sh"),
            Snippet(label: "Deploy ControlPlane", command: "cd /srv/deploy/ControlPlane && git pull && bash deploy.sh"),
            Snippet(label: "Screen Service", command: "screen -dmS deploy_service_$(date +%s) bash -lc 'cd /srv/deploy/Service-Backend && bash deploy.sh'")
        ]
        var settings = AppSettings()
        settings.inlineSnippetsEnabled = true
        settings.inlineSnippetMinChars = 2
        settings.inlineSnippetMaxResults = 8

        // 1. Prompt observation detects CWD = /srv/deploy and prefetches
        controller.observeTerminalOutput("root@demo-host:/srv/deploy# ", snippets: snippets, settings: settings)
        XCTAssertEqual(controller.tracker.state.currentWorkingDirectory, "/srv/deploy")
        try? await Task.sleep(nanoseconds: 50_000_000)

        // 2. Typing "cd Se" surfaces real remote directories FIRST, followed by matching history
        _ = controller.handleKeyEvent(.printable("cd Se"), snippets: snippets, settings: settings, onSnippetUsed: { _ in })
        XCTAssertTrue(controller.isPopoverVisible)
        XCTAssertGreaterThanOrEqual(controller.completions.count, 3)
        XCTAssertTrue(controller.completions[0].isDirectoryItem)
        XCTAssertEqual(
            Array(controller.completions.prefix(3).map(\.displayText)),
            ["Service-arm", "Service-Backend", "Service-Push"]
        )
        // History items follow directories
        XCTAssertTrue(controller.completions.dropFirst(3).contains(where: {
            if case .history(let cmd) = $0.kind { return cmd == "cd Service-Backend/" }
            return false
        }))

        // 3. Pressing Down live-previews directory incrementally ("rvice-arm/"), Enter confirms without executing (\r)
        XCTAssertTrue(controller.handleKeyEvent(.downArrow, snippets: snippets, settings: settings, onSnippetUsed: { _ in }))
        XCTAssertEqual(sentPayloads.last, "rvice-arm/")
        XCTAssertEqual(controller.tracker.state.currentLine, "cd Service-arm/")
        let countAfterPreview = sentPayloads.count
        XCTAssertTrue(controller.handleKeyEvent(.returnKey, snippets: snippets, settings: settings, onSnippetUsed: { _ in }))
        XCTAssertEqual(sentPayloads.count, countAfterPreview)
        XCTAssertFalse(sentPayloads.last?.hasSuffix("\r") ?? true)

        // 4. Typing exact folder name "cd Service-arm" must NOT pop up unrelated fuzzy snippets or hijack Tab
        controller.tracker.handleEnter()
        _ = controller.handleKeyEvent(.printable("cd Service-arm"), snippets: snippets, settings: settings, onSnippetUsed: { _ in })
        XCTAssertFalse(controller.isPopoverVisible)
        XCTAssertTrue(controller.completions.isEmpty)
        XCTAssertFalse(controller.handleKeyEvent(.tab, snippets: snippets, settings: settings, onSnippetUsed: { _ in }))

        // 5. Typing "cd /" triggers async fetch for "/" and pops up root folders once loaded
        controller.tracker.handleEnter()
        _ = controller.handleKeyEvent(.printable("cd /"), snippets: snippets, settings: settings, onSnippetUsed: { _ in })
        try? await Task.sleep(nanoseconds: 60_000_000)
        XCTAssertTrue(controller.isPopoverVisible)
        XCTAssertEqual(controller.completions.map(\.displayText), ["boot", "dev", "etc", "home", "mnt"])
    }

    // MARK: - 9. Round 2 Pre-Release P0/P1 Regressions

    func testSFTPSameUUIDHostRouteChangeInvalidatesListingAndPreventsWrongHostWrite() async {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("TermFlowUITests-SFTPRoute-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let sftpMock = RouteRecordingSFTPService()
        let vault = VaultStore(dataDirectory: tempDir, secrets: InMemorySecretStore(), seedSampleDataIfEmpty: false)
        var host = TermFlowCore.Host(label: "App Server", hostname: "10.0.1.1", port: 22, username: "ops")
        vault.upsertHost(host)

        let services = TermFlowServices(
            launchBuilder: MockLaunchBuilder(),
            sftp: sftpMock,
            portForwards: MockPortForwardService(),
            keyGenerator: MockKeyGenerator(),
            knownHosts: KnownHostsManager(fileURL: tempDir.appendingPathComponent("known_hosts"))
        )
        let workspace = AppWorkspaceViewModel(vault: vault, services: services)
        let controller = workspace.sftpController
        XCTAssertTrue(controller.selectHost(host.id))

        controller.connectAndLoadRemote(path: "/srv")
        for _ in 0..<25 where !controller.isRemoteConnected {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertTrue(controller.isRemoteConnected)
        XCTAssertEqual(controller.remoteEntries.count, 1)
        let initialIdentity = controller.activeListingIdentity
        XCTAssertEqual(initialIdentity?.hostname, "10.0.1.1")
        guard let entry = controller.remoteEntries.first?.entry else {
            return XCTFail("Expected remote entry")
        }

        // Non-route edits (notes / sortOrder) must NOT clear connected SFTP listing
        host.notes = "updated notes only"
        host.sortOrder = 5
        vault.upsertHost(host)
        controller.reconcileWithVault()
        XCTAssertTrue(controller.isRemoteConnected)
        XCTAssertEqual(controller.remoteEntries.count, 1)

        // Open editor while connected to 10.0.1.1 -> binds EditorSession to 10.0.1.1
        controller.openQuickEditor(entry)
        for _ in 0..<25 where controller.editorTarget == nil {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(controller.editorSession?.config.host.hostname, "10.0.1.1")

        // Mutate SAME Host UUID to point to a different server 10.0.2.2
        host.hostname = "10.0.2.2"
        vault.upsertHost(host)
        controller.reconcileWithVault()

        XCTAssertFalse(controller.isRemoteConnected)
        XCTAssertTrue(controller.remoteEntries.isEmpty)
        XCTAssertNil(controller.activeListingIdentity)
        // Already-opened editor session must remain intact for saving back to original host A
        XCTAssertNotNil(controller.editorSession)
        XCTAssertEqual(controller.editorTarget?.id, entry.id)

        // Attempt delete / rename / chmod / drop upload after route mutation -> must be rejected with 0 writes to 10.0.2.2
        controller.deleteConfirmTarget = entry
        controller.confirmDeleteRemote()
        controller.renameTarget = entry
        controller.renameNewName = "renamed.yml"
        controller.submitRename()
        controller.chmodTarget = entry
        controller.chmodOctal = "600"
        controller.submitChmod()
        controller.enqueueUploads(
            [tempDir.appendingPathComponent("local.txt")],
            expectedIdentity: initialIdentity,
            targetRemoteDir: "/srv"
        )
        try? await Task.sleep(nanoseconds: 30_000_000)

        let opsToB = await sftpMock.mutationHostnames.filter { $0 == "10.0.2.2" }
        XCTAssertEqual(opsToB.count, 0, "Zero write/delete/upload operations may reach mutated host B")

        // Saving already-opened editor session still writes to original 10.0.1.1
        controller.editorContent = "saved-to-original-A"
        controller.saveEditorContent()
        for _ in 0..<25 where controller.isSavingEditor || controller.editorTarget != nil {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        let allMutations = await sftpMock.mutationHostnames
        XCTAssertEqual(allMutations, ["10.0.1.1"])
    }

    func testSFTPShutdownCancelsInFlightWriteAndRemoveWithoutRefreshing() async {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("TermFlowUITests-SFTPCancel-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let sftpMock = CancellableMutationSFTPService()
        let vault = VaultStore(dataDirectory: tempDir, secrets: InMemorySecretStore(), seedSampleDataIfEmpty: false)
        let host = TermFlowCore.Host(label: "Cancel Host", hostname: "10.0.3.1", port: 22, username: "ops")
        vault.upsertHost(host)

        let services = TermFlowServices(
            launchBuilder: MockLaunchBuilder(),
            sftp: sftpMock,
            portForwards: MockPortForwardService(),
            keyGenerator: MockKeyGenerator(),
            knownHosts: KnownHostsManager(fileURL: tempDir.appendingPathComponent("known_hosts"))
        )
        let workspace = AppWorkspaceViewModel(vault: vault, services: services)
        let controller = workspace.sftpController
        XCTAssertTrue(controller.selectHost(host.id))

        controller.connectAndLoadRemote(path: "/etc")
        for _ in 0..<25 where !controller.isRemoteConnected {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        let listCallsBefore = await sftpMock.listCallCount
        guard let entry = controller.remoteEntries.first?.entry else {
            return XCTFail("Expected remote entry")
        }

        // Start in-flight remote delete and shut down workspace mid-flight
        controller.deleteConfirmTarget = entry
        controller.confirmDeleteRemote()
        await sftpMock.waitUntilRemoveStarted()
        XCTAssertTrue(controller.isDeletingRemote)

        workspace.shutdownAllSessions()
        for _ in 0..<25 where !(await sftpMock.didObserveRemoveCancellation) {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }

        let cancelled = await sftpMock.didObserveRemoveCancellation
        let listCallsAfter = await sftpMock.listCallCount
        XCTAssertTrue(cancelled, "In-flight remove task must receive Task cancellation on shutdown")
        XCTAssertFalse(controller.isDeletingRemote)
        XCTAssertEqual(listCallsAfter, listCallsBefore, "Cancelled delete must not trigger listDirectory refresh")
    }

    func testBackupImportReconcilesRunningTunnelsAndPreservesOnInvalidBackup() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("TermFlowUITests-BackupRecon-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let vault = VaultStore(dataDirectory: tempDir, secrets: InMemorySecretStore(), seedSampleDataIfEmpty: false)
        var host = TermFlowCore.Host(label: "Tunnel Host", hostname: "10.0.4.1", port: 22, username: "ops")
        vault.upsertHost(host)
        var rule = PortForwardRule(
            label: "PG",
            hostId: host.id,
            direction: .local,
            bindAddress: "127.0.0.1",
            localPort: 15432,
            remoteHost: "127.0.0.1",
            remotePort: 5432
        )
        vault.upsertPortForward(rule)

        let pfMock = MockPortForwardService()
        let services = TermFlowServices(
            launchBuilder: MockLaunchBuilder(),
            sftp: MockSFTPService(),
            portForwards: pfMock,
            keyGenerator: MockKeyGenerator(),
            knownHosts: KnownHostsManager(fileURL: tempDir.appendingPathComponent("known_hosts"))
        )
        let workspace = AppWorkspaceViewModel(vault: vault, services: services)

        // Start running tunnel
        await workspace.toggleTunnel(rule)
        XCTAssertEqual(workspace.tunnelStatuses[rule.id], .running(pid: 4242))

        // 1. Corrupt JSON backup throws -> running tunnel must NOT be stopped
        let corruptData = Data("{ not valid json".utf8)
        do {
            _ = try await workspace.importVaultBackup(data: corruptData, merge: false)
            XCTFail("Expected corrupt backup import to throw")
        } catch {
            // Expected
        }
        let stoppedAfterCorrupt = await pfMock.stoppedRuleIds
        XCTAssertTrue(stoppedAfterCorrupt.isEmpty)
        XCTAssertEqual(workspace.tunnelStatuses[rule.id], .running(pid: 4242))

        // 2. Merge backup changing only non-binding metadata (label / notes) -> tunnel stays running
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        var cosmeticHost = host
        cosmeticHost.notes = "cosmetic change"
        var cosmeticRule = rule
        cosmeticRule.label = "PG Renamed"
        let cosmeticSnapshot = VaultSnapshot(
            groups: [],
            hosts: [cosmeticHost],
            keys: [],
            snippets: [],
            portForwards: [cosmeticRule],
            settings: vault.settings
        )
        _ = try await workspace.importVaultBackup(data: try encoder.encode(cosmeticSnapshot), merge: true)
        let stoppedAfterCosmetic = await pfMock.stoppedRuleIds
        XCTAssertTrue(stoppedAfterCosmetic.isEmpty)
        XCTAssertEqual(workspace.tunnelStatuses[rule.id], .running(pid: 4242))

        // 3. Merge backup mutating same rule UUID's localPort -> old tunnel must stop
        rule.localPort = 25432
        let portChangedSnapshot = VaultSnapshot(
            groups: [],
            hosts: [cosmeticHost],
            keys: [],
            snippets: [],
            portForwards: [rule],
            settings: vault.settings
        )
        _ = try await workspace.importVaultBackup(data: try encoder.encode(portChangedSnapshot), merge: true)
        let stoppedAfterPortChange = await pfMock.stoppedRuleIds
        XCTAssertEqual(stoppedAfterPortChange, [rule.id])
        XCTAssertEqual(workspace.tunnelStatuses[rule.id], .stopped)

        // 4. Restart tunnel, then merge backup mutating host hostname -> tunnel must stop again
        await workspace.toggleTunnel(rule)
        XCTAssertEqual(workspace.tunnelStatuses[rule.id], .running(pid: 4242))
        host.hostname = "10.0.4.99"
        let hostChangedSnapshot = VaultSnapshot(
            groups: [],
            hosts: [host],
            keys: [],
            snippets: [],
            portForwards: [rule],
            settings: vault.settings
        )
        _ = try await workspace.importVaultBackup(data: try encoder.encode(hostChangedSnapshot), merge: true)
        let stoppedAfterHostChange = await pfMock.stoppedRuleIds
        XCTAssertEqual(stoppedAfterHostChange, [rule.id, rule.id])
        XCTAssertEqual(workspace.tunnelStatuses[rule.id], .stopped)
    }

    func testSSHConfigImportDoesNotMisbindSameLabelDifferentEndpointJumpHost() {
        let existingBastion = TermFlowCore.Host(
            label: "bastion",
            hostname: "1.1.1.1",
            port: 22,
            username: "ops"
        )
        let importedBastionHost = TermFlowCore.Host(
            label: "bastion",
            hostname: "2.2.2.2",
            port: 22,
            username: "ops"
        )
        let importedAppHost = TermFlowCore.Host(
            label: "app",
            hostname: "10.0.0.8",
            port: 22,
            username: "ops",
            jumpHostId: importedBastionHost.id
        )
        let bastionItem = ImportedSSHHost(host: importedBastionHost, identityFilePath: nil)
        let appItem = ImportedSSHHost(host: importedAppHost, identityFilePath: nil)

        // Only selecting app -> must NOT bind to 1.1.1.1 even though label matches "bastion"
        let analysis = SSHConfigImportSheet.analyzeJumpDependencies(
            importedItems: [bastionItem, appItem],
            selectedIds: [appItem.id],
            existingHosts: [existingBastion]
        )
        XCTAssertTrue(analysis.resolvedJumpIdMap.isEmpty)
        XCTAssertEqual(analysis.missingJumpItems.map(\.id), [bastionItem.id])

        // When a unique matching endpoint (2.2.2.2:22@ops) exists, binds cleanly even with different label
        let exactEndpointHost = TermFlowCore.Host(
            label: "Prod Jump",
            hostname: "2.2.2.2",
            port: 22,
            username: "ops"
        )
        let matched = SSHConfigImportSheet.analyzeJumpDependencies(
            importedItems: [bastionItem, appItem],
            selectedIds: [appItem.id],
            existingHosts: [existingBastion, exactEndpointHost]
        )
        XCTAssertTrue(matched.missingJumpItems.isEmpty)
        XCTAssertEqual(matched.resolvedJumpIdMap[bastionItem.id], exactEndpointHost.id)
    }

    func testSSHAuthSentinelDualTimingHiddenPanePasswordPromptAndDisconnectedSnippetRejection() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("TermFlowUITests-Sentinel-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let sentinelBuilder = SentinelLaunchBuilder(rootDir: tempDir)
        let vault = VaultStore(dataDirectory: tempDir, secrets: InMemorySecretStore(), seedSampleDataIfEmpty: true)
        let pwKey = "sentinel-host-pw"
        try vault.secrets.saveSecret("top-secret", forKey: pwKey)
        let sshHost = TermFlowCore.Host(
            label: "Sentinel SSH",
            hostname: "10.0.9.1",
            port: 22,
            username: "ops",
            authMethod: .password,
            passwordSecretId: pwKey,
            startupSnippet: "uname -a"
        )
        vault.upsertHost(sshHost)

        let services = TermFlowServices(
            launchBuilder: sentinelBuilder,
            sftp: MockSFTPService(),
            portForwards: MockPortForwardService(),
            keyGenerator: MockKeyGenerator(),
            knownHosts: KnownHostsManager(fileURL: tempDir.appendingPathComponent("known_hosts"))
        )
        let workspace = AppWorkspaceViewModel(vault: vault, services: services)

        // --- Timing A: Banner pseudo-prompt before auth -> auth-ok appears -> real shell prompt arrives later ---
        let tabA = workspace.connectToHost(sshHost)
        guard let paneA = workspace.paneControllers[tabA.activePaneId] else {
            return XCTFail("Expected paneA")
        }
        let viewA = TermFlowSwiftTermView(
            frame: NSRect(x: 0, y: 0, width: 800, height: 600),
            controller: paneA,
            workspace: workspace
        )
        var sentTextsA: [String] = []
        viewA.onDidSendStartupSnippetForTesting = { sentTextsA.append($0) }
        defer { viewA.shutdownCleanly() }

        viewA.launchBackingProcess(forceRestart: false)
        XCTAssertEqual(paneA.sessionStatus, .connecting)
        guard let specA = paneA.lastLaunchSpec,
              let sentinelPathA = specA.authSentinelPath,
              let askPassDirA = specA.askPassCleanupPath else {
            return XCTFail("Expected sentinel & askpass dir")
        }
        let secretFileA = URL(fileURLWithPath: askPassDirA).appendingPathComponent("target-secret").path
        XCTAssertTrue(FileManager.default.fileExists(atPath: secretFileA))

        // Pre-auth banner with fake "$ " prompt must NOT trigger startupSnippet or scrub secrets
        viewA.feed(text: "welcome$ ")
        viewA.simulateProcessOutputReceived()
        XCTAssertEqual(paneA.sessionStatus, .connecting)
        XCTAssertTrue(sentTextsA.isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: secretFileA))

        // Sentinel file appears -> switches to .connected and scrubs secret, but does NOT send startupSnippet yet
        FileManager.default.createFile(atPath: sentinelPathA, contents: Data("ok\n".utf8))
        XCTAssertTrue(viewA.triggerAuthPollNowForTesting())
        XCTAssertEqual(paneA.sessionStatus, .connected)
        XCTAssertFalse(FileManager.default.fileExists(atPath: secretFileA))
        XCTAssertTrue(sentTextsA.isEmpty)

        // Re-scanning unchanged pre-auth banner screen after auth-ok MUST NOT fire startupSnippet
        viewA.simulateProcessOutputReceived()
        viewA.processOutputNowForTesting()
        XCTAssertTrue(sentTextsA.isEmpty, "Re-scanning stale pre-auth banner screen must not trigger startupSnippet")

        // Real shell prompt arrives -> now startupSnippet is sent once
        viewA.feed(text: "\r\nops@prod:~$ ")
        viewA.simulateProcessOutputReceived()
        XCTAssertEqual(sentTextsA, ["uname -a\r"])

        // --- Timing B: Sentinel + real prompt arrive together before 50ms poll, with no subsequent output ---
        let tabB = workspace.connectToHost(sshHost)
        guard let paneB = workspace.paneControllers[tabB.activePaneId] else {
            return XCTFail("Expected paneB")
        }
        let viewB = TermFlowSwiftTermView(
            frame: NSRect(x: 0, y: 0, width: 800, height: 600),
            controller: paneB,
            workspace: workspace
        )
        var sentTextsB: [String] = []
        viewB.onDidSendStartupSnippetForTesting = { sentTextsB.append($0) }
        defer { viewB.shutdownCleanly() }

        viewB.launchBackingProcess(forceRestart: false)
        XCTAssertEqual(paneB.sessionStatus, .connecting)
        guard let specB = paneB.lastLaunchSpec,
              let sentinelPathB = specB.authSentinelPath,
              let askPassDirB = specB.askPassCleanupPath else {
            return XCTFail("Expected specB sentinel")
        }
        let secretFileB = URL(fileURLWithPath: askPassDirB).appendingPathComponent("target-secret").path
        FileManager.default.createFile(atPath: sentinelPathB, contents: Data("ok\n".utf8))
        viewB.feed(text: "ops@prod:~$ ")
        viewB.simulateProcessOutputReceived()
        XCTAssertEqual(paneB.sessionStatus, .connected)
        XCTAssertFalse(FileManager.default.fileExists(atPath: secretFileB))
        XCTAssertEqual(sentTextsB, ["uname -a\r"])

        // --- P1-6a: Hidden pane receives Password: -> becomes visible -> first keystroke suppresses popup ---
        let hiddenTab = workspace.openLocalShell(title: "Hidden")
        guard let hiddenPane = workspace.paneControllers[hiddenTab.activePaneId] else {
            return XCTFail("Expected hiddenPane")
        }
        let hiddenView = TermFlowSwiftTermView(
            frame: NSRect(x: 0, y: 0, width: 800, height: 600),
            controller: hiddenPane,
            workspace: workspace
        )
        defer { hiddenView.shutdownCleanly() }
        hiddenView.launchBackingProcess(forceRestart: false)
        XCTAssertEqual(hiddenPane.sessionStatus, .connected)

        hiddenView.isPaneVisible = false
        hiddenView.feed(text: "sudo ls\r\nPassword: ")
        hiddenView.simulateProcessOutputReceived()
        // While hidden, scan was deferred
        XCTAssertFalse(hiddenPane.tracker.state.isPasswordPrompt)

        // Becoming visible synchronously scans deferred output
        hiddenView.isPaneVisible = true
        XCTAssertTrue(hiddenPane.tracker.state.isPasswordPrompt)
        XCTAssertFalse(hiddenPane.handleKeyEvent(
            .printable("pu"),
            snippets: workspace.vault.snippets,
            settings: workspace.vault.settings,
            onSnippetUsed: { _ in }
        ))
        XCTAssertFalse(hiddenPane.isPopoverVisible)

        // --- P1-6b: Disconnected / Failed terminal rejects external snippet & does not increment usage ---
        guard let testSnippet = workspace.vault.snippets.first else {
            return XCTFail("Expected seeded snippet")
        }
        let usageBefore = testSnippet.usageCount
        var disconnectedSent: [String] = []
        hiddenPane.sendTextToTerminal = { disconnectedSent.append($0) }

        hiddenPane.sessionStatus = .disconnected(exitCode: 0)
        workspace.statusBannerMessage = nil
        workspace.runSnippetInActiveTerminal(testSnippet, execute: true)
        XCTAssertTrue(disconnectedSent.isEmpty)
        XCTAssertFalse(hiddenPane.hasPendingInjection)
        XCTAssertEqual(workspace.vault.snippets.first(where: { $0.id == testSnippet.id })?.usageCount, usageBefore)
        XCTAssertNotNil(workspace.statusBannerMessage)

        hiddenPane.sessionStatus = .failed("Connection lost")
        workspace.statusBannerMessage = nil
        workspace.runSnippetInActiveTerminal(testSnippet, execute: true)
        XCTAssertTrue(disconnectedSent.isEmpty)
        XCTAssertFalse(hiddenPane.hasPendingInjection)
        XCTAssertEqual(workspace.vault.snippets.first(where: { $0.id == testSnippet.id })?.usageCount, usageBefore)
        XCTAssertNotNil(workspace.statusBannerMessage)

        // --- P2: Process termination after .failed must preserve failure reason ---
        hiddenPane.sessionStatus = .failed("连接在 30 秒内未完成认证确认")
        hiddenView.simulateProcessTerminatedForTesting(exitCode: -1)
        XCTAssertEqual(hiddenPane.sessionStatus, .failed("连接在 30 秒内未完成认证确认"))
    }

    func testRealAppQuitDuringPasswordSFTPReapsSubprocessAndCleansAskPassBeforeExit() async throws {
        let server = try BlackholeTCPServer()
        defer { server.stop() }

        let baseTempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("TermFlowUITests-RealQuit-\(UUID().uuidString)", isDirectory: true)
        let tempDataDir = baseTempDir.appendingPathComponent("data", isDirectory: true)
        let tempEphemeralDir = baseTempDir.appendingPathComponent("ephemeral", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDataDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: tempEphemeralDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: baseTempDir) }

        let secrets = LocalEncryptedSecretStore(directory: tempDataDir)
        let vault = VaultStore(dataDirectory: tempDataDir, secrets: secrets, seedSampleDataIfEmpty: false)
        let secretKey = "host-pw-real-quit"
        try secrets.saveSecret("RealQuitSecret#2026", forKey: secretKey)
        let host = TermFlowCore.Host(
            label: "Blackhole SFTP",
            hostname: "127.0.0.1",
            port: Int(server.port),
            username: "ops",
            authMethod: .password,
            passwordSecretId: secretKey
        )
        vault.upsertHost(host)
        try vault.saveNow()

        let appBinaryURL = Bundle(for: TermFlowUITests.self)
            .bundleURL
            .deletingLastPathComponent()
            .appendingPathComponent("TermFlow")
        XCTAssertTrue(
            FileManager.default.isExecutableFile(atPath: appBinaryURL.path),
            "Expected compiled TermFlow binary at \(appBinaryURL.path)"
        )

        let process = Process()
        process.executableURL = appBinaryURL
        var env = ProcessInfo.processInfo.environment
        env["TERMFLOW_DATA_DIR"] = tempDataDir.path
        env["TERMFLOW_EPHEMERAL_ROOT"] = tempEphemeralDir.path
        env["TERMFLOW_INITIAL_VIEW"] = "sftp-autoconnect"
        process.environment = env
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice

        try process.run()
        let appPID = process.processIdentifier
        defer {
            if process.isRunning {
                Darwin.kill(appPID, SIGKILL)
                process.waitUntilExit()
            }
        }

        // Wait up to 8s for: TCP accepted + ap-<appPID>-* askpass dir created + live child sftp PID
        let startDeadline = Date().addingTimeInterval(8.0)
        var observedAskPassDir = false
        var observedChildPID: pid_t = 0
        let expectedPrefix = "ap-\(appPID)-"

        while Date() < startDeadline {
            if !observedAskPassDir {
                if let entries = try? FileManager.default.contentsOfDirectory(atPath: tempEphemeralDir.path),
                   let match = entries.first(where: { $0.hasPrefix(expectedPrefix) }) {
                    let dirPath = tempEphemeralDir.appendingPathComponent(match).path
                    let contents = (try? FileManager.default.contentsOfDirectory(atPath: dirPath)) ?? []
                    if !contents.isEmpty {
                        observedAskPassDir = true
                    }
                }
            }
            if observedChildPID == 0 {
                observedChildPID = Self.findFirstChildPID(of: appPID)
            }
            if server.acceptedCount > 0 && observedAskPassDir && observedChildPID > 0 {
                break
            }
            try await Task.sleep(nanoseconds: 50_000_000)
        }

        XCTAssertGreaterThan(server.acceptedCount, 0, "Expected sftp to connect to blackhole TCP listener")
        XCTAssertTrue(observedAskPassDir, "Expected non-empty \(expectedPrefix)* askpass directory")
        XCTAssertGreaterThan(observedChildPID, 0, "Expected live sftp child process under TermFlow (pid \(appPID))")

        // Request graceful termination (AppleEvent terminate first, fallback to SIGTERM if headless)
        let sentTerminate = NSRunningApplication(processIdentifier: appPID)?.terminate() ?? false
        if sentTerminate {
            try await Task.sleep(nanoseconds: 150_000_000)
        }
        if process.isRunning {
            Darwin.kill(appPID, SIGTERM)
        }

        // Wait up to 5s for TermFlow to exit cleanly on its own
        let exitDeadline = Date().addingTimeInterval(5.0)
        while process.isRunning && Date() < exitDeadline {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        XCTAssertFalse(process.isRunning, "TermFlow must exit cleanly within 5s after graceful termination")

        // Immediately verify child sftp process is gone and all ap-* credential dirs are removed
        let killResult = Darwin.kill(observedChildPID, 0)
        let killErrno = errno
        XCTAssertEqual(killResult, -1, "Child sftp process \(observedChildPID) must be reaped before TermFlow exits")
        XCTAssertEqual(killErrno, ESRCH, "Expected ESRCH for reaped child sftp process \(observedChildPID)")

        let remainingAskPassDirs = (try FileManager.default.contentsOfDirectory(atPath: tempEphemeralDir.path))
            .filter { $0.hasPrefix("ap-") }
        XCTAssertEqual(remainingAskPassDirs, [], "All ap-* ephemeral askpass directories must be removed before exit")
    }

    func testShutdownAllSessionsAsyncHonorsBoundedTimeoutEvenWhenRemoteTaskIgnoresCancellation() async {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("TermFlowUITests-BoundedTimeout-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let sftpMock = CancellationIgnoringSFTPService()
        let builder = OwnedCleanupCountingLaunchBuilder()
        let vault = VaultStore(dataDirectory: tempDir, secrets: InMemorySecretStore(), seedSampleDataIfEmpty: false)
        let host = TermFlowCore.Host(label: "Slow Host", hostname: "10.0.8.1", port: 22, username: "ops")
        vault.upsertHost(host)

        let services = TermFlowServices(
            launchBuilder: builder,
            sftp: sftpMock,
            portForwards: MockPortForwardService(),
            keyGenerator: MockKeyGenerator(),
            knownHosts: KnownHostsManager(fileURL: tempDir.appendingPathComponent("known_hosts"))
        )
        let workspace = AppWorkspaceViewModel(vault: vault, services: services)
        let controller = workspace.sftpController
        XCTAssertTrue(controller.selectHost(host.id))

        controller.connectAndLoadRemote(path: "/etc")
        for _ in 0..<25 where !controller.isRemoteConnected {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        guard let entry = controller.remoteEntries.first?.entry else {
            return XCTFail("Expected remote entry")
        }

        // Start a remote delete that ignores cancellation for 5 seconds, plus a local directory reload
        controller.loadLocalDirectory()
        controller.deleteConfirmTarget = entry
        controller.confirmDeleteRemote()
        await sftpMock.waitUntilRemoveStarted()
        XCTAssertTrue(workspace.hasActiveAsyncShutdownWork)

        let start = Date()
        await workspace.shutdownAllSessionsAsync(timeoutNanoseconds: 150_000_000)
        let elapsed = Date().timeIntervalSince(start)

        XCTAssertLessThan(elapsed, 0.6, "Bounded shutdown must return promptly on timeout instead of waiting 5s")
        XCTAssertGreaterThanOrEqual(builder.ownedCleanupCallCount, 1, "Timeout fallback must invoke cleanupOwnedAskPassDirectories()")
        XCTAssertFalse(workspace.hasActiveAsyncShutdownWork)
    }

    private static func findFirstChildPID(of parentPID: pid_t) -> pid_t {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
        proc.arguments = ["-P", "\(parentPID)", "-x", "sftp"]
        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = FileHandle.nullDevice
        do {
            try proc.run()
            proc.waitUntilExit()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            guard let output = String(data: data, encoding: .utf8) else { return 0 }
            for line in output.split(whereSeparator: \.isNewline) {
                if let pid = pid_t(line.trimmingCharacters(in: .whitespaces)), pid > 0 {
                    return pid
                }
            }
        } catch {
            return 0
        }
        return 0
    }

    @MainActor
    func testSheetOutsideClickCoordinatorDismissesOnlyOnEnabledParentClick() {
        let parentWindow = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 640, height: 480),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        let sheetWindow = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 240),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )

        var dismissCount = 0
        let coordinator = SheetOutsideClickCoordinator(isDisabled: false) {
            dismissCount += 1
        }
        coordinator.attach(to: sheetWindow)
        defer {
            coordinator.teardown()
            parentWindow.endSheet(sheetWindow)
        }

        // Before being presented as a sheet (sheetParent == nil), clicking parentWindow must not dismiss.
        XCTAssertFalse(coordinator.shouldConsumeMouseDown(eventWindowId: ObjectIdentifier(parentWindow)))
        XCTAssertEqual(dismissCount, 0)

        parentWindow.beginSheet(sheetWindow)

        // Clicking inside the sheet window itself must not dismiss.
        XCTAssertFalse(coordinator.shouldConsumeMouseDown(eventWindowId: ObjectIdentifier(sheetWindow)))
        XCTAssertEqual(dismissCount, 0)

        // When dismissal is disabled (e.g. saving/submitting), clicking parentWindow must not dismiss.
        coordinator.isDisabled = true
        XCTAssertFalse(coordinator.shouldConsumeMouseDown(eventWindowId: ObjectIdentifier(parentWindow)))
        XCTAssertEqual(dismissCount, 0)

        // When enabled and presented as a sheet, clicking parentWindow dismisses and consumes the event.
        coordinator.isDisabled = false
        XCTAssertTrue(coordinator.shouldConsumeMouseDown(eventWindowId: ObjectIdentifier(parentWindow)))
        XCTAssertEqual(dismissCount, 1)
    }

    @MainActor
    func testConnectingTabPulseUsesCoreAnimationAndStopsIdleHostingLayouts() {
        // 1. Direct unit check of ConnectingPulseIconNSView lifecycle & click passthrough
        let standaloneWindow = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 120, height: 60),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        let pulseView = ConnectingPulseIconNSView(frame: NSRect(x: 0, y: 0, width: 18, height: 18))
        pulseView.update(tint: .systemOrange)
        XCTAssertNil(pulseView.layer?.animation(forKey: ConnectingPulseIconNSView.pulseAnimationKey))
        XCTAssertNil(pulseView.hitTest(NSPoint(x: 9, y: 9)), "Pulse icon must not swallow clicks from enclosing tab Button")

        standaloneWindow.contentView?.addSubview(pulseView)
        let anim = pulseView.layer?.animation(forKey: ConnectingPulseIconNSView.pulseAnimationKey) as? CABasicAnimation
        XCTAssertNotNil(anim, "Attaching pulse icon to a window should start Core Animation opacity pulse")
        XCTAssertEqual(anim?.keyPath, "opacity")
        XCTAssertEqual(anim?.autoreverses, true)
        XCTAssertEqual(anim?.repeatCount, .infinity)

        pulseView.removeFromSuperview()
        XCTAssertNil(pulseView.layer?.animation(forKey: ConnectingPulseIconNSView.pulseAnimationKey))
        XCTAssertEqual(pulseView.layer?.opacity ?? 0, 1.0, accuracy: 0.001)

        // 2. End-to-end NSHostingView regression check: connecting -> connected must leave zero ongoing layout ticks
        let (workspace, tempDir) = makeIsolatedWorkspace()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let tab = workspace.openLocalShell(title: "NAS")
        guard let controller = workspace.paneControllers[tab.activePaneId] else {
            XCTFail("Expected active pane controller")
            return
        }
        XCTAssertEqual(controller.sessionStatus, .connecting)

        let hostingView = LayoutCountingHostingView(
            rootView: TopTabBarView(workspace: workspace, palette: workspace.palette)
        )
        let hostWindow = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 960, height: 42),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        hostWindow.contentView = hostingView
        hostingView.frame = NSRect(x: 0, y: 0, width: 960, height: 42)
        hostingView.layoutSubtreeIfNeeded()

        RunLoop.main.run(until: Date().addingTimeInterval(0.08))

        func findPulseViews(in view: NSView) -> [ConnectingPulseIconNSView] {
            var found: [ConnectingPulseIconNSView] = []
            if let pv = view as? ConnectingPulseIconNSView {
                found.append(pv)
            }
            for sub in view.subviews {
                found.append(contentsOf: findPulseViews(in: sub))
            }
            return found
        }

        let connectingPulseViews = findPulseViews(in: hostingView)
        XCTAssertEqual(connectingPulseViews.count, 1, "Connecting tab should render Core Animation pulse icon")
        XCTAssertNotNil(
            connectingPulseViews.first?.layer?.animation(forKey: ConnectingPulseIconNSView.pulseAnimationKey),
            "Connecting tab icon should carry Core Animation opacity pulse"
        )

        // Even while connecting, Core Animation offload must not drive repeated NSHostingView layouts
        hostingView.layoutCallCount = 0
        RunLoop.main.run(until: Date().addingTimeInterval(0.25))
        XCTAssertEqual(
            hostingView.layoutCallCount,
            0,
            "Connecting pulse must run on Core Animation layer without waking NSHostingView.layout()"
        )

        // Transition to .connected and verify pulse view is dismantled and idle layouts stay at 0
        controller.sessionStatus = .connected
        RunLoop.main.run(until: Date().addingTimeInterval(0.08))
        hostingView.layoutSubtreeIfNeeded()

        XCTAssertTrue(
            findPulseViews(in: hostingView).isEmpty,
            "Connected tab must dismantle ConnectingPulseIconNSView completely"
        )

        hostingView.layoutCallCount = 0
        RunLoop.main.run(until: Date().addingTimeInterval(0.25))
        XCTAssertEqual(
            hostingView.layoutCallCount,
            0,
            "Connected idle tab must trigger zero NSHostingView.layout() passes"
        )
    }

    func testInlineSnippetLivePreviewUpDownEscRestoreAndMultilineSafety() {
        let controller = TerminalPaneController(title: "LivePreview", minQueryLength: 2)
        controller.sessionStatus = .connected
        var sentPayloads: [String] = []
        var usedIds: [UUID] = []
        controller.sendTextToTerminal = { sentPayloads.append($0) }

        let s1 = Snippet(label: "docker push TeleXfer_arm", command: "screen -dmS deploy_arm bash deploy.sh")
        let s2 = Snippet(label: "docker push TeleXfer_amd64", command: "cd /mnt/data && docker push app:latest")
        let multi = Snippet(label: "docker push TeleXfer_multi", command: "cd /mnt/data\ndocker build .")
        let snippets = [s1, s2, multi]
        var settings = AppSettings()
        settings.inlineSnippetsEnabled = true
        settings.inlineSnippetMinChars = 2

        // Type "push tele" -> matches all three snippets
        _ = controller.handleKeyEvent(.printable("push tele"), snippets: snippets, settings: settings, onSnippetUsed: { usedIds.append($0) })
        XCTAssertTrue(controller.isPopoverVisible)
        XCTAssertEqual(controller.completions.count, 3)

        // Press Down -> live-previews first single-line snippet directly on screen
        XCTAssertTrue(controller.handleKeyEvent(.downArrow, snippets: snippets, settings: settings, onSnippetUsed: { usedIds.append($0) }))
        XCTAssertTrue(controller.isLivePreviewActive)
        let firstCmd = controller.completions[0].snippet?.command ?? ""
        XCTAssertEqual(controller.tracker.state.currentLine, firstCmd)
        XCTAssertFalse(sentPayloads.last?.contains("\r") ?? true)
        XCTAssertFalse(sentPayloads.last?.contains("\n") ?? true)

        // Arrow through all items -> multi-line snippet must NEVER inject raw newline during arrow browsing
        XCTAssertTrue(controller.handleKeyEvent(.downArrow, snippets: snippets, settings: settings, onSnippetUsed: { usedIds.append($0) }))
        XCTAssertTrue(controller.handleKeyEvent(.downArrow, snippets: snippets, settings: settings, onSnippetUsed: { usedIds.append($0) }))
        XCTAssertFalse(sentPayloads.contains { $0.contains("\n") || $0.contains("\r") })

        // Press Esc -> restores original typed query "push tele" and dismisses popover
        XCTAssertTrue(controller.handleKeyEvent(.escape, snippets: snippets, settings: settings, onSnippetUsed: { usedIds.append($0) }))
        XCTAssertFalse(controller.isPopoverVisible)
        XCTAssertFalse(controller.isLivePreviewActive)
        XCTAssertEqual(controller.tracker.state.currentLine, "push tele")
        XCTAssertTrue(usedIds.isEmpty)

        // New line -> Down -> Click a different single-line item -> replaces cleanly without executing (\r)
        _ = controller.handleKeyEvent(.returnKey, snippets: snippets, settings: settings, onSnippetUsed: { usedIds.append($0) })
        sentPayloads.removeAll()
        _ = controller.handleKeyEvent(.printable("push tele"), snippets: snippets, settings: settings, onSnippetUsed: { usedIds.append($0) })
        XCTAssertTrue(controller.handleKeyEvent(.downArrow, snippets: snippets, settings: settings, onSnippetUsed: { usedIds.append($0) }))
        let targetIdx = controller.completions.firstIndex { $0.snippet?.id == s2.id } ?? 1
        let clickedItem = controller.completions[targetIdx]
        controller.selectMatch(at: targetIdx, execute: false, onSnippetUsed: { usedIds.append($0) })
        XCTAssertFalse(controller.isPopoverVisible)
        XCTAssertFalse(controller.isLivePreviewActive)
        if let expectedCmd = clickedItem.snippet?.command {
            XCTAssertEqual(controller.tracker.state.currentLine, expectedCmd)
        }
        XCTAssertFalse(sentPayloads.last?.hasSuffix("\r") ?? true)
        XCTAssertEqual(usedIds.count, 1)
    }

    func testSFTPControllerRemoteMoveAndRecursiveFolderTransfer() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("TermFlowUITests-SFTPMoveDir-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let localSubFolder = tempDir.appendingPathComponent("local-folder", isDirectory: true)
        try FileManager.default.createDirectory(at: localSubFolder, withIntermediateDirectories: true)

        let host = TermFlowCore.Host(label: "App Server", hostname: "10.0.2.1", username: "ops")
        let sftpMock = MoveAndFolderMockSFTPService()

        let controller = SFTPController(
            sftpService: sftpMock,
            initialHostId: host.id,
            hostResolver: { $0 == host.id ? host : nil },
            configResolver: { SSHResolvedConfig(host: $0) }
        )
        controller.navigateLocal(to: tempDir)
        for _ in 0..<20 where controller.localEntries.isEmpty {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }

        controller.connectAndLoadRemote(path: "/srv/work")
        for _ in 0..<20 where !controller.isRemoteConnected {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertTrue(controller.isRemoteConnected)

        let folderA = SFTPEntry(name: "folderA", fullPath: "/srv/work/folderA", isDirectory: true, size: 0, permissions: "drwxr-xr-x")
        let folderB = SFTPEntry(name: "folderB", fullPath: "/srv/work/folderB", isDirectory: true, size: 0, permissions: "drwxr-xr-x")

        // 1. Path resolution & safety guards
        XCTAssertEqual(
            try SFTPController.resolveMoveDestinationPath(entry: folderA, destinationDirectory: "/srv/work/folderB", currentRemotePath: "/srv/work"),
            "/srv/work/folderB/folderA"
        )
        XCTAssertEqual(
            try SFTPController.resolveMoveDestinationPath(entry: folderA, destinationDirectory: "..", currentRemotePath: "/srv/work"),
            "/srv/folderA"
        )
        XCTAssertThrowsError(
            try SFTPController.resolveMoveDestinationPath(entry: folderA, destinationDirectory: "/srv/work", currentRemotePath: "/srv/work")
        )
        XCTAssertThrowsError(
            try SFTPController.resolveMoveDestinationPath(entry: folderA, destinationDirectory: "/srv/work/folderA", currentRemotePath: "/srv/work")
        )
        XCTAssertThrowsError(
            try SFTPController.resolveMoveDestinationPath(entry: folderA, destinationDirectory: "/srv/work/folderA/child", currentRemotePath: "/srv/work")
        )

        // 2. Direct drag-drop remote move
        controller.moveRemoteEntry(folderA, toDirectory: folderB.fullPath)
        for _ in 0..<30 where controller.isMovingRemote {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        let renamesAfterDrop = await sftpMock.recordedRenames
        XCTAssertEqual(renamesAfterDrop.last?.oldPath, "/srv/work/folderA")
        XCTAssertEqual(renamesAfterDrop.last?.newPath, "/srv/work/folderB/folderA")

        // 3. Modal "移动到…" sheet submit
        controller.presentMove(for: folderB)
        controller.moveDestinationDirectory = ".."
        controller.submitMove()
        for _ in 0..<30 where controller.isModalSubmitting || controller.moveTarget != nil {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        let renamesAfterSheet = await sftpMock.recordedRenames
        XCTAssertEqual(renamesAfterSheet.last?.oldPath, "/srv/work/folderB")
        XCTAssertEqual(renamesAfterSheet.last?.newPath, "/srv/folderB")

        // 4. Upload selected local folder (no longer blocked for directories)
        let localDirItem = try XCTUnwrap(controller.localEntries.first { $0.isDirectory && $0.name == "local-folder" })
        controller.selectedLocalId = localDirItem.id
        controller.uploadSelectedLocal()
        for _ in 0..<30 where controller.isTransferInFlight {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        let uploads = await sftpMock.recordedUploads
        XCTAssertEqual(
            URL(fileURLWithPath: uploads.last?.localPath ?? "").resolvingSymlinksInPath().path,
            localSubFolder.resolvingSymlinksInPath().path
        )
        XCTAssertEqual(uploads.last?.remotePath, "/srv/work/local-folder")

        // 5. Download selected remote folder -> routes to downloadDirectory
        let remoteDirItem = try XCTUnwrap(controller.remoteEntries.first { $0.entry.isDirectory })
        controller.selectedRemoteId = remoteDirItem.id
        controller.downloadSelectedRemote()
        for _ in 0..<30 where controller.isTransferInFlight {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        let dirDownloads = await sftpMock.recordedDirectoryDownloads
        XCTAssertEqual(dirDownloads.last?.remotePath, remoteDirItem.entry.fullPath)
        XCTAssertEqual(dirDownloads.last?.localPath, tempDir.appendingPathComponent(remoteDirItem.entry.name).path)
    }
}

private actor MoveAndFolderMockSFTPService: SFTPServiceProtocol {
    struct RenameCall: Equatable {
        let oldPath: String
        let newPath: String
    }
    struct TransferCall: Equatable {
        let localPath: String
        let remotePath: String
    }

    private(set) var recordedRenames: [RenameCall] = []
    private(set) var recordedUploads: [TransferCall] = []
    private(set) var recordedDirectoryDownloads: [TransferCall] = []

    func listDirectory(config: SSHResolvedConfig, remotePath: String) async throws -> [SFTPEntry] {
        [
            SFTPEntry(name: "folderA", fullPath: "/srv/work/folderA", isDirectory: true, size: 0, permissions: "drwxr-xr-x"),
            SFTPEntry(name: "folderB", fullPath: "/srv/work/folderB", isDirectory: true, size: 0, permissions: "drwxr-xr-x"),
            SFTPEntry(name: "notes.txt", fullPath: "/srv/work/notes.txt", isDirectory: false, size: 12, permissions: "-rw-r--r--")
        ]
    }

    func upload(config: SSHResolvedConfig, localURL: URL, remotePath: String, progress: (@Sendable (SFTPTransferProgress) -> Void)?) async throws {
        recordedUploads.append(TransferCall(localPath: localURL.path, remotePath: remotePath))
    }

    func download(config: SSHResolvedConfig, remotePath: String, localURL: URL, progress: (@Sendable (SFTPTransferProgress) -> Void)?) async throws {}

    func downloadDirectory(config: SSHResolvedConfig, remotePath: String, localURL: URL, progress: (@Sendable (SFTPTransferProgress) -> Void)?) async throws {
        recordedDirectoryDownloads.append(TransferCall(localPath: localURL.path, remotePath: remotePath))
    }

    func makeDirectory(config: SSHResolvedConfig, remotePath: String) async throws {}

    func rename(config: SSHResolvedConfig, oldPath: String, newPath: String) async throws {
        recordedRenames.append(RenameCall(oldPath: oldPath, newPath: newPath))
    }

    func remove(config: SSHResolvedConfig, remotePath: String, isDirectory: Bool) async throws {}
    func chmod(config: SSHResolvedConfig, remotePath: String, octalPermissions: String) async throws {}
    func readTextFile(config: SSHResolvedConfig, remotePath: String, maxBytes: Int) async throws -> String { "" }
    func writeTextFile(config: SSHResolvedConfig, remotePath: String, content: String) async throws {}
}

private final class LayoutCountingHostingView<Content: View>: NSHostingView<Content> {
    var layoutCallCount = 0

    override func layout() {
        layoutCallCount += 1
        super.layout()
    }
}

private final class BlackholeTCPServer: @unchecked Sendable {
    let port: UInt16
    private let listenFD: Int32
    private let lock = NSLock()
    private var acceptedFDs: [Int32] = []
    private var isStopped = false

    var acceptedCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return acceptedFDs.count
    }

    init() throws {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        var reuse: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))

        let bindResult = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { saPtr in
                Darwin.bind(fd, saPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindResult == 0, Darwin.listen(fd, 8) == 0 else {
            let err = Int(errno)
            Darwin.close(fd)
            throw NSError(domain: NSPOSIXErrorDomain, code: err)
        }

        var boundAddr = sockaddr_in()
        var addrLen = socklen_t(MemoryLayout<sockaddr_in>.size)
        let nameResult = withUnsafeMutablePointer(to: &boundAddr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { saPtr in
                Darwin.getsockname(fd, saPtr, &addrLen)
            }
        }
        guard nameResult == 0 else {
            let err = Int(errno)
            Darwin.close(fd)
            throw NSError(domain: NSPOSIXErrorDomain, code: err)
        }

        self.listenFD = fd
        self.port = UInt16(bigEndian: boundAddr.sin_port)

        DispatchQueue.global(qos: .utility).async { [weak self] in
            self?.acceptLoop()
        }
    }

    private func acceptLoop() {
        while true {
            let clientFD = Darwin.accept(listenFD, nil, nil)
            if clientFD < 0 {
                break
            }
            lock.lock()
            let stopped = isStopped
            if !stopped {
                acceptedFDs.append(clientFD)
            }
            lock.unlock()
            if stopped {
                Darwin.close(clientFD)
                break
            }
        }
    }

    func stop() {
        lock.lock()
        guard !isStopped else {
            lock.unlock()
            return
        }
        isStopped = true
        let fds = acceptedFDs
        acceptedFDs.removeAll()
        lock.unlock()

        Darwin.shutdown(listenFD, SHUT_RDWR)
        Darwin.close(listenFD)
        for fd in fds {
            Darwin.shutdown(fd, SHUT_RDWR)
            Darwin.close(fd)
        }
    }
}

// MARK: - Additional Test Doubles for P0/P1 Regressions

private actor RouteRecordingSFTPService: SFTPServiceProtocol {
    private(set) var mutationHostnames: [String] = []

    func listDirectory(config: SSHResolvedConfig, remotePath: String) async throws -> [SFTPEntry] {
        [SFTPEntry(name: "app.yml", fullPath: "/srv/app.yml", isDirectory: false, size: 42, permissions: "-rw-r--r--")]
    }

    func upload(config: SSHResolvedConfig, localURL: URL, remotePath: String, progress: (@Sendable (SFTPTransferProgress) -> Void)?) async throws {
        mutationHostnames.append(config.host.hostname)
    }

    func download(config: SSHResolvedConfig, remotePath: String, localURL: URL, progress: (@Sendable (SFTPTransferProgress) -> Void)?) async throws {}

    func makeDirectory(config: SSHResolvedConfig, remotePath: String) async throws {
        mutationHostnames.append(config.host.hostname)
    }

    func rename(config: SSHResolvedConfig, oldPath: String, newPath: String) async throws {
        mutationHostnames.append(config.host.hostname)
    }

    func remove(config: SSHResolvedConfig, remotePath: String, isDirectory: Bool) async throws {
        mutationHostnames.append(config.host.hostname)
    }

    func chmod(config: SSHResolvedConfig, remotePath: String, octalPermissions: String) async throws {
        mutationHostnames.append(config.host.hostname)
    }

    func readTextFile(config: SSHResolvedConfig, remotePath: String, maxBytes: Int) async throws -> String {
        "initial"
    }

    func writeTextFile(config: SSHResolvedConfig, remotePath: String, content: String) async throws {
        mutationHostnames.append(config.host.hostname)
    }
}

private actor CancellableMutationSFTPService: SFTPServiceProtocol {
    private(set) var listCallCount: Int = 0
    private(set) var didObserveRemoveCancellation: Bool = false
    private var removeStarted = false
    private var removeStartedContinuation: CheckedContinuation<Void, Never>?

    func listDirectory(config: SSHResolvedConfig, remotePath: String) async throws -> [SFTPEntry] {
        listCallCount += 1
        return [SFTPEntry(name: "slow.conf", fullPath: "/etc/slow.conf", isDirectory: false, size: 12, permissions: "-rw-r--r--")]
    }

    func waitUntilRemoveStarted() async {
        if removeStarted { return }
        await withCheckedContinuation { continuation in
            removeStartedContinuation = continuation
        }
    }

    func upload(config: SSHResolvedConfig, localURL: URL, remotePath: String, progress: (@Sendable (SFTPTransferProgress) -> Void)?) async throws {}
    func download(config: SSHResolvedConfig, remotePath: String, localURL: URL, progress: (@Sendable (SFTPTransferProgress) -> Void)?) async throws {}
    func makeDirectory(config: SSHResolvedConfig, remotePath: String) async throws {}
    func rename(config: SSHResolvedConfig, oldPath: String, newPath: String) async throws {}
    func chmod(config: SSHResolvedConfig, remotePath: String, octalPermissions: String) async throws {}
    func readTextFile(config: SSHResolvedConfig, remotePath: String, maxBytes: Int) async throws -> String { "" }
    func writeTextFile(config: SSHResolvedConfig, remotePath: String, content: String) async throws {}

    func remove(config: SSHResolvedConfig, remotePath: String, isDirectory: Bool) async throws {
        removeStarted = true
        removeStartedContinuation?.resume()
        removeStartedContinuation = nil
        do {
            try await Task.sleep(nanoseconds: 5_000_000_000)
        } catch {
            if Task.isCancelled {
                didObserveRemoveCancellation = true
            }
            throw error
        }
    }
}

private final class SentinelLaunchBuilder: SSHLaunchBuilderProtocol, @unchecked Sendable {
    private let rootDir: URL

    init(rootDir: URL) {
        self.rootDir = rootDir
    }

    func buildSSHLaunch(config: SSHResolvedConfig) throws -> SSHLaunchSpec {
        try buildInteractiveSSHLaunch(config: config, requiresAuthSentinel: false)
    }

    func buildInteractiveSSHLaunch(config: SSHResolvedConfig, requiresAuthSentinel: Bool) throws -> SSHLaunchSpec {
        let dir = rootDir.appendingPathComponent("ap-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let secretURL = dir.appendingPathComponent("target-secret")
        try Data("dummy-secret".utf8).write(to: secretURL)
        let sentinelPath = requiresAuthSentinel ? dir.appendingPathComponent("auth-ok").path : nil
        return SSHLaunchSpec(
            executablePath: "/usr/bin/true",
            arguments: [],
            environment: [:],
            askPassCleanupPath: dir.path,
            authSentinelPath: sentinelPath
        )
    }

    func buildLocalShellLaunch(shellPath: String, workingDirectory: String?) -> SSHLaunchSpec {
        SSHLaunchSpec(executablePath: "/usr/bin/true", arguments: [])
    }

    func cleanup(_ spec: SSHLaunchSpec) {
        if let dir = spec.askPassCleanupPath {
            try? FileManager.default.removeItem(atPath: dir)
        }
    }

    func cleanupOrphanAskPassDirectories() {}
}

private actor CancellationIgnoringSFTPService: SFTPServiceProtocol {
    private var removeStarted = false
    private var removeStartedContinuation: CheckedContinuation<Void, Never>?

    func listDirectory(config: SSHResolvedConfig, remotePath: String) async throws -> [SFTPEntry] {
        [SFTPEntry(name: "hang.conf", fullPath: "/etc/hang.conf", isDirectory: false, size: 16, permissions: "-rw-r--r--")]
    }

    func waitUntilRemoveStarted() async {
        if removeStarted { return }
        await withCheckedContinuation { continuation in
            removeStartedContinuation = continuation
        }
    }

    func upload(config: SSHResolvedConfig, localURL: URL, remotePath: String, progress: (@Sendable (SFTPTransferProgress) -> Void)?) async throws {}
    func download(config: SSHResolvedConfig, remotePath: String, localURL: URL, progress: (@Sendable (SFTPTransferProgress) -> Void)?) async throws {}
    func makeDirectory(config: SSHResolvedConfig, remotePath: String) async throws {}
    func rename(config: SSHResolvedConfig, oldPath: String, newPath: String) async throws {}
    func chmod(config: SSHResolvedConfig, remotePath: String, octalPermissions: String) async throws {}
    func readTextFile(config: SSHResolvedConfig, remotePath: String, maxBytes: Int) async throws -> String { "" }
    func writeTextFile(config: SSHResolvedConfig, remotePath: String, content: String) async throws {}

    func remove(config: SSHResolvedConfig, remotePath: String, isDirectory: Bool) async throws {
        removeStarted = true
        removeStartedContinuation?.resume()
        removeStartedContinuation = nil
        // Deliberately ignore Task cancellation for 5 seconds
        let deadline = Date().addingTimeInterval(5.0)
        while Date() < deadline {
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + .milliseconds(50)) {
                    cont.resume()
                }
            }
        }
    }
}

private final class OwnedCleanupCountingLaunchBuilder: SSHLaunchBuilderProtocol, @unchecked Sendable {
    private let lock = NSLock()
    private var _ownedCleanupCallCount = 0

    var ownedCleanupCallCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return _ownedCleanupCallCount
    }

    func buildSSHLaunch(config: SSHResolvedConfig) throws -> SSHLaunchSpec {
        SSHLaunchSpec(executablePath: "/usr/bin/true", arguments: [])
    }

    func buildLocalShellLaunch(shellPath: String, workingDirectory: String?) -> SSHLaunchSpec {
        SSHLaunchSpec(executablePath: "/usr/bin/true", arguments: [])
    }

    func cleanup(_ spec: SSHLaunchSpec) {}
    func cleanupOrphanAskPassDirectories() {}

    func cleanupOwnedAskPassDirectories() {
        lock.lock()
        _ownedCleanupCallCount += 1
        lock.unlock()
    }
}

private actor EditorRaceSFTPService: SFTPServiceProtocol {
    struct WriteRecord: Sendable {
        let hostId: UUID
        let path: String
        let content: String
    }

    private var readStartedContinuation: CheckedContinuation<Void, Never>?
    private var readResumeContinuation: CheckedContinuation<String, Error>?
    private var isReadWaiting = false
    private(set) var recordedWrites: [WriteRecord] = []

    func listDirectory(config: SSHResolvedConfig, remotePath: String) async throws -> [SFTPEntry] { [] }
    func upload(config: SSHResolvedConfig, localURL: URL, remotePath: String, progress: (@Sendable (SFTPTransferProgress) -> Void)?) async throws {}
    func download(config: SSHResolvedConfig, remotePath: String, localURL: URL, progress: (@Sendable (SFTPTransferProgress) -> Void)?) async throws {}
    func makeDirectory(config: SSHResolvedConfig, remotePath: String) async throws {}
    func rename(config: SSHResolvedConfig, oldPath: String, newPath: String) async throws {}
    func remove(config: SSHResolvedConfig, remotePath: String, isDirectory: Bool) async throws {}
    func chmod(config: SSHResolvedConfig, remotePath: String, octalPermissions: String) async throws {}

    func readTextFile(config: SSHResolvedConfig, remotePath: String, maxBytes: Int) async throws -> String {
        isReadWaiting = true
        readStartedContinuation?.resume()
        readStartedContinuation = nil
        let result = try await withCheckedThrowingContinuation { continuation in
            readResumeContinuation = continuation
        }
        isReadWaiting = false
        return result
    }

    func waitUntilReadStarted() async {
        if isReadWaiting { return }
        await withCheckedContinuation { continuation in
            readStartedContinuation = continuation
        }
    }

    func finishRead(with text: String) {
        readResumeContinuation?.resume(returning: text)
        readResumeContinuation = nil
    }

    func writeTextFile(config: SSHResolvedConfig, remotePath: String, content: String) async throws {
        recordedWrites.append(WriteRecord(hostId: config.host.id, path: remotePath, content: content))
    }
}

private final class RecordingLaunchBuilder: SSHLaunchBuilderProtocol, @unchecked Sendable {
    private let lock = NSLock()
    private var _lastSSHConfig: SSHResolvedConfig?
    private var _localShellCallCount: Int = 0

    var lastSSHConfig: SSHResolvedConfig? {
        lock.lock()
        defer { lock.unlock() }
        return _lastSSHConfig
    }

    var localShellCallCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return _localShellCallCount
    }

    func buildSSHLaunch(config: SSHResolvedConfig) throws -> SSHLaunchSpec {
        lock.lock()
        _lastSSHConfig = config
        lock.unlock()
        // Use /bin/cat or /usr/bin/true so LocalProcessTerminalView does not spawn real ssh in tests
        return SSHLaunchSpec(executablePath: "/usr/bin/true", arguments: [])
    }

    func buildLocalShellLaunch(shellPath: String, workingDirectory: String?) -> SSHLaunchSpec {
        lock.lock()
        _localShellCallCount += 1
        lock.unlock()
        return SSHLaunchSpec(executablePath: "/usr/bin/true", arguments: [])
    }

    func cleanup(_ spec: SSHLaunchSpec) {}
    func cleanupOrphanAskPassDirectories() {}
}

private struct FailingSecretStore: SecretStore {
    struct WriteError: LocalizedError {
        var errorDescription: String? { "Simulated keystore write failure" }
    }

    func saveSecret(_ value: String, forKey key: String) throws {
        throw WriteError()
    }

    func loadSecret(forKey key: String) throws -> String? { nil }
    func deleteSecret(forKey key: String) throws {}
}
