import XCTest
@testable import TermFlowCore
@testable import TermFlowEngine
@testable import TermFlowUI

private actor HostKeyMismatchFlakySFTPService: SFTPServiceProtocol {
    private let knownHostsPath: String
    private var attempts = 0

    init(knownHostsPath: String) {
        self.knownHostsPath = knownHostsPath
    }

    var attemptCount: Int {
        attempts
    }

    func listDirectory(config: SSHResolvedConfig, remotePath: String) async throws -> [SFTPEntry] {
        attempts += 1
        let current = attempts

        if current == 1 {
            let stderr = """
            @@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@
            @    WARNING: REMOTE HOST IDENTIFICATION HAS CHANGED!     @
            @@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@
            The fingerprint for the ED25519 key sent by the remote host is
            SHA256:6YvW9s+uMW2U2ElwPgBOcF6vehO8j2FBH36EBUIp0Ss.
            Offending ED25519 key in \(knownHostsPath):1
            Host key for \(config.host.hostname) has changed and you have requested strict checking.
            Host key verification failed.
            """
            throw TermFlowEngineError.processFailed(command: "sftp", exitCode: 255, stderr: stderr)
        }

        return [
            SFTPEntry(
                name: "etc",
                fullPath: "/etc",
                isDirectory: true,
                size: 4096,
                permissions: "drwxr-xr-x",
                modifiedDate: nil
            )
        ]
    }

    func upload(config: SSHResolvedConfig, localURL: URL, remotePath: String, progress: (@Sendable (SFTPTransferProgress) -> Void)?) async throws {}
    func download(config: SSHResolvedConfig, remotePath: String, localURL: URL, progress: (@Sendable (SFTPTransferProgress) -> Void)?) async throws {}
    func makeDirectory(config: SSHResolvedConfig, remotePath: String) async throws {}
    func rename(config: SSHResolvedConfig, oldPath: String, newPath: String) async throws {}
    func remove(config: SSHResolvedConfig, remotePath: String, isDirectory: Bool) async throws {}
    func chmod(config: SSHResolvedConfig, remotePath: String, octalPermissions: String) async throws {}
    func readTextFile(config: SSHResolvedConfig, remotePath: String, maxBytes: Int) async throws -> String { "" }
    func writeTextFile(config: SSHResolvedConfig, remotePath: String, content: String) async throws {}
}

private struct HostKeyTestLaunchBuilder: SSHLaunchBuilderProtocol {
    func buildSSHLaunch(config: SSHResolvedConfig) throws -> SSHLaunchSpec {
        SSHLaunchSpec(executablePath: "/usr/bin/true", arguments: [], environment: [:])
    }
    func buildInteractiveSSHLaunch(config: SSHResolvedConfig, requiresAuthSentinel: Bool) throws -> SSHLaunchSpec {
        SSHLaunchSpec(executablePath: "/usr/bin/true", arguments: [], environment: [:])
    }
    func buildLocalShellLaunch(shellPath: String, workingDirectory: String?) -> SSHLaunchSpec {
        SSHLaunchSpec(executablePath: "/usr/bin/true", arguments: [], environment: [:])
    }
    func cleanup(_ spec: SSHLaunchSpec) {}
    func cleanupOwnedAskPassDirectories() {}
}

private struct HostKeyTestPortForwardService: PortForwardServiceProtocol {
    func start(rule: PortForwardRule, config: SSHResolvedConfig) async throws -> TunnelStatus { .stopped }
    func stop(ruleId: UUID) async {}
    func stopAll() async {}
    func stopAllSynchronously() {}
    func status(for ruleId: UUID) async -> TunnelStatus { .stopped }
    func allStatuses() async -> [UUID: TunnelStatus] { [:] }
}

private struct HostKeyTestKeyGenerator: SSHKeyGeneratorProtocol {
    func generateKeyPair(
        label: String,
        type: String,
        destinationDirectory: URL,
        passphrase: String?
    ) async throws -> SSHKeyEntry {
        SSHKeyEntry(
            label: label,
            privateKeyPath: destinationDirectory.appendingPathComponent(label).path,
            publicKeyContent: "ssh-ed25519 AAAA test",
            keyType: type,
            fingerprint: "SHA256:test"
        )
    }

    func inspectPublicKey(at privateKeyPath: String) async throws -> (publicKey: String, fingerprint: String, keyType: String) {
        ("ssh-ed25519 AAAA test", "SHA256:test", "ed25519")
    }
}

