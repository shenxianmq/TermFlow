import Foundation
import SwiftUI
import Combine
import TermFlowCore
import TermFlowEngine

// MARK: - Injectable Service Bundle

public struct TermFlowServices: Sendable {
    public let launchBuilder: any SSHLaunchBuilderProtocol
    public let sftp: any SFTPServiceProtocol
    public let portForwards: any PortForwardServiceProtocol
    public let keyGenerator: any SSHKeyGeneratorProtocol
    public let knownHosts: KnownHostsManager

    public init(
        launchBuilder: any SSHLaunchBuilderProtocol,
        sftp: any SFTPServiceProtocol,
        portForwards: any PortForwardServiceProtocol,
        keyGenerator: any SSHKeyGeneratorProtocol,
        knownHosts: KnownHostsManager = KnownHostsManager()
    ) {
        self.launchBuilder = launchBuilder
        self.sftp = sftp
        self.portForwards = portForwards
        self.keyGenerator = keyGenerator
        self.knownHosts = knownHosts
    }
}

// MARK: - Navigation & Workspace Models

public enum WorkspaceDestination: Hashable, Sendable {
    case vaults
    case sftp
    case terminal(tabId: UUID)
}

public enum VaultSidebarSection: String, CaseIterable, Identifiable, Sendable {
    case hosts
    case snippets
    case keychain
    case portForwarding
    case knownHosts
    case settings

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .hosts: return "主机"
        case .snippets: return "代码片段"
        case .keychain: return "密钥管理"
        case .portForwarding: return "端口转发"
        case .knownHosts: return "已知主机"
        case .settings: return "设置"
        }
    }

    public var icon: String {
        switch self {
        case .hosts: return "server.rack"
        case .snippets: return "curlybraces"
        case .keychain: return "key.fill"
        case .portForwarding: return "arrow.left.arrow.right.circle"
        case .knownHosts: return "checkmark.shield"
        case .settings: return "slider.horizontal.3"
        }
    }
}

public enum SplitAxis: String, Codable, Sendable {
    case horizontal // side-by-side (left | right)
    case vertical   // stacked (top / bottom)
}

public indirect enum SplitPaneNode: Equatable, Sendable {
    case leaf(paneId: UUID)
    case split(id: UUID, axis: SplitAxis, first: SplitPaneNode, second: SplitPaneNode, ratio: CGFloat)

    public var allPaneIds: [UUID] {
        switch self {
        case .leaf(let id):
            return [id]
        case .split(_, _, let first, let second, _):
            return first.allPaneIds + second.allPaneIds
        }
    }

    public func contiguousCount(along axis: SplitAxis) -> Int {
        switch self {
        case .leaf:
            return 1
        case .split(_, let nodeAxis, let first, let second, _):
            guard nodeAxis == axis else { return 1 }
            return first.contiguousCount(along: axis) + second.contiguousCount(along: axis)
        }
    }

    public func rebalanced(along axis: SplitAxis) -> SplitPaneNode {
        switch self {
        case .leaf:
            return self
        case .split(let id, let nodeAxis, let first, let second, _):
            guard nodeAxis == axis else { return self }
            let rebalancedFirst = first.rebalanced(along: axis)
            let rebalancedSecond = second.rebalanced(along: axis)
            let firstCount = rebalancedFirst.contiguousCount(along: axis)
            let secondCount = rebalancedSecond.contiguousCount(along: axis)
            let ratio = CGFloat(firstCount) / CGFloat(firstCount + secondCount)
            return .split(id: id, axis: nodeAxis, first: rebalancedFirst, second: rebalancedSecond, ratio: ratio)
        }
    }

    public func splitting(targetPaneId: UUID, newPaneId: UUID, axis: SplitAxis) -> SplitPaneNode {
        splittingWithRebalance(targetPaneId: targetPaneId, newPaneId: newPaneId, axis: axis).node
    }

    private func splittingWithRebalance(
        targetPaneId: UUID,
        newPaneId: UUID,
        axis: SplitAxis
    ) -> (node: SplitPaneNode, shouldRebalance: Bool) {
        switch self {
        case .leaf(let id):
            if id == targetPaneId {
                return (
                    .split(id: UUID(), axis: axis, first: .leaf(paneId: id), second: .leaf(paneId: newPaneId), ratio: 0.5),
                    true
                )
            }
            return (self, false)
        case .split(let id, let existingAxis, let first, let second, let ratio):
            let firstResult = first.splittingWithRebalance(targetPaneId: targetPaneId, newPaneId: newPaneId, axis: axis)
            let secondResult = second.splittingWithRebalance(targetPaneId: targetPaneId, newPaneId: newPaneId, axis: axis)
            let updated = SplitPaneNode.split(
                id: id,
                axis: existingAxis,
                first: firstResult.node,
                second: secondResult.node,
                ratio: ratio
            )
            if (firstResult.shouldRebalance || secondResult.shouldRebalance) && existingAxis == axis {
                return (updated.rebalanced(along: axis), true)
            }
            return (updated, false)
        }
    }

    public func removing(paneId: UUID) -> SplitPaneNode? {
        removingWithCollapsedAxis(paneId: paneId).node
    }

    private func removingWithCollapsedAxis(paneId: UUID) -> (node: SplitPaneNode?, collapsedAxis: SplitAxis?) {
        switch self {
        case .leaf(let id):
            return id == paneId ? (nil, nil) : (self, nil)
        case .split(let id, let axis, let first, let second, let ratio):
            let firstResult = first.removingWithCollapsedAxis(paneId: paneId)
            let secondResult = second.removingWithCollapsedAxis(paneId: paneId)
            switch (firstResult.node, secondResult.node) {
            case (nil, nil):
                return (nil, axis)
            case (let remaining?, nil):
                return (remaining, axis)
            case (nil, let remaining?):
                return (remaining, axis)
            case (let f?, let s?):
                let childCollapsedAxis = firstResult.collapsedAxis ?? secondResult.collapsedAxis
                let updated = SplitPaneNode.split(id: id, axis: axis, first: f, second: s, ratio: ratio)
                if let collapsedAxis = childCollapsedAxis, collapsedAxis == axis {
                    return (updated.rebalanced(along: axis), axis)
                }
                return (updated, nil)
            }
        }
    }

    public func updatingRatio(splitId: UUID, newRatio: CGFloat) -> SplitPaneNode {
        switch self {
        case .leaf:
            return self
        case .split(let id, let axis, let first, let second, let ratio):
            let clamped = min(max(newRatio, 0.2), 0.8)
            if id == splitId {
                return .split(id: id, axis: axis, first: first, second: second, ratio: clamped)
            }
            return .split(
                id: id,
                axis: axis,
                first: first.updatingRatio(splitId: splitId, newRatio: newRatio),
                second: second.updatingRatio(splitId: splitId, newRatio: newRatio),
                ratio: ratio
            )
        }
    }
}

