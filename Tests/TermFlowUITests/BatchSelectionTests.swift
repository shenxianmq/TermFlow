import XCTest
@testable import TermFlowUI
import TermFlowCore

private actor BatchMockPortForwardService: PortForwardServiceProtocol {
    private var statuses: [UUID: TunnelStatus] = [:]
    private(set) var stoppedRuleIds: [UUID] = []

    func start(rule: PortForwardRule, config: SSHResolvedConfig) async throws -> TunnelStatus {
        let status = TunnelStatus.running(pid: 9001)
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

private struct BatchMockLaunchBuilder: SSHLaunchBuilderProtocol {
    func buildSSHLaunch(config: SSHResolvedConfig) throws -> SSHLaunchSpec {
        SSHLaunchSpec(executablePath: "/usr/bin/true", arguments: [])
    }

    func buildLocalShellLaunch(shellPath: String, workingDirectory: String?) -> SSHLaunchSpec {
        SSHLaunchSpec(executablePath: "/usr/bin/true", arguments: [])
    }

    func cleanup(_ spec: SSHLaunchSpec) {}
    func cleanupOrphanAskPassDirectories() {}
}

private struct BatchMockSFTPService: SFTPServiceProtocol {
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

private struct BatchMockKeyGenerator: SSHKeyGeneratorProtocol {
    func generateKeyPair(label: String, type: String, destinationDirectory: URL, passphrase: String?) async throws -> SSHKeyEntry {
        SSHKeyEntry(label: label, privateKeyPath: "/tmp/\(label)", publicKeyContent: "", keyType: type, fingerprint: "SHA256:test")
    }

    func inspectPublicKey(at privateKeyPath: String) async throws -> (publicKey: String, fingerprint: String, keyType: String) {
        ("", "SHA256:test", "ed25519")
    }
}

@MainActor
final class BatchSelectionTests: XCTestCase {

    func testBatchSelectionReducerToggleRangeSelectAllAndReconcile() {
        let ids = (0..<5).map { _ in UUID() }
        var selected: Set<UUID> = []
        var anchor: UUID?

        // Single click selects item 1 and sets anchor
        BatchSelectionReducer.applyClick(
            id: ids[1],
            in: ids,
            selectedIds: &selected,
            anchorId: &anchor,
            shiftPressed: false
        )
        XCTAssertEqual(selected, [ids[1]])
        XCTAssertEqual(anchor, ids[1])

        // Shift-click item 3 selects contiguous range 1...3
        BatchSelectionReducer.applyClick(
            id: ids[3],
            in: ids,
            selectedIds: &selected,
            anchorId: &anchor,
            shiftPressed: true
        )
        XCTAssertEqual(selected, [ids[1], ids[2], ids[3]])
        XCTAssertEqual(anchor, ids[1])

        // Reverse Shift-click item 0 extends range 0...1 while preserving earlier picks
        BatchSelectionReducer.applyClick(
            id: ids[0],
            in: ids,
            selectedIds: &selected,
            anchorId: &anchor,
            shiftPressed: true
        )
        XCTAssertEqual(selected, [ids[0], ids[1], ids[2], ids[3]])

        // Toggle off item 2
        BatchSelectionReducer.applyClick(
            id: ids[2],
            in: ids,
            selectedIds: &selected,
            anchorId: &anchor,
            shiftPressed: false
        )
        XCTAssertEqual(selected, [ids[0], ids[1], ids[3]])
        XCTAssertEqual(anchor, ids[2])

        // Toggle select all selects every visible item; toggling again clears all
        XCTAssertFalse(BatchSelectionReducer.isAllSelected(visibleIds: ids, selectedIds: selected))
        BatchSelectionReducer.toggleSelectAll(visibleIds: ids, selectedIds: &selected, anchorId: &anchor)
        XCTAssertTrue(BatchSelectionReducer.isAllSelected(visibleIds: ids, selectedIds: selected))
        XCTAssertEqual(selected, Set(ids))

        // Reconciling to a narrower filter drops hidden IDs and stale anchor
        let filtered = [ids[1], ids[2]]
        BatchSelectionReducer.reconcile(visibleIds: filtered, selectedIds: &selected, anchorId: &anchor)
        XCTAssertEqual(selected, Set(filtered))
        XCTAssertNil(anchor)

        // Toggle select all on fully selected filtered set clears selection
        BatchSelectionReducer.toggleSelectAll(visibleIds: filtered, selectedIds: &selected, anchorId: &anchor)
        XCTAssertTrue(selected.isEmpty)
        XCTAssertFalse(BatchSelectionReducer.isAllSelected(visibleIds: [], selectedIds: selected))
    }

    func testWorkspaceBatchDeleteHostsStopsPortForwardsAndClearsSFTPSelection() async {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("TermFlowBatchDeleteTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let portForwards = BatchMockPortForwardService()
        let vault = VaultStore(dataDirectory: tempDir, secrets: InMemorySecretStore())
        let h1 = Host(label: "Node A", hostname: "10.0.1.1")
        let h2 = Host(label: "Node B", hostname: "10.0.1.2")
        let h3 = Host(label: "Node C", hostname: "10.0.1.3")
        vault.upsertHosts([h1, h2, h3])

        let r1 = PortForwardRule(label: "R1", hostId: h1.id, direction: .local, localPort: 15432, remoteHost: "127.0.0.1", remotePort: 5432)
        let r2 = PortForwardRule(label: "R2", hostId: h2.id, direction: .local, localPort: 16379, remoteHost: "127.0.0.1", remotePort: 6379)
        let r3 = PortForwardRule(label: "R3", hostId: h3.id, direction: .local, localPort: 18080, remoteHost: "127.0.0.1", remotePort: 8080)
        vault.upsertPortForward(r1)
        vault.upsertPortForward(r2)
        vault.upsertPortForward(r3)

        let services = TermFlowServices(
            launchBuilder: BatchMockLaunchBuilder(),
            sftp: BatchMockSFTPService(),
            portForwards: portForwards,
            keyGenerator: BatchMockKeyGenerator(),
            knownHosts: KnownHostsManager(fileURL: tempDir.appendingPathComponent("known_hosts"))
        )
        let workspace = AppWorkspaceViewModel(vault: vault, services: services)
        workspace.selectedSFTPHostId = h1.id

        await workspace.deleteHosts(ids: [h1.id, h2.id])

        XCTAssertEqual(vault.hosts.map(\.id), [h3.id])
        XCTAssertEqual(vault.portForwards.map(\.id), [r3.id])
        XCTAssertNil(workspace.selectedSFTPHostId)

        let stopped = await portForwards.stoppedRuleIds
        XCTAssertEqual(Set(stopped), Set([r1.id, r2.id]))
    }
}