@MainActor
final class SSHHostKeyMismatchUITests: XCTestCase {
    func testTerminalDetectsHostKeyMismatchRemovesEntryAndReconnects() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("TermFlowUITests-HostKeyTerminal-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let knownHostsURL = tempDir.appendingPathComponent("known_hosts")
        let initialKnownHosts = [
            "192.168.1.2 ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIKeepMe111111111111111111111111",
            "10.10.10.1 ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIStaleKeyFor1010101111111111111"
        ].joined(separator: "\n") + "\n"
        try initialKnownHosts.write(to: knownHostsURL, atomically: true, encoding: .utf8)

        let knownHosts = KnownHostsManager(fileURL: knownHostsURL)
        let vault = VaultStore(dataDirectory: tempDir, secrets: InMemorySecretStore(), seedSampleDataIfEmpty: false)
        let host = TermFlowCore.Host(label: "Router", hostname: "10.10.10.1", port: 22, username: "root")
        vault.upsertHost(host)

        let services = TermFlowServices(
            launchBuilder: HostKeyTestLaunchBuilder(),
            sftp: HostKeyMismatchFlakySFTPService(knownHostsPath: knownHostsURL.path),
            portForwards: HostKeyTestPortForwardService(),
            keyGenerator: HostKeyTestKeyGenerator(),
            knownHosts: knownHosts
        )
        let workspace = AppWorkspaceViewModel(vault: vault, services: services)
        let controller = TerminalPaneController(title: host.label, hostId: host.id, host: host)
        let termView = TermFlowSwiftTermView(
            frame: CGRect(x: 0, y: 0, width: 640, height: 320),
            controller: controller,
            workspace: workspace
        )

        var reconnectTriggeredCount = 0
        controller.reconnectHandler = {
            reconnectTriggeredCount += 1
        }

        let sshErrorOutput = """
        @@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@
        @    WARNING: REMOTE HOST IDENTIFICATION HAS CHANGED!     @
        @@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@
        The fingerprint for the ED25519 key sent by the remote host is
        SHA256:6YvW9s+uMW2U2ElwPgBOcF6vehO8j2FBH36EBUIp0Ss.
        Offending ED25519 key in \(knownHostsURL.path):2
        Host key for 10.10.10.1 has changed and you have requested strict checking.
        Host key verification failed.
        """
        termView.simulateProcessTerminatedForTesting(exitCode: 255, outputOverride: sshErrorOutput)

        XCTAssertEqual(controller.sessionStatus, .disconnected(exitCode: 255))
        XCTAssertTrue(controller.isHostKeyMismatchPromptPresented)
        let mismatch = try XCTUnwrap(controller.hostKeyMismatch)
        XCTAssertEqual(mismatch.hostIdentifier, "10.10.10.1")
        XCTAssertEqual(mismatch.offendingLineNumber, 2)
        XCTAssertEqual(mismatch.fingerprint, "SHA256:6YvW9s+uMW2U2ElwPgBOcF6vehO8j2FBH36EBUIp0Ss")

        let resolved = controller.resolveHostKeyMismatchAndReconnect(using: knownHosts)
        XCTAssertTrue(resolved)
        XCTAssertFalse(controller.isHostKeyMismatchPromptPresented)
        XCTAssertNil(controller.hostKeyMismatch)
        XCTAssertEqual(reconnectTriggeredCount, 1)

        let remaining = try knownHosts.loadEntries()
        XCTAssertEqual(remaining.map(\.hostPattern), ["192.168.1.2"])

        // Unrelated exit 255 must not re-trigger host key mismatch prompt.
        termView.simulateProcessTerminatedForTesting(
            exitCode: 255,
            outputOverride: "ssh: connect to host 10.10.10.1 port 22: Operation timed out"
        )
        XCTAssertNil(controller.hostKeyMismatch)
        XCTAssertFalse(controller.isHostKeyMismatchPromptPresented)
    }

    func testSFTPControllerDetectsHostKeyMismatchRemovesEntryAndRetries() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("TermFlowUITests-HostKeySFTP-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let knownHostsURL = tempDir.appendingPathComponent("known_hosts")
        try "10.10.10.1 ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIStaleSFTPKey11111111111111111\n"
            .write(to: knownHostsURL, atomically: true, encoding: .utf8)

        let knownHosts = KnownHostsManager(fileURL: knownHostsURL)
        let sftpMock = HostKeyMismatchFlakySFTPService(knownHostsPath: knownHostsURL.path)
        let vault = VaultStore(dataDirectory: tempDir, secrets: InMemorySecretStore(), seedSampleDataIfEmpty: false)
        let host = TermFlowCore.Host(label: "Router", hostname: "10.10.10.1", port: 22, username: "root")
        vault.upsertHost(host)

        let services = TermFlowServices(
            launchBuilder: HostKeyTestLaunchBuilder(),
            sftp: sftpMock,
            portForwards: HostKeyTestPortForwardService(),
            keyGenerator: HostKeyTestKeyGenerator(),
            knownHosts: knownHosts
        )
        let workspace = AppWorkspaceViewModel(vault: vault, services: services)
        let controller = workspace.sftpController
        XCTAssertTrue(controller.selectHost(host.id))

        controller.connectAndLoadRemote(path: "/")
        for _ in 0..<50 where controller.isRemoteLoading {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }

        XCTAssertFalse(controller.isRemoteConnected)
        XCTAssertTrue(controller.isHostKeyMismatchPromptPresented)
        let mismatch = try XCTUnwrap(controller.hostKeyMismatch)
        XCTAssertEqual(mismatch.hostIdentifier, "10.10.10.1")
        XCTAssertEqual(mismatch.offendingLineNumber, 1)

        XCTAssertTrue(controller.resolveHostKeyMismatchAndRetry())
        for _ in 0..<50 where !controller.isRemoteConnected {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }

        XCTAssertTrue(controller.isRemoteConnected)
        XCTAssertFalse(controller.isHostKeyMismatchPromptPresented)
        XCTAssertNil(controller.hostKeyMismatch)
        let attemptCount = await sftpMock.attemptCount
        XCTAssertEqual(attemptCount, 2)
        XCTAssertEqual(try knownHosts.loadEntries().count, 0)
    }
}