public enum TerminalSessionStatus: Equatable, Sendable {
    case connecting
    case connected
    case disconnected(exitCode: Int32?)
    case failed(String)

    public var isConnected: Bool {
        if case .connected = self { return true }
        return false
    }
}

public struct TerminalTab: Identifiable, Equatable, Sendable {
    public let id: UUID
    public var title: String
    public var hostId: UUID?
    public var rootNode: SplitPaneNode
    public var activePaneId: UUID

    public init(id: UUID = UUID(), title: String, hostId: UUID? = nil, rootNode: SplitPaneNode, activePaneId: UUID) {
        self.id = id
        self.title = title
        self.hostId = hostId
        self.rootNode = rootNode
        self.activePaneId = activePaneId
    }
}

// MARK: - Command Palette Items

public struct CommandPaletteItem: Identifiable, Sendable {
    public enum Kind: Sendable {
        case connectHost(TermFlowCore.Host)
        case openSFTP(TermFlowCore.Host)
        case runSnippet(Snippet)
        case newLocalShell
        case togglePortForward(PortForwardRule)
        case navigate(VaultSidebarSection)
    }

    public let id: String
    public let title: String
    public let subtitle: String
    public let icon: String
    public let category: String
    public let kind: Kind
    public let score: Double
}

// MARK: - AppWorkspaceViewModel

@MainActor
public final class AppWorkspaceViewModel: ObservableObject {
    public let vault: VaultStore
    public let services: TermFlowServices
    public let updater: AppUpdateController

    @Published public var destination: WorkspaceDestination = .vaults
    @Published public var selectedVaultSection: VaultSidebarSection = .hosts
    @Published public var tabs: [TerminalTab] = []
    @Published public var paneControllers: [UUID: TerminalPaneController] = [:]
    @Published public var isCommandPalettePresented: Bool = false
    @Published public var isSnippetsDrawerOpen: Bool = false
    @Published public var isSnippetPickerOpen: Bool = false
    @Published public var selectedSFTPHostId: UUID?
    @Published public var tunnelStatuses: [UUID: TunnelStatus] = [:]
    @Published public var statusBannerMessage: String?

    private var cancellables = Set<AnyCancellable>()
    private var paneCancellables: [UUID: AnyCancellable] = [:]
    private var didApplyLaunchEnv = false
    private var _sftpController: SFTPController?
    private var activeTunnelBindings: [UUID: TunnelBindingIdentity] = [:]

    public var sftpController: SFTPController {
        if let existing = _sftpController {
            return existing
        }
        let created = SFTPController(
            sftpService: services.sftp,
            knownHosts: services.knownHosts,
            initialHostId: selectedSFTPHostId,
            hostResolver: { [weak self] hostId in
                guard let self else { return nil }
                if let hostId, let found = self.vault.hosts.first(where: { $0.id == hostId }) {
                    return found
                }
                return nil
            },
            configResolver: { [weak self] host in
                guard let self else { return SSHResolvedConfig(host: host) }
                return self.resolveSSHConfig(for: host)
            },
            onSelectedHostIdChanged: { [weak self] newId in
                guard let self, self.selectedSFTPHostId != newId else { return }
                self.selectedSFTPHostId = newId
            }
        )
        _sftpController = created
        return created
    }

    public convenience init(vault: VaultStore, services: TermFlowServices) {
        self.init(vault: vault, services: services, updateService: AppUpdateService())
    }

    public init(
        vault: VaultStore,
        services: TermFlowServices,
        updateService: any AppUpdateServiceProtocol
    ) {
        self.vault = vault
        self.services = services
        self.updater = AppUpdateController(vault: vault, service: updateService)
        self.selectedSFTPHostId = vault.hosts.first?.id

        vault.objectWillChange
            .sink { [weak self] _ in
                self?.objectWillChange.send()
            }
            .store(in: &cancellables)

        updater.objectWillChange
            .sink { [weak self] _ in
                self?.objectWillChange.send()
            }
            .store(in: &cancellables)

        Publishers.Merge3(
            vault.$hosts.dropFirst().map { _ in () },
            vault.$portForwards.dropFirst().map { _ in () },
            vault.$keys.dropFirst().map { _ in () }
        )
        .receive(on: RunLoop.main)
        .sink { [weak self] in
            guard let self else { return }
            self._sftpController?.reconcileWithVault()
            Task { @MainActor [weak self] in
                await self?.reconcileAfterVaultChange()
            }
        }
        .store(in: &cancellables)

        Task { [weak self] in
            guard let self else { return }
            await self.services.portForwards.setStatusChangeHandler { [weak self] ruleId, status in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.tunnelStatuses[ruleId] = status
                    switch status {
                    case .stopped, .failed:
                        self.activeTunnelBindings.removeValue(forKey: ruleId)
                    case .starting, .running:
                        break
                    }
                }
            }
        }
    }

    // MARK: - Theme & Palette

    public var activeTheme: TerminalTheme {
        if case .terminal(let tabId) = destination,
           let tab = tabs.first(where: { $0.id == tabId }),
           let hostId = tab.hostId,
           let host = vault.hosts.first(where: { $0.id == hostId }),
           let overrideId = host.themeId,
           !overrideId.isEmpty {
            return ThemeCatalog.theme(id: overrideId)
        }
        return ThemeCatalog.theme(id: vault.settings.themeId)
    }

    public var palette: AppChromePalette {
        AppChromePalette(theme: activeTheme)
    }

    public var activeTerminalTab: TerminalTab? {
        guard case .terminal(let tabId) = destination else { return nil }
        return tabs.first(where: { $0.id == tabId })
    }

    public var activePaneController: TerminalPaneController? {
        guard let tab = activeTerminalTab else { return nil }
        return paneControllers[tab.activePaneId]
    }

    public func snippetContext(for hostId: UUID?) -> SnippetTargetContext {
        guard let hostId else { return .local }
        if let host = vault.hosts.first(where: { $0.id == hostId }) {
            return .host(id: host.id, groupId: host.groupId)
        }
        return .host(id: hostId, groupId: nil)
    }

    public var activeTerminalSnippetContext: SnippetTargetContext? {
        guard let tab = activeTerminalTab else { return nil }
        let hostId = paneControllers[tab.activePaneId]?.hostId ?? tab.hostId
        return snippetContext(for: hostId)
    }

    public func applicableSnippets(for context: SnippetTargetContext) -> [Snippet] {
        vault.snippets.filter { $0.scope.isApplicable(to: context) }
    }

    public func prioritizedSnippets(for context: SnippetTargetContext, includeAll: Bool = false) -> [Snippet] {
        let base = includeAll ? vault.snippets : applicableSnippets(for: context)
        return base.sorted { lhs, rhs in
            let lDed = lhs.scope.isDedicated(to: context)
            let rDed = rhs.scope.isDedicated(to: context)
            if lDed != rDed { return lDed && !rDed }
            if includeAll {
                let lApp = lhs.scope.isApplicable(to: context)
                let rApp = rhs.scope.isApplicable(to: context)
                if lApp != rApp { return lApp && !rApp }
            }
            if lhs.usageCount != rhs.usageCount { return lhs.usageCount > rhs.usageCount }
            return lhs.label.localizedCaseInsensitiveCompare(rhs.label) == .orderedAscending
        }
    }

    // MARK: - Launch Environment (Deterministic Demo / Screenshot Capture)

    public func applyLaunchEnvironmentIfNeeded(environment: [String: String] = ProcessInfo.processInfo.environment) {
        guard !didApplyLaunchEnv else { return }
        didApplyLaunchEnv = true

        guard let initialView = environment["TERMFLOW_INITIAL_VIEW"]?.trimmingCharacters(in: .whitespacesAndNewlines),
              !initialView.isEmpty else {
            return
        }

        switch initialView {
        case "vaults":
            destination = .vaults
            selectedVaultSection = .hosts
        case "snippets":
            destination = .vaults
            selectedVaultSection = .snippets
        case "port-forwarding":
            destination = .vaults
            selectedVaultSection = .portForwarding
        case "settings":
            destination = .vaults
            selectedVaultSection = .settings
        case "sftp":
            destination = .sftp
        case "sftp-autoconnect":
            destination = .sftp
            sftpController.ensureInitialLoad(defaultHostId: vault.hosts.first?.id)
            sftpController.connectAndLoadRemote(path: ".")
        case "terminal-snippet-demo":
            let tab = openLocalShell(title: "Demo VPS")
            if let controller = paneControllers[tab.activePaneId] {
                let demoSnippets = vault.snippets.isEmpty ? SampleDataFactory.defaultSnapshot().snippets : vault.snippets
                controller.configureDemoSnippetPreview(
                    query: "pu",
                    snippets: demoSnippets,
                    settings: vault.settings
                )
            }
        default:
            break
        }
    }

    // MARK: - SSH Config Resolution

    private func resolveCredentials(for host: TermFlowCore.Host) -> (privateKeyPath: String?, password: String?, passphrase: String?) {
        var privateKeyPath: String? = nil
        var passphrase: String? = nil
        if host.authMethod == .privateKey {
            if let keyId = host.keyId, let keyEntry = vault.keys.first(where: { $0.id == keyId }) {
                privateKeyPath = keyEntry.privateKeyPath
                if let secretId = keyEntry.passphraseSecretId {
                    passphrase = try? vault.secrets.loadSecret(forKey: secretId)
                }
            }
        }

        var password: String? = nil
        if host.authMethod == .password, let secretId = host.passwordSecretId {
            password = try? vault.secrets.loadSecret(forKey: secretId)
        }

        return (privateKeyPath, password, passphrase)
    }

    public func resolveSSHConfig(for host: TermFlowCore.Host) -> SSHResolvedConfig {
        let jumpHost: TermFlowCore.Host? = host.jumpHostId.flatMap { jid in
            vault.hosts.first(where: { $0.id == jid && $0.id != host.id })
        }

        let targetCreds = resolveCredentials(for: host)
        let jumpConfig: SSHJumpConfig? = jumpHost.map { jHost in
            let jumpCreds = resolveCredentials(for: jHost)
            return SSHJumpConfig(
                host: jHost,
                privateKeyPath: jumpCreds.privateKeyPath,
                password: jumpCreds.password,
                passphrase: jumpCreds.passphrase
            )
        }

        return SSHResolvedConfig(
            host: host,
            jumpHost: jumpHost,
            jump: jumpConfig,
            privateKeyPath: targetCreds.privateKeyPath,
            password: targetCreds.password,
            passphrase: targetCreds.passphrase
        )
    }

    private func registerPaneController(_ pane: TerminalPaneController) {
        let historyStore = vault.commandHistory
        let scopeHostId = pane.hostId
        pane.commandHistoryProvider = {
            historyStore.commands(for: scopeHostId)
        }
        pane.recordCommandHistoryHandler = { command in
            historyStore.record(rawCommand: command, hostId: scopeHostId)
        }
        pane.snippetContextProvider = { [weak self] in
            self?.snippetContext(for: scopeHostId) ?? (scopeHostId.map { .host(id: $0, groupId: nil) } ?? .local)
        }

        if pane.isRemoteSession {
            let sftpService = services.sftp
            let launchBuilder = services.launchBuilder
            let fallbackConfig = pane.resolvedConfig

            if sftpService is SFTPClient {
                @MainActor
                final class CachedConfigBox {
                    var value: SSHResolvedConfig?
                }
                let persistentSession = PersistentSFTPSession(launchBuilder: launchBuilder)
                let configBox = CachedConfigBox()
                pane.directoryEntriesFetcher = { [weak self] directory in
                    let config: SSHResolvedConfig? = await MainActor.run {
                        if let existing = configBox.value {
                            return existing
                        }
                        if let self, let hostId = scopeHostId {
                            if let latestHost = self.vault.hosts.first(where: { $0.id == hostId }) {
                                let resolved = self.resolveSSHConfig(for: latestHost)
                                configBox.value = resolved
                                return resolved
                            }
                            return nil
                        }
                        configBox.value = fallbackConfig
                        return fallbackConfig
                    }
                    guard let config else { return [] }
                    let sftpPath = TerminalDirectoryCompletionCache.sftpPath(from: directory)
                    return try await persistentSession.listDirectory(config: config, remotePath: sftpPath)
                }
                pane.resetCompletionSessionHandler = {
                    configBox.value = nil
                    Task { await persistentSession.reset() }
                }
                pane.closeCompletionSessionSyncHandler = {
                    configBox.value = nil
                    persistentSession.closeSynchronously()
                }
                pane.closeCompletionSessionAsyncHandler = {
                    configBox.value = nil
                    await persistentSession.close()
                }
            } else {
                pane.directoryEntriesFetcher = { [weak self] directory in
                    let config: SSHResolvedConfig? = await MainActor.run {
                        if let self, let hostId = scopeHostId {
                            if let latestHost = self.vault.hosts.first(where: { $0.id == hostId }) {
                                return self.resolveSSHConfig(for: latestHost)
                            }
                            return nil
                        }
                        return fallbackConfig
                    }
                    guard let config else { return [] }
                    let sftpPath = TerminalDirectoryCompletionCache.sftpPath(from: directory)
                    return try await sftpService.listDirectory(config: config, remotePath: sftpPath)
                }
            }
        } else {
            let localBrowser = LocalFileBrowser()
            pane.directoryEntriesFetcher = { directory in
                let url = TerminalDirectoryCompletionCache.localURL(from: directory)
                return try await Task.detached(priority: .userInitiated) {
                    try localBrowser.listDirectory(at: url)
                }.value
            }
        }

        paneControllers[pane.id] = pane
        paneCancellables[pane.id] = pane.$sessionStatus
            .sink { [weak self] _ in
                self?.objectWillChange.send()
            }
    }

    private func unregisterPaneController(id: UUID) -> TerminalPaneController? {
        paneCancellables.removeValue(forKey: id)?.cancel()
        return paneControllers.removeValue(forKey: id)
    }

    // MARK: - Terminal Tabs & Split Panes

    @discardableResult
    public func openLocalShell(title: String = "本地终端") -> TerminalTab {
        let pane = TerminalPaneController(
            title: title,
            host: nil,
            resolvedConfig: nil,
            minQueryLength: vault.settings.inlineSnippetMinChars
        )
        registerPaneController(pane)
        let tab = TerminalTab(
            title: title,
            hostId: nil,
            rootNode: .leaf(paneId: pane.id),
            activePaneId: pane.id
        )
        tabs.append(tab)
        destination = .terminal(tabId: tab.id)
        return tab
    }

    @discardableResult
    public func connectToHost(_ host: TermFlowCore.Host) -> TerminalTab {
        let config = resolveSSHConfig(for: host)
        let pane = TerminalPaneController(
            title: host.label,
            host: host,
            resolvedConfig: config,
            minQueryLength: vault.settings.inlineSnippetMinChars
        )
        registerPaneController(pane)
        let tab = TerminalTab(
            title: host.label,
            hostId: host.id,
            rootNode: .leaf(paneId: pane.id),
            activePaneId: pane.id
        )
        tabs.append(tab)
        destination = .terminal(tabId: tab.id)
        vault.markHostConnected(id: host.id)
        return tab
    }

    @discardableResult
    public func splitActivePane(axis: SplitAxis) -> UUID? {
        guard case .terminal(let tabId) = destination,
              let tabIdx = tabs.firstIndex(where: { $0.id == tabId }) else {
            return nil
        }
        let currentTab = tabs[tabIdx]
        let sourcePane = paneControllers[currentTab.activePaneId]
        let newPane: TerminalPaneController
        if let sourceHostId = sourcePane?.hostId {
            if let latestHost = vault.hosts.first(where: { $0.id == sourceHostId }) {
                let config = resolveSSHConfig(for: latestHost)
                newPane = TerminalPaneController(
                    title: latestHost.label,
                    hostId: latestHost.id,
                    host: latestHost,
                    resolvedConfig: config,
                    minQueryLength: vault.settings.inlineSnippetMinChars
                )
            } else {
                newPane = TerminalPaneController(
                    title: sourcePane?.title ?? "已删除主机",
                    hostId: sourceHostId,
                    host: nil,
                    resolvedConfig: nil,
                    minQueryLength: vault.settings.inlineSnippetMinChars
                )
            }
        } else {
            newPane = TerminalPaneController(
                title: "本地终端",
                hostId: nil,
                host: nil,
                resolvedConfig: nil,
                minQueryLength: vault.settings.inlineSnippetMinChars
            )
        }
        registerPaneController(newPane)
        tabs[tabIdx].rootNode = currentTab.rootNode.splitting(
            targetPaneId: currentTab.activePaneId,
            newPaneId: newPane.id,
            axis: axis
        )
        tabs[tabIdx].activePaneId = newPane.id
        return newPane.id
    }

    public func focusPane(tabId: UUID, paneId: UUID) {
        guard let idx = tabs.firstIndex(where: { $0.id == tabId }) else { return }
        if tabs[idx].rootNode.allPaneIds.contains(paneId) {
            tabs[idx].activePaneId = paneId
            paneControllers[paneId]?.requestFocus()
        }
    }

    public func focusPaneIfPresent(paneId: UUID) {
        guard let idx = tabs.firstIndex(where: { $0.rootNode.allPaneIds.contains(paneId) }) else {
            paneControllers[paneId]?.requestFocus()
            return
        }
        tabs[idx].activePaneId = paneId
        paneControllers[paneId]?.requestFocus()
    }

    public func updateSplitRatio(tabId: UUID, splitId: UUID, ratio: CGFloat) {
        guard let idx = tabs.firstIndex(where: { $0.id == tabId }) else { return }
        tabs[idx].rootNode = tabs[idx].rootNode.updatingRatio(splitId: splitId, newRatio: ratio)
    }

    public func closePane(tabId: UUID, paneId: UUID) {
        guard let idx = tabs.firstIndex(where: { $0.id == tabId }) else { return }
        if let controller = unregisterPaneController(id: paneId) {
            controller.terminateSession(using: services.launchBuilder)
        }
        if let updatedTree = tabs[idx].rootNode.removing(paneId: paneId) {
            tabs[idx].rootNode = updatedTree
            if tabs[idx].activePaneId == paneId, let firstId = updatedTree.allPaneIds.first {
                tabs[idx].activePaneId = firstId
                paneControllers[firstId]?.requestFocus()
            }
        } else {
            closeTab(id: tabId)
        }
    }

    public func closeActivePaneOrTab() {
        guard let tab = activeTerminalTab else { return }
        closePane(tabId: tab.id, paneId: tab.activePaneId)
    }

    public func closeTab(id: UUID) {
        guard let idx = tabs.firstIndex(where: { $0.id == id }) else { return }
        let removed = tabs.remove(at: idx)
        for paneId in removed.rootNode.allPaneIds {
            if let controller = unregisterPaneController(id: paneId) {
                controller.terminateSession(using: services.launchBuilder)
            }
        }
        if case .terminal(let activeId) = destination, activeId == id {
            if !tabs.isEmpty {
                let nextIndex = min(idx, tabs.count - 1)
                destination = .terminal(tabId: tabs[nextIndex].id)
            } else {
                destination = .vaults
            }
        }
    }

    public func tabStatus(for tab: TerminalTab) -> TerminalSessionStatus {
        paneControllers[tab.activePaneId]?.sessionStatus ?? .connecting
    }

    // MARK: - SFTP & Snippets Dispatch

    public func openSFTP(for host: TermFlowCore.Host) {
        if sftpController.selectHost(host.id) {
            selectedSFTPHostId = host.id
        }
        destination = .sftp
    }

    public func runSnippetInActiveTerminal(_ snippet: Snippet, execute: Bool = true) {
        let controller: TerminalPaneController
        if let active = activePaneController {
            controller = active
        } else if let firstTab = tabs.first, let existing = paneControllers[firstTab.activePaneId] {
            destination = .terminal(tabId: firstTab.id)
            controller = existing
        } else {
            let tab = openLocalShell()
            guard let created = paneControllers[tab.activePaneId] else { return }
            controller = created
        }

        switch controller.sessionStatus {
        case .disconnected, .failed:
            statusBannerMessage = "当前终端已断开连接，请重连后再执行代码片段"
            return
        case .connecting, .connected:
            break
        }

        controller.triggerExternalSnippet(snippet, execute: execute) { [weak self] snippetId in
            self?.vault.recordSnippetUsage(id: snippetId)
        }
        if controller.pendingVariablePrompt == nil {
            controller.requestFocus()
        }
    }

    public func toggleFindInActiveTerminal() {
        guard let controller = activePaneController else { return }
        controller.toggleSearchBar()
    }

    // MARK: - Port Forwarding

    public func toggleTunnel(_ rule: PortForwardRule) async {
        let current = tunnelStatuses[rule.id] ?? .stopped
        if case .starting = current {
            return
        }
        if case .running = current {
            await services.portForwards.stop(ruleId: rule.id)
            activeTunnelBindings.removeValue(forKey: rule.id)
            tunnelStatuses[rule.id] = .stopped
            return
        }
        guard let host = vault.hosts.first(where: { $0.id == rule.hostId }) else {
            activeTunnelBindings.removeValue(forKey: rule.id)
            tunnelStatuses[rule.id] = .failed("未找到目标主机")
            return
        }
        tunnelStatuses[rule.id] = .starting
        let config = resolveSSHConfig(for: host)
        activeTunnelBindings[rule.id] = TunnelBindingIdentity(rule: rule, config: config)
        do {
            let status = try await services.portForwards.start(rule: rule, config: config)
            tunnelStatuses[rule.id] = status
            switch status {
            case .stopped, .failed:
                activeTunnelBindings.removeValue(forKey: rule.id)
            case .starting, .running:
                break
            }
        } catch {
            activeTunnelBindings.removeValue(forKey: rule.id)
            tunnelStatuses[rule.id] = .failed(error.localizedDescription)
        }
    }

    public func deletePortForward(_ rule: PortForwardRule) async {
        await services.portForwards.stop(ruleId: rule.id)
        activeTunnelBindings.removeValue(forKey: rule.id)
        tunnelStatuses.removeValue(forKey: rule.id)
        vault.deletePortForward(id: rule.id)
    }

    public func deleteHost(id: UUID) async {
        await deleteHosts(ids: [id])
    }

    public func deleteHosts(ids: Set<UUID>) async {
        guard !ids.isEmpty else { return }
        let associatedRules = vault.portForwards.filter { ids.contains($0.hostId) }
        for rule in associatedRules {
            await services.portForwards.stop(ruleId: rule.id)
            activeTunnelBindings.removeValue(forKey: rule.id)
            tunnelStatuses.removeValue(forKey: rule.id)
        }
        if let selectedId = selectedSFTPHostId, ids.contains(selectedId) {
            if sftpController.selectHost(nil) {
                selectedSFTPHostId = nil
            }
        }
        vault.deleteHosts(ids: ids)
    }

    public func refreshTunnelStatuses() async {
        tunnelStatuses = await services.portForwards.allStatuses()
    }

    public func reconcileAfterVaultChange() async {
        _sftpController?.reconcileWithVault()

        if let selectedId = selectedSFTPHostId,
           !vault.hosts.contains(where: { $0.id == selectedId }) {
            let fallbackId = vault.hosts.first?.id
            if let sftp = _sftpController {
                if sftp.selectHost(fallbackId) {
                    selectedSFTPHostId = fallbackId
                }
            } else {
                selectedSFTPHostId = fallbackId
            }
        }

        let serviceStatuses = await services.portForwards.allStatuses()
        var candidateRuleIds = Set(activeTunnelBindings.keys)
        for (ruleId, status) in tunnelStatuses {
            if case .running = status { candidateRuleIds.insert(ruleId) }
            if case .starting = status { candidateRuleIds.insert(ruleId) }
        }
        for (ruleId, status) in serviceStatuses {
            switch status {
            case .running, .starting:
                candidateRuleIds.insert(ruleId)
            case .stopped, .failed:
                break
            }
        }

        let rulesById = Dictionary(uniqueKeysWithValues: vault.portForwards.map { ($0.id, $0) })
        let hostsById = Dictionary(uniqueKeysWithValues: vault.hosts.map { ($0.id, $0) })

        for ruleId in candidateRuleIds {
            guard let rule = rulesById[ruleId] else {
                activeTunnelBindings.removeValue(forKey: ruleId)
                tunnelStatuses.removeValue(forKey: ruleId)
                await services.portForwards.stop(ruleId: ruleId)
                continue
            }
            guard let host = hostsById[rule.hostId] else {
                activeTunnelBindings.removeValue(forKey: ruleId)
                tunnelStatuses[ruleId] = .stopped
                await services.portForwards.stop(ruleId: ruleId)
                continue
            }
            if let oldBinding = activeTunnelBindings[ruleId] {
                let newBinding = TunnelBindingIdentity(rule: rule, config: resolveSSHConfig(for: host))
                if newBinding != oldBinding {
                    activeTunnelBindings.removeValue(forKey: ruleId)
                    tunnelStatuses[ruleId] = .stopped
                    await services.portForwards.stop(ruleId: ruleId)
                }
            }
        }
    }

    public func importVaultBackup(data: Data, merge: Bool) async throws -> VaultImportReport {
        let report = try vault.importSnapshotWithReport(data, merge: merge)
        await reconcileAfterVaultChange()
        return report
    }

    @discardableResult
    public func loadSampleData() async throws -> VaultImportReport {
        let report = try vault.loadSampleData(merge: true)
        await reconcileAfterVaultChange()
        return report
    }

    public var hasActiveAsyncShutdownWork: Bool {
        _sftpController?.hasActiveRemoteTasks == true
            || paneControllers.values.contains(where: { $0.hasActiveRemoteCompletionTasks })
    }

    public func shutdownAllSessionsAsync(timeoutNanoseconds: UInt64 = 1_500_000_000) async {
        updater.cancelBackgroundTasks()
        var sftpFinishedInTime = true
        if let sftp = _sftpController {
            sftpFinishedInTime = await sftp.cancelAndAwaitRemoteTasks(timeoutNanoseconds: timeoutNanoseconds)
        }
        for (_, controller) in paneControllers where controller.hasActiveRemoteCompletionTasks {
            let paneFinished = await controller.cancelAndAwaitRemoteCompletionTasks(timeoutNanoseconds: timeoutNanoseconds)
            if !paneFinished {
                sftpFinishedInTime = false
            }
        }
        if !sftpFinishedInTime {
            Self.forceKillDirectSFTPChildren()
        }
        for (_, controller) in paneControllers {
            controller.terminateSession(using: services.launchBuilder)
        }
        services.portForwards.stopAllSynchronously()
        services.launchBuilder.cleanupOwnedAskPassDirectories()
        vault.flushPendingSaveSynchronously()
    }

    private static func forceKillDirectSFTPChildren() {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/pkill")
        proc.arguments = ["-KILL", "-P", "\(getpid())", "-x", "sftp"]
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        try? proc.run()
        proc.waitUntilExit()
    }

    public func shutdownAllSessions() {
        updater.cancelBackgroundTasks()
        _sftpController?.cancelAllTasks()
        for (_, controller) in paneControllers {
            controller.terminateSession(using: services.launchBuilder)
        }
        services.portForwards.stopAllSynchronously()
        vault.flushPendingSaveSynchronously()
    }

    // MARK: - Command Palette Search

    public func searchCommandPalette(query: String) -> [CommandPaletteItem] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        var items: [CommandPaletteItem] = []

        func matchScore(_ text: String) -> Double? {
            if trimmed.isEmpty { return 10.0 }
            let lower = text.lowercased()
            if lower == trimmed { return 100.0 }
            if lower.hasPrefix(trimmed) { return 85.0 }
            if lower.contains(trimmed) { return 65.0 }
            // Subsequence check
            var qIdx = trimmed.startIndex
            for ch in lower {
                if ch == trimmed[qIdx] {
                    qIdx = trimmed.index(after: qIdx)
                    if qIdx == trimmed.endIndex {
                        return 40.0
                    }
                }
            }
            return nil
        }

        // Quick action: New Local Shell
        if let s = matchScore("新建本地终端 new local shell zsh terminal") {
            items.append(CommandPaletteItem(
                id: "action.local-shell",
                title: "新建本地终端",
                subtitle: vault.settings.defaultShell,
                icon: "terminal.fill",
                category: "操作",
                kind: .newLocalShell,
                score: s + 15
            ))
        }

        // Hosts (Connect + SFTP)
        for host in vault.hosts {
            let hay = "\(host.label) \(host.username)@\(host.hostname) \(host.tags.joined(separator: " "))"
            if let s = matchScore(hay) {
                items.append(CommandPaletteItem(
                    id: "host.connect.\(host.id.uuidString)",
                    title: host.label,
                    subtitle: "\(host.username)@\(host.hostname):\(host.port)",
                    icon: "bolt.horizontal.circle.fill",
                    category: "SSH 主机",
                    kind: .connectHost(host),
                    score: s + (host.isFavorite ? 12 : 6)
                ))
            }
            if !trimmed.isEmpty, let s = matchScore("sftp \(host.label) \(host.hostname)") {
                items.append(CommandPaletteItem(
                    id: "host.sftp.\(host.id.uuidString)",
                    title: "SFTP: \(host.label)",
                    subtitle: "浏览 \(host.hostname) 远程文件",
                    icon: "folder.fill",
                    category: "SFTP",
                    kind: .openSFTP(host),
                    score: s + 2
                ))
            }
        }

        // Snippets (scoped to active terminal context when inside a terminal tab)
        let snippetMatcher = SnippetMatcher()
        let activeContext = activeTerminalSnippetContext
        let candidateSnippets = activeContext.map { applicableSnippets(for: $0) } ?? vault.snippets
        if trimmed.isEmpty {
            let ordered = activeContext.map { prioritizedSnippets(for: $0, includeAll: false) }
                ?? candidateSnippets.sorted(by: { $0.usageCount > $1.usageCount })
            for snippet in ordered.prefix(6) {
                let isDedicated = activeContext.map { snippet.scope.isDedicated(to: $0) } ?? false
                let scopePrefix = isDedicated ? "专属 · " : ""
                items.append(CommandPaletteItem(
                    id: "snippet.\(snippet.id.uuidString)",
                    title: snippet.command,
                    subtitle: "\(scopePrefix)\(snippet.label) · \(snippet.categoryDisplayPath)",
                    icon: "curlybraces",
                    category: "代码片段",
                    kind: .runSnippet(snippet),
                    score: 12.0 + (isDedicated ? 2.5 : 0.0) + Double(min(snippet.usageCount, 20)) * 0.2
                ))
            }
        } else {
            let matches = snippetMatcher.match(query: trimmed, in: candidateSnippets, limit: 8)
            var matchedSnippetIds = Set<UUID>()
            for match in matches {
                matchedSnippetIds.insert(match.snippet.id)
                let isDedicated = activeContext.map { match.snippet.scope.isDedicated(to: $0) } ?? false
                let scopePrefix = isDedicated ? "专属 · " : ""
                items.append(CommandPaletteItem(
                    id: "snippet.\(match.snippet.id.uuidString)",
                    title: match.snippet.command,
                    subtitle: "\(scopePrefix)\(match.snippet.label) · \(match.snippet.categoryDisplayPath)",
                    icon: "curlybraces",
                    category: "代码片段",
                    kind: .runSnippet(match.snippet),
                    score: min(92.0, match.score * 0.6 + 25.0) + (isDedicated ? 5.0 : 0.0)
                ))
            }
            if matchedSnippetIds.count < 8 {
                let remaining = 8 - matchedSnippetIds.count
                let metadataHits = candidateSnippets.filter { snippet in
                    guard !matchedSnippetIds.contains(snippet.id) else { return false }
                    return snippet.categoryDisplayPath.localizedCaseInsensitiveContains(trimmed)
                        || snippet.tags.contains { $0.localizedCaseInsensitiveContains(trimmed) }
                }.prefix(remaining)
                for snippet in metadataHits {
                    let isDedicated = activeContext.map { snippet.scope.isDedicated(to: $0) } ?? false
                    let scopePrefix = isDedicated ? "专属 · " : ""
                    items.append(CommandPaletteItem(
                        id: "snippet.\(snippet.id.uuidString)",
                        title: snippet.command,
                        subtitle: "\(scopePrefix)\(snippet.label) · \(snippet.categoryDisplayPath)",
                        icon: "curlybraces",
                        category: "代码片段",
                        kind: .runSnippet(snippet),
                        score: 24.0 + (isDedicated ? 4.0 : 0.0) + Double(min(snippet.usageCount, 20)) * 0.1
                    ))
                }
            }
        }

        // Port Forwards
        for rule in vault.portForwards {
            if let s = matchScore("端口转发 隧道 tunnel port forward \(rule.label) \(rule.localPort)") {
                items.append(CommandPaletteItem(
                    id: "tunnel.\(rule.id.uuidString)",
                    title: rule.label,
                    subtitle: "\(rule.direction.rawValue.uppercased()) :\(rule.localPort) → \(rule.remoteHost):\(rule.remotePort)",
                    icon: "arrow.left.arrow.right.circle",
                    category: "端口转发",
                    kind: .togglePortForward(rule),
                    score: s
                ))
            }
        }

        // Navigation sections
        for section in VaultSidebarSection.allCases {
            if let s = matchScore("打开 跳转 go to \(section.title) \(section.rawValue)") {
                items.append(CommandPaletteItem(
                    id: "nav.\(section.rawValue)",
                    title: "打开 \(section.title)",
                    subtitle: "Vaults → \(section.title)",
                    icon: section.icon,
                    category: "导航",
                    kind: .navigate(section),
                    score: s - 5
                ))
            }
        }

        return items.sorted { lhs, rhs in
            if lhs.score != rhs.score { return lhs.score > rhs.score }
            return lhs.title < rhs.title
        }
    }

    public func executeCommandPaletteItem(_ item: CommandPaletteItem) {
        isCommandPalettePresented = false
        switch item.kind {
        case .connectHost(let host):
            connectToHost(host)
        case .openSFTP(let host):
            openSFTP(for: host)
        case .runSnippet(let snippet):
            runSnippetInActiveTerminal(snippet, execute: vault.settings.snippetEnterBehavior == .insertAndRun)
        case .newLocalShell:
            openLocalShell()
        case .togglePortForward(let rule):
            Task { await toggleTunnel(rule) }
        case .navigate(let section):
            selectedVaultSection = section
            destination = .vaults
        }
    }
}
