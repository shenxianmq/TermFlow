import Foundation
import TermFlowCore
import XCTest
@testable import TermFlowEngine

private final class OutputAccumulator: @unchecked Sendable {
    private let lock = NSLock()
    private var buffer = Data()

    func append(_ data: Data) {
        lock.lock()
        buffer.append(data)
        lock.unlock()
    }

    var text: String {
        lock.lock()
        let copy = buffer
        lock.unlock()
        return String(decoding: copy, as: UTF8.self)
    }

    func waitForSubstring(_ needle: String, timeout: TimeInterval = 8.0) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if text.contains(needle) {
                return true
            }
            try? await Task.sleep(nanoseconds: 40_000_000)
        }
        return text.contains(needle)
    }
}

private final class ProgressRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var events: [SFTPTransferProgress] = []

    func record(_ progress: SFTPTransferProgress) {
        lock.lock()
        events.append(progress)
        lock.unlock()
    }

    var all: [SFTPTransferProgress] {
        lock.lock()
        defer { lock.unlock() }
        return events
    }
}

final class TermFlowEngineTests: XCTestCase {

    // MARK: - 1. SSHLaunchBuilder Security & Arguments

    func testSSHLaunchBuilderSecurityAndOptions() throws {
        let builder = SSHLaunchBuilder()
        let jump = Host(label: "Bastion", hostname: "bastion.example.com", port: 2222, username: "ops")
        let target = Host(
            label: "Prod",
            hostname: "10.0.1.50",
            port: 2200,
            username: "deploy",
            authMethod: .password,
            keepAliveSeconds: 45,
            compression: true
        )
        let secretPassword = "SuperSecret!Password#2026"
        let config = SSHResolvedConfig(
            host: target,
            jumpHost: jump,
            privateKeyPath: nil,
            password: secretPassword,
            passphrase: nil,
            extraSSHOptions: ["ForwardAgent": "no"]
        )

        let spec = try builder.buildSSHLaunch(config: config)
        defer { builder.cleanup(spec) }

        XCTAssertEqual(spec.executablePath, "/usr/bin/ssh")
        XCTAssertTrue(spec.arguments.contains("-p"))
        XCTAssertTrue(spec.arguments.contains("2200"))
        XCTAssertTrue(spec.arguments.contains("-C"))
        // Target has a secret + jumpHost -> MUST use isolated ProxyCommand instead of raw -J
        XCTAssertFalse(spec.arguments.contains("-J"))
        let expectedRootPrefix = "ProxyCommand='/tmp/com.termflow.ephemeral-\(getuid())/ap-\(getpid())-"
        XCTAssertTrue(spec.arguments.contains { $0.hasPrefix(expectedRootPrefix) && $0.contains("jump-proxy.sh' %h %p") })
        XCTAssertTrue(spec.arguments.contains("ServerAliveInterval=45"))
        XCTAssertTrue(spec.arguments.contains("StrictHostKeyChecking=accept-new"))
        XCTAssertTrue(spec.arguments.contains("ForwardAgent=no"))
        XCTAssertEqual(spec.arguments.last, "deploy@10.0.1.50")

        // Verify ControlPath is safely under 104-byte Unix socket limit
        let controlPathOpt = spec.arguments.first { $0.hasPrefix("ControlPath=") }
        XCTAssertNotNil(controlPathOpt)
        if let opt = controlPathOpt {
            let socketPath = String(opt.dropFirst("ControlPath=".count))
            XCTAssertLessThan(socketPath.utf8.count, 100, "ControlPath must stay below macOS 104-byte Unix socket limit")
        }

        // Security invariant: password must NEVER appear in CLI arguments
        for arg in spec.arguments {
            XCTAssertFalse(arg.contains(secretPassword), "Password leaked into CLI arguments!")
        }

        // Ephemeral SSH_ASKPASS verification
        let askPassPath = try XCTUnwrap(spec.environment["SSH_ASKPASS"])
        XCTAssertEqual(spec.environment["SSH_ASKPASS_REQUIRE"], "force")
        XCTAssertEqual(spec.environment["DISPLAY"], ":0")
        XCTAssertNotNil(spec.askPassCleanupPath)
        XCTAssertTrue(FileManager.default.isExecutableFile(atPath: askPassPath))

        let scriptAttrs = try FileManager.default.attributesOfItem(atPath: askPassPath)
        let perms = (scriptAttrs[.posixPermissions] as? Int) ?? 0
        XCTAssertEqual(perms & 0o777, 0o700)

        // Running askpass script with prompts
        func runAskPass(prompt: String?) throws -> (status: Int32, output: String) {
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: askPassPath)
            proc.arguments = prompt.map { [$0] } ?? []
            let outPipe = Pipe()
            proc.standardOutput = outPipe
            proc.standardError = FileHandle.nullDevice
            try proc.run()
            proc.waitUntilExit()
            let printed = String(data: outPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            return (proc.terminationStatus, printed)
        }

        // Prompt gating BEFORE valid call: blocked prompts must fail AND must not consume the single-use lock
        for blockedPrompt in [
            nil,
            "Enter passphrase for key '/tmp/id_ed25519': ",
            "One-time password (OATH) for deploy: ",
            "Verification code: ",
            "(deploy@10.0.1.50) Verification code: ",
            "Enter deploy@10.0.1.50's password: ",
            "Are you sure you want to continue connecting (yes/no)?",
            "The authenticity of host '10.0.1.50' can't be established."
        ] {
            let res = try runAskPass(prompt: blockedPrompt)
            XCTAssertNotEqual(res.status, 0, "Blocked prompt should fail: \(String(describing: blockedPrompt))")
            XCTAssertTrue(res.output.isEmpty, "Blocked prompt must not print secret: \(String(describing: blockedPrompt))")
        }

        // Valid prompt succeeds once...
        let validPrompt = try runAskPass(prompt: "deploy@10.0.1.50's password: ")
        XCTAssertEqual(validPrompt.status, 0)
        XCTAssertEqual(validPrompt.output, secretPassword)

        // ...and single-use lock blocks any second attempt!
        let secondAttempt = try runAskPass(prompt: "deploy@10.0.1.50's password: ")
        XCTAssertNotEqual(secondAttempt.status, 0)
        XCTAssertTrue(secondAttempt.output.isEmpty)

        // Cleanup removes ephemeral askpass dir completely
        let cleanupPath = try XCTUnwrap(spec.askPassCleanupPath)
        builder.cleanup(spec)
        XCTAssertFalse(FileManager.default.fileExists(atPath: cleanupPath))

        // Local shell spec
        let localSpec = builder.buildLocalShellLaunch(shellPath: "/bin/zsh", workingDirectory: "/tmp")
        XCTAssertEqual(localSpec.executablePath, "/bin/zsh")
        XCTAssertEqual(localSpec.arguments, ["-l"])
        XCTAssertEqual(localSpec.environment["TERM"], "xterm-256color")
        XCTAssertEqual(localSpec.environment["COLORTERM"], "truecolor")
        XCTAssertEqual(localSpec.environment["LANG"], "en_US.UTF-8")
    }

    // MARK: - 2. PTYSessionController (Local Shell + Real Ephemeral SSHD)

    func testPTYSessionLocalShellAndResize() async throws {
        let pty = PTYSessionController()
        let output = OutputAccumulator()
        let exitExpectation = expectation(description: "Local shell PTY exited cleanly")
        nonisolated(unsafe) var observedExitCode: Int32 = -1

        pty.onOutput = { data in
            output.append(data)
        }
        pty.onExit = { code in
            observedExitCode = code
            exitExpectation.fulfill()
        }

        try pty.start(
            executable: "/bin/sh",
            arguments: [],
            environment: [
                "TERM": "xterm-256color",
                "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
                "PS1": "TF> "
            ],
            workingDirectory: "/tmp",
            cols: 90,
            rows: 28
        )
        defer { pty.terminate() }

        XCTAssertTrue(pty.isRunning)
        XCTAssertNotNil(pty.childPID)

        pty.write("echo TERMFLOW_LOCAL_PTY_OK\n")
        let sawHello = await output.waitForSubstring("TERMFLOW_LOCAL_PTY_OK", timeout: 5.0)
        XCTAssertTrue(sawHello, "Expected local PTY output; got: \(output.text)")

        pty.resize(cols: 120, rows: 40)
        pty.write("stty size\n")
        let sawResize = await output.waitForSubstring("40 120", timeout: 5.0)
        XCTAssertTrue(sawResize, "Expected resized PTY dimensions '40 120'; got: \(output.text)")

        pty.write("exit 0\n")
        await fulfillment(of: [exitExpectation], timeout: 5.0)
        XCTAssertEqual(observedExitCode, 0)
    }

    func testPTYSessionRealSSHLogin() async throws {
        let repoRoot = EphemeralSSHDFixture.locateRepoRoot()
        let fixture = try EphemeralSSHDFixture(repoRoot: repoRoot)
        defer { fixture.stop() }

        let builder = SSHLaunchBuilder()
        let spec = try builder.buildSSHLaunch(config: fixture.resolvedConfig())
        defer { builder.cleanup(spec) }

        let pty = PTYSessionController()
        let output = OutputAccumulator()
        let exitExpectation = expectation(description: "SSH PTY exited cleanly")
        nonisolated(unsafe) var observedExitCode: Int32 = -1

        pty.onOutput = { data in
            output.append(data)
        }
        pty.onExit = { code in
            observedExitCode = code
            exitExpectation.fulfill()
        }

        try pty.start(
            executable: spec.executablePath,
            arguments: spec.arguments,
            environment: spec.environment,
            cols: 100,
            rows: 30
        )
        defer { pty.terminate() }

        // Wait briefly for remote shell to initialize, then send command
        try await Task.sleep(nanoseconds: 500_000_000)
        pty.write("echo TERMFLOW_SSH_PTY_VERIFIED_$(uname -s)\n")
        let sawSSHOutput = await output.waitForSubstring("TERMFLOW_SSH_PTY_VERIFIED_Darwin", timeout: 8.0)
        XCTAssertTrue(sawSSHOutput, "Expected real SSH PTY output; got: \(output.text)")

        pty.resize(cols: 132, rows: 42)
        // Give OpenSSH client a moment to transmit the SSH window-change packet to sshd
        try await Task.sleep(nanoseconds: 250_000_000)
        pty.write("stty size\n")
        let sawSSHResize = await output.waitForSubstring("42 132", timeout: 5.0)
        XCTAssertTrue(sawSSHResize, "Expected remote SSH PTY resize '42 132'; got: \(output.text)")

        pty.write("exit\n")
        await fulfillment(of: [exitExpectation], timeout: 8.0)
        XCTAssertEqual(observedExitCode, 0)
    }

    // MARK: - 3. SFTPClient & LocalFileBrowser (Real Ephemeral SSHD)

    func testSFTPClientFullOperationsIncludingSpaces() async throws {
        let repoRoot = EphemeralSSHDFixture.locateRepoRoot()
        let fixture = try EphemeralSSHDFixture(repoRoot: repoRoot)
        defer { fixture.stop() }

        let sftp = SFTPClient()
        let config = fixture.resolvedConfig()
        let remoteRoot = fixture.env.sftp_root

        // Local temp workspace
        let localWorkDir = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("tf-sftp-test-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: localWorkDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: localWorkDir) }

        // 1. makeDirectory (with spaces in directory name!)
        let spacedDir = "\(remoteRoot)/project files 2026"
        try await sftp.makeDirectory(config: config, remotePath: spacedDir)

        // 2. upload binary file (with spaces in filename) + progress verification
        let localUploadURL = localWorkDir.appendingPathComponent("payload with spaces.bin")
        var payload = Data("TermFlow-SFTP-Real-Binary-\0\u{01}\u{02}".utf8)
        payload.append(Data((0..<8192).map { UInt8($0 & 0xff) }))
        try payload.write(to: localUploadURL)

        let remoteFilePath = "\(spacedDir)/uploaded payload.bin"
        let uploadProgress = ProgressRecorder()
        try await sftp.upload(config: config, localURL: localUploadURL, remotePath: remoteFilePath) { p in
            uploadProgress.record(p)
        }
        XCTAssertGreaterThanOrEqual(uploadProgress.all.count, 2)
        XCTAssertEqual(uploadProgress.all.last?.fractionCompleted, 1.0)
        XCTAssertEqual(uploadProgress.all.last?.bytesTransferred, Int64(payload.count))

        // 3. listDirectory (verify spaced filename & skip . / ..)
        let entries = try await sftp.listDirectory(config: config, remotePath: spacedDir)
        XCTAssertFalse(entries.contains { $0.name == "." || $0.name == ".." })
        let uploadedEntry = try XCTUnwrap(entries.first { $0.name == "uploaded payload.bin" })
        XCTAssertFalse(uploadedEntry.isDirectory)
        XCTAssertEqual(uploadedEntry.size, Int64(payload.count))
        XCTAssertEqual(uploadedEntry.fullPath, remoteFilePath)

        // 4. download & byte-for-byte comparison
        let localDownloadURL = localWorkDir.appendingPathComponent("downloaded payload.bin")
        let downloadProgress = ProgressRecorder()
        try await sftp.download(config: config, remotePath: remoteFilePath, localURL: localDownloadURL) { p in
            downloadProgress.record(p)
        }
        let downloadedData = try Data(contentsOf: localDownloadURL)
        XCTAssertEqual(downloadedData, payload, "Downloaded bytes must match uploaded bytes exactly")
        XCTAssertEqual(downloadProgress.all.last?.fractionCompleted, 1.0)

        // 5. chmod
        try await sftp.chmod(config: config, remotePath: remoteFilePath, octalPermissions: "600")
        let afterChmod = try await sftp.listDirectory(config: config, remotePath: spacedDir)
        let chmodEntry = try XCTUnwrap(afterChmod.first { $0.name == "uploaded payload.bin" })
        XCTAssertTrue(chmodEntry.permissions.hasPrefix("-rw-------"), "Unexpected permissions: \(chmodEntry.permissions)")

        // 6. rename (with spaces)
        let renamedPath = "\(spacedDir)/renamed payload final.bin"
        try await sftp.rename(config: config, oldPath: remoteFilePath, newPath: renamedPath)
        let afterRename = try await sftp.listDirectory(config: config, remotePath: spacedDir)
        XCTAssertTrue(afterRename.contains { $0.name == "renamed payload final.bin" })
        XCTAssertFalse(afterRename.contains { $0.name == "uploaded payload.bin" })

        // 7. writeTextFile & readTextFile
        let remoteConfigPath = "\(spacedDir)/nginx config.conf"
        let configText = "server {\n    listen 8080;\n    server_name termflow.local;\n}\n"
        try await sftp.writeTextFile(config: config, remotePath: remoteConfigPath, content: configText)
        let readBack = try await sftp.readTextFile(config: config, remotePath: remoteConfigPath, maxBytes: 65536)
        XCTAssertEqual(readBack, configText)

        // 8. remove file & remove non-empty directory
        try await sftp.remove(config: config, remotePath: renamedPath, isDirectory: false)
        try await sftp.remove(config: config, remotePath: spacedDir, isDirectory: true)
        let rootEntries = try await sftp.listDirectory(config: config, remotePath: remoteRoot)
        XCTAssertFalse(rootEntries.contains { $0.name == "project files 2026" })

        // 9. LocalFileBrowser verification
        let localBrowser = LocalFileBrowser()
        let localEntries = try localBrowser.listDirectory(at: localWorkDir)
        XCTAssertTrue(localEntries.contains { $0.name == "payload with spaces.bin" })
        XCTAssertTrue(localEntries.contains { $0.name == "downloaded payload.bin" })
    }

    // MARK: - 4. PortForwardManager (Real -L Local Tunnel through Ephemeral SSHD)

    func testPortForwardManagerLocalTunnelRealTraffic() async throws {
        let repoRoot = EphemeralSSHDFixture.locateRepoRoot()
        let fixture = try EphemeralSSHDFixture(repoRoot: repoRoot)
        defer { fixture.stop() }

        let httpPort = try EphemeralSSHDFixture.allocateFreeTCPPort()
        let forwardedPort = try EphemeralSSHDFixture.allocateFreeTCPPort()
        let expectedBody = "TERMFLOW_PORT_FORWARD_VERIFIED_\(httpPort)_\(forwardedPort)"

        // Start a real local Python HTTP server on 127.0.0.1:httpPort
        let serverProcess = Process()
        serverProcess.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        serverProcess.arguments = [
            "-c",
            """
            import http.server, sys
            body = sys.argv[2].encode('utf-8')
            class H(http.server.BaseHTTPRequestHandler):
                def do_GET(self):
                    self.send_response(200)
                    self.send_header('Content-Type', 'text/plain')
                    self.send_header('Content-Length', str(len(body)))
                    self.end_headers()
                    self.wfile.write(body)
                def log_message(self, *args):
                    pass
            http.server.HTTPServer(('127.0.0.1', int(sys.argv[1])), H).serve_forever()
            """,
            String(httpPort),
            expectedBody
        ]
        serverProcess.standardOutput = FileHandle.nullDevice
        serverProcess.standardError = FileHandle.nullDevice
        try serverProcess.run()
        defer {
            let pid = serverProcess.processIdentifier
            if serverProcess.isRunning {
                serverProcess.terminate()
            }
            if pid > 0 {
                var status: Int32 = 0
                var reaped = false
                for _ in 0..<30 {
                    let rc = waitpid(pid, &status, WNOHANG)
                    if rc == pid || rc < 0 {
                        reaped = true
                        break
                    }
                    usleep(10_000)
                }
                if !reaped {
                    _ = Darwin.kill(pid, SIGKILL)
                    _ = waitpid(pid, &status, WNOHANG)
                }
            }
        }

        // Wait for local HTTP server to accept connections before starting SSH tunnel
        let sessionConfig = URLSessionConfiguration.ephemeral
        sessionConfig.connectionProxyDictionary = [:]
        sessionConfig.timeoutIntervalForRequest = 5
        let directSession = URLSession(configuration: sessionConfig)

        var httpReady = false
        for _ in 0..<40 {
            if let (_, resp) = try? await directSession.data(from: URL(string: "http://127.0.0.1:\(httpPort)/health")!),
               (resp as? HTTPURLResponse)?.statusCode == 200 {
                httpReady = true
                break
            }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        XCTAssertTrue(httpReady, "Local Python HTTP server failed to start on port \(httpPort)")

        let manager = PortForwardManager()
        let config = fixture.resolvedConfig()
        let rule = PortForwardRule(
            label: "Local HTTP Tunnel",
            hostId: config.host.id,
            direction: .local,
            bindAddress: "127.0.0.1",
            localPort: forwardedPort,
            remoteHost: "127.0.0.1",
            remotePort: httpPort
        )

        let status = try await manager.start(rule: rule, config: config)
        defer {
            manager.stopAllSynchronously()
        }

        guard case .running(let pid) = status else {
            XCTFail("Expected tunnel .running, got \(status)")
            return
        }
        XCTAssertGreaterThan(pid, 0)

        let currentStatus = await manager.status(for: rule.id)
        XCTAssertEqual(currentStatus, .running(pid: pid))

        // Send real HTTP request through the SSH -L forwarded port (bypassing any system proxy)
        let url = URL(string: "http://127.0.0.1:\(forwardedPort)/health")!
        let (data, response) = try await directSession.data(from: url)
        let httpResponse = try XCTUnwrap(response as? HTTPURLResponse)
        XCTAssertEqual(httpResponse.statusCode, 200)
        XCTAssertEqual(String(data: data, encoding: .utf8), expectedBody)

        // Stop cleanly
        await manager.stop(ruleId: rule.id)
        let stoppedStatus = await manager.status(for: rule.id)
        XCTAssertEqual(stoppedStatus, .stopped)
    }

    // MARK: - 5. SSHKeyGenerator (Real ssh-keygen Ed25519)

    func testSSHKeyGeneratorEd25519AndInspect() async throws {
        let generator = SSHKeyGenerator()
        let tempDir = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("tf-keygen-test-\(UUID().uuidString.prefix(8))", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let entry = try await generator.generateKeyPair(
            label: "TermFlow Test Key",
            type: "ed25519",
            destinationDirectory: tempDir,
            passphrase: nil
        )

        XCTAssertTrue(FileManager.default.fileExists(atPath: entry.privateKeyPath))
        XCTAssertTrue(FileManager.default.fileExists(atPath: entry.privateKeyPath + ".pub"))
        XCTAssertEqual(entry.keyType, "ed25519")
        XCTAssertTrue(entry.publicKeyContent.hasPrefix("ssh-ed25519 "))
        XCTAssertTrue(entry.fingerprint.hasPrefix("SHA256:"))

        let privAttrs = try FileManager.default.attributesOfItem(atPath: entry.privateKeyPath)
        let privPerms = (privAttrs[.posixPermissions] as? Int) ?? 0
        XCTAssertEqual(privPerms & 0o777, 0o600)

        let inspected = try await generator.inspectPublicKey(at: entry.privateKeyPath)
        XCTAssertEqual(inspected.publicKey, entry.publicKeyContent)
        XCTAssertEqual(inspected.fingerprint, entry.fingerprint)
        XCTAssertEqual(inspected.keyType, "ed25519")
    }

    // MARK: - 6. Regression Tests (Round 1 Independent Verifier Findings)

    func testSSHLaunchBuilderOptionInjectionRejectionAndIPv6ProxyJump() throws {
        let builder = SSHLaunchBuilder()

        // Leading '-' option injection in hostname must be rejected
        let badHost = Host(label: "Inject", hostname: "-oProxyCommand=id", port: 22, username: "user")
        XCTAssertThrowsError(try builder.buildSSHLaunch(config: SSHResolvedConfig(host: badHost)))

        // Leading '-' in username must be rejected
        let badUser = Host(label: "InjectUser", hostname: "example.com", port: 22, username: "-oProxyCommand=id")
        XCTAssertThrowsError(try builder.buildSSHLaunch(config: SSHResolvedConfig(host: badUser)))

        // Whitespace / newline injection in hostname or extraSSHOptions must be rejected
        let newlineHost = Host(label: "NL", hostname: "example.com\nProxyCommand id", port: 22, username: "user")
        XCTAssertThrowsError(try builder.buildSSHLaunch(config: SSHResolvedConfig(host: newlineHost)))

        let validHost = Host(label: "Valid", hostname: "10.0.0.5", port: 22, username: "ops")
        XCTAssertThrowsError(
            try builder.buildSSHLaunch(
                config: SSHResolvedConfig(host: validHost, extraSSHOptions: ["ForwardAgent": "no\nProxyCommand=id"])
            )
        )
        XCTAssertThrowsError(
            try builder.buildSSHLaunch(
                config: SSHResolvedConfig(host: validHost, extraSSHOptions: ["-BadKey": "yes"])
            )
        )

        // IPv6 jumpHost must be wrapped in brackets and '--' must precede target
        let ipv6Jump = Host(label: "V6Bastion", hostname: "::1", port: 2222, username: "ops")
        let spec = try builder.buildSSHLaunch(config: SSHResolvedConfig(host: validHost, jumpHost: ipv6Jump))
        defer { builder.cleanup(spec) }

        XCTAssertTrue(spec.arguments.contains("-J"))
        XCTAssertTrue(spec.arguments.contains("ops@[::1]:2222"), "Expected bracketed IPv6 jump spec; got: \(spec.arguments)")
        XCTAssertGreaterThanOrEqual(spec.arguments.count, 2)
        XCTAssertEqual(spec.arguments[spec.arguments.count - 2], "--")
        XCTAssertEqual(spec.arguments.last, "ops@10.0.0.5")
    }

    func testPortForwardManagerOccupiedLocalPortReturnsFailedWithZeroLeaks() async throws {
        let repoRoot = EphemeralSSHDFixture.locateRepoRoot()
        let fixture = try EphemeralSSHDFixture(repoRoot: repoRoot)
        defer { fixture.stop() }

        let occupiedPort = try EphemeralSSHDFixture.allocateFreeTCPPort()
        let targetPort = try EphemeralSSHDFixture.allocateFreeTCPPort()

        // Occupy the local port with a real listening TCP socket
        let sock = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        XCTAssertGreaterThanOrEqual(sock, 0)
        defer { Darwin.close(sock) }

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = UInt16(occupiedPort).bigEndian
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        let bindRC = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.bind(sock, sockPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        XCTAssertEqual(bindRC, 0)
        XCTAssertEqual(Darwin.listen(sock, 4), 0)

        let manager = PortForwardManager()
        let config = fixture.resolvedConfig()
        let rule = PortForwardRule(
            label: "Occupied Port Test",
            hostId: config.host.id,
            direction: .local,
            bindAddress: "127.0.0.1",
            localPort: occupiedPort,
            remoteHost: "127.0.0.1",
            remotePort: targetPort
        )

        let status = try await manager.start(rule: rule, config: config)
        defer { manager.stopAllSynchronously() }

        guard case .failed(let message) = status else {
            XCTFail("Expected .failed on already-occupied local port, got \(status)")
            return
        }
        XCTAssertTrue(message.localizedCaseInsensitiveContains("already in use"), "Unexpected message: \(message)")

        let storedStatus = await manager.status(for: rule.id)
        XCTAssertEqual(storedStatus, status)
    }

    func testSFTPClientLeadingSpaceFilenameAndMaxBytesPrecheck() async throws {
        let sftp = SFTPClient()

        // Leading spaces in filename must be preserved by parseListing
        let sampleOutput = """
        sftp> ls -la
        drwxr-xr-x    ? user group         96 Dec  1 18:15 .
        drwxr-xr-x    ? user group         96 Dec  1 18:15 ..
        -rw-r--r--    ? user group         42 Dec  1 18:15   leading two spaces.txt
        """
        let parsed = sftp.parseListing(output: sampleOutput, basePath: "/tmp/demo")
        XCTAssertEqual(parsed.count, 1)
        XCTAssertEqual(parsed.first?.name, "  leading two spaces.txt")
        XCTAssertEqual(parsed.first?.fullPath, "/tmp/demo/  leading two spaces.txt")

        // Real ephemeral sshd maxBytes pre-check
        let repoRoot = EphemeralSSHDFixture.locateRepoRoot()
        let fixture = try EphemeralSSHDFixture(repoRoot: repoRoot)
        defer { fixture.stop() }

        let config = fixture.resolvedConfig()
        let largePath = "\(fixture.env.sftp_root)/oversized.txt"
        let largeContent = String(repeating: "A", count: 4096)
        try await sftp.writeTextFile(config: config, remotePath: largePath, content: largeContent)

        do {
            _ = try await sftp.readTextFile(config: config, remotePath: largePath, maxBytes: 1024)
            XCTFail("Expected fileTooLarge error")
        } catch let error as TermFlowEngineError {
            if case .fileTooLarge(let limit) = error {
                XCTAssertEqual(limit, 1024)
            } else {
                XCTFail("Expected fileTooLarge, got \(error)")
            }
        }
    }

    func testSSHKeyGeneratorWithPassphraseViaPTY() async throws {
        let generator = SSHKeyGenerator()
        let tempDir = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("tf-keygen-pass-\(UUID().uuidString.prefix(8))", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let entry = try await generator.generateKeyPair(
            label: "Encrypted Key",
            type: "ed25519",
            destinationDirectory: tempDir,
            passphrase: "TermFlow#Pass2026"
        )

        XCTAssertTrue(FileManager.default.fileExists(atPath: entry.privateKeyPath))
        XCTAssertTrue(FileManager.default.fileExists(atPath: entry.privateKeyPath + ".pub"))
        XCTAssertEqual(entry.keyType, "ed25519")
        XCTAssertTrue(entry.fingerprint.hasPrefix("SHA256:"))
        XCTAssertTrue(entry.publicKeyContent.hasPrefix("ssh-ed25519 "))
    }

    // MARK: - 7. P0/P1 Runtime Health & Performance Regression Tests

    func testProcessRunnerCancellationTimeoutAndOutputLimit() async throws {
        // 1. Cancellation terminates long-running child immediately
        let cancelStart = Date()
        let task = Task {
            try await ProcessRunner.run(
                executablePath: "/bin/sleep",
                arguments: ["30"],
                timeout: 30
            )
        }
        try await Task.sleep(nanoseconds: 120_000_000)
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("Expected CancellationError")
        } catch is CancellationError {
            XCTAssertLessThan(Date().timeIntervalSince(cancelStart), 2.5, "Cancellation should terminate child promptly")
        }

        // 2. Timeout terminates hung child promptly
        let timeoutStart = Date()
        do {
            _ = try await ProcessRunner.run(
                executablePath: "/bin/sleep",
                arguments: ["30"],
                timeout: 0.35
            )
            XCTFail("Expected timeout error")
        } catch let error as TermFlowEngineError {
            guard case .processFailed(_, _, let stderr) = error else {
                XCTFail("Unexpected error: \(error)")
                return
            }
            XCTAssertTrue(stderr.localizedCaseInsensitiveContains("timed out"), "Unexpected stderr: \(stderr)")
            XCTAssertLessThan(Date().timeIntervalSince(timeoutStart), 2.5)
        }

        // 3. Output byte cap terminates runaway output process instead of OOMing
        let limitStart = Date()
        do {
            _ = try await ProcessRunner.run(
                executablePath: "/usr/bin/yes",
                arguments: ["termflow-output-cap"],
                timeout: 5.0,
                maxOutputBytes: 4096
            )
            XCTFail("Expected output limit error")
        } catch let error as TermFlowEngineError {
            guard case .processFailed(_, _, let stderr) = error else {
                XCTFail("Unexpected error: \(error)")
                return
            }
            XCTAssertTrue(stderr.localizedCaseInsensitiveContains("limit"), "Unexpected stderr: \(stderr)")
            XCTAssertLessThan(Date().timeIntervalSince(limitStart), 2.5)
        }
    }

    func testSSHLaunchBuilderOrphanAskPassCleanupAndTunnelValidation() throws {
        // Test P1-8 isolated ephemeral root namespace & PID-gated orphan cleanup
        let testRoot = URL(fileURLWithPath: "/tmp", isDirectory: true)
            .appendingPathComponent("tf-test-ephemeral-\(UUID().uuidString.lowercased())", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: testRoot) }

        let builder = SSHLaunchBuilder(ephemeralRootDirectory: testRoot)
        let activeHost = Host(label: "ActivePW", hostname: "10.0.0.1", port: 22, username: "ops", authMethod: .password)
        let activeSpec = try builder.buildSSHLaunch(config: SSHResolvedConfig(host: activeHost, password: "live-password"))
        defer { builder.cleanup(activeSpec) }
        let activeDirPath = try XCTUnwrap(activeSpec.askPassCleanupPath)

        // Spawn and reap a real short-lived child process to obtain a guaranteed dead PID
        let shortChild = Process()
        shortChild.executableURL = URL(fileURLWithPath: "/usr/bin/true")
        try shortChild.run()
        let deadPID = shortChild.processIdentifier
        shortChild.waitUntilExit()

        let deadOrphanDir = testRoot.appendingPathComponent("ap-\(deadPID)-\(UUID().uuidString.lowercased())", isDirectory: true)
        try FileManager.default.createDirectory(at: deadOrphanDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try Data("\(deadPID)\n".utf8).write(to: deadOrphanDir.appendingPathComponent(".owner-pid"))
        try Data("orphan-secret-value".utf8).write(to: deadOrphanDir.appendingPathComponent("secret"))

        builder.cleanupOrphanAskPassDirectories()

        XCTAssertFalse(FileManager.default.fileExists(atPath: deadOrphanDir.path), "Dead-PID orphan directory must be securely removed")
        XCTAssertTrue(FileManager.default.fileExists(atPath: activeDirPath), "Active current-PID directory must NOT be removed")

        // Tunnel address & port range validation
        let validHost = Host(label: "V", hostname: "10.0.0.1", port: 22, username: "ops")
        let cfg = SSHResolvedConfig(host: validHost)

        let badPortRule = PortForwardRule(label: "BadPort", hostId: validHost.id, direction: .local, localPort: 70000, remotePort: 80)
        XCTAssertThrowsError(try builder.buildTunnelLaunch(rule: badPortRule, config: cfg))

        let badBindRule = PortForwardRule(label: "BadBind", hostId: validHost.id, direction: .local, bindAddress: "-oProxyCommand=id", localPort: 8080, remotePort: 80)
        XCTAssertThrowsError(try builder.buildTunnelLaunch(rule: badBindRule, config: cfg))

        let badRemoteRule = PortForwardRule(label: "BadRemote", hostId: validHost.id, direction: .local, localPort: 8080, remoteHost: "-badhost", remotePort: 80)
        XCTAssertThrowsError(try builder.buildTunnelLaunch(rule: badRemoteRule, config: cfg))
    }

    func testPortForwardManagerConcurrentStartSingleFlightAndSyncStop() async throws {
        let repoRoot = EphemeralSSHDFixture.locateRepoRoot()
        let fixture = try EphemeralSSHDFixture(repoRoot: repoRoot)
        defer { fixture.stop() }

        let targetPort = try EphemeralSSHDFixture.allocateFreeTCPPort()
        let forwardedPort = try EphemeralSSHDFixture.allocateFreeTCPPort()

        let manager = PortForwardManager()
        defer { manager.stopAllSynchronously() }

        let config = fixture.resolvedConfig()
        let rule = PortForwardRule(
            label: "Concurrent Single-Flight Tunnel",
            hostId: config.host.id,
            direction: .local,
            bindAddress: "127.0.0.1",
            localPort: forwardedPort,
            remoteHost: "127.0.0.1",
            remotePort: targetPort
        )

        // Fire 3 concurrent starts for the exact same ruleId
        async let s1 = manager.start(rule: rule, config: config)
        async let s2 = manager.start(rule: rule, config: config)
        async let s3 = manager.start(rule: rule, config: config)
        let results = try await [s1, s2, s3]

        let runningPIDs = results.compactMap { status -> Int32? in
            if case .running(let pid) = status { return pid }
            return nil
        }
        XCTAssertEqual(runningPIDs.count, 1, "Single-flight must spawn exactly one running tunnel; got \(results)")
        let tunnelPID = try XCTUnwrap(runningPIDs.first)
        XCTAssertEqual(Darwin.kill(tunnelPID, 0), 0, "Tunnel process should be alive before synchronous stop")

        // Synchronous exit path must kill the running tunnel promptly
        manager.stopAllSynchronously()
        try await Task.sleep(nanoseconds: 100_000_000)
        let aliveAfterStop = (Darwin.kill(tunnelPID, 0) == 0)
        XCTAssertFalse(aliveAfterStop, "Tunnel process \(tunnelPID) should be terminated by stopAllSynchronously()")
    }

    func testSFTPClientSpecialCharsBatchRecursiveDeleteAndDateParsing() async throws {
        let sftp = SFTPClient()

        // 1. Control char rejection in quoteSFTPArgument
        XCTAssertThrowsError(try sftp.quoteSFTPArgument("/tmp/a\0b"))
        XCTAssertThrowsError(try sftp.quoteSFTPArgument("/tmp/a\nb"))
        XCTAssertThrowsError(try sftp.quoteSFTPArgument("/tmp/a\rb"))
        XCTAssertEqual(try sftp.quoteSFTPArgument("-flag.txt"), "\"./-flag.txt\"")
        XCTAssertEqual(try sftp.quoteSFTPArgument("a*b?[1].txt"), "\"a*b?[1].txt\"")

        // 2. Zero-allocation ISO & Traditional date parsing
        let isoDate1 = SFTPClient.parseISODate(date: "2026-12-01", time: "18:05")
        let isoDate2 = SFTPClient.parseISODate(date: "2026-12-01", time: "18:05:30")
        let tradTime = SFTPClient.parseTraditionalDate(month: "Dec", day: "1", timeOrYear: "18:05", currentYear: 2026)
        let tradYear = SFTPClient.parseTraditionalDate(month: "Jan", day: "15", timeOrYear: "2025", currentYear: 2026)
        XCTAssertNotNil(isoDate1)
        XCTAssertNotNil(isoDate2)
        XCTAssertNotNil(tradTime)
        XCTAssertNotNil(tradYear)
        XCTAssertEqual(isoDate1, tradTime)
        XCTAssertEqual(isoDate2!.timeIntervalSince(isoDate1!), 30, accuracy: 0.01)

        // 3. Real ephemeral sshd verification of special filenames (*, ?, [1], leading '-') and batched recursive remove
        let repoRoot = EphemeralSSHDFixture.locateRepoRoot()
        let fixture = try EphemeralSSHDFixture(repoRoot: repoRoot)
        defer { fixture.stop() }

        let config = fixture.resolvedConfig()
        let remoteRoot = fixture.env.sftp_root

        let specialDir = "\(remoteRoot)/special-test"
        try await sftp.makeDirectory(config: config, remotePath: specialDir)

        // Create a decoy file that matches `note*q?[1] file.txt` if globbing were accidentally enabled!
        let decoyPath = "\(specialDir)/noteAqB1 file.txt"
        let siblingPath = "\(specialDir)/keep-sibling.txt"
        let globFilePath = "\(specialDir)/note*q?[1] file.txt"
        let dashFilePath = "\(specialDir)/-leading-dash.txt"

        try await sftp.writeTextFile(config: config, remotePath: decoyPath, content: "decoy-must-survive")
        try await sftp.writeTextFile(config: config, remotePath: siblingPath, content: "keep-me")
        try await sftp.writeTextFile(config: config, remotePath: globFilePath, content: "glob-literal-payload")
        try await sftp.writeTextFile(config: config, remotePath: dashFilePath, content: "dash-literal-payload")

        let readGlob = try await sftp.readTextFile(config: config, remotePath: globFilePath, maxBytes: 4096)
        XCTAssertEqual(readGlob, "glob-literal-payload")
        let readDash = try await sftp.readTextFile(config: config, remotePath: dashFilePath, maxBytes: 4096)
        XCTAssertEqual(readDash, "dash-literal-payload")

        // Delete ONLY the glob-named file; decoy AND sibling must survive!
        try await sftp.remove(config: config, remotePath: globFilePath, isDirectory: false)
        let afterGlobDelete = try await sftp.listDirectory(config: config, remotePath: specialDir)
        XCTAssertTrue(afterGlobDelete.contains { $0.name == "noteAqB1 file.txt" }, "Decoy file matching glob pattern must NOT be deleted!")
        XCTAssertTrue(afterGlobDelete.contains { $0.name == "keep-sibling.txt" }, "Sibling file must NOT be glob-deleted")
        XCTAssertFalse(afterGlobDelete.contains { $0.name == "note*q?[1] file.txt" })

        // Batched recursive delete on multi-level directory tree
        let treeRoot = "\(remoteRoot)/batch-tree"
        let subA = "\(treeRoot)/subA"
        let subB = "\(treeRoot)/subB"
        let deep = "\(subB)/deep"
        try await sftp.makeDirectory(config: config, remotePath: treeRoot)
        try await sftp.makeDirectory(config: config, remotePath: subA)
        try await sftp.makeDirectory(config: config, remotePath: subB)
        try await sftp.makeDirectory(config: config, remotePath: deep)
        try await sftp.writeTextFile(config: config, remotePath: "\(subA)/one.txt", content: "1")
        try await sftp.writeTextFile(config: config, remotePath: "\(subA)/two.txt", content: "2")
        try await sftp.writeTextFile(config: config, remotePath: "\(deep)/three.txt", content: "3")

        try await sftp.remove(config: config, remotePath: treeRoot, isDirectory: true)
        try await sftp.remove(config: config, remotePath: specialDir, isDirectory: true)

        let remainingRoot = try await sftp.listDirectory(config: config, remotePath: remoteRoot)
        XCTAssertFalse(remainingRoot.contains { $0.name == "batch-tree" })
        XCTAssertFalse(remainingRoot.contains { $0.name == "special-test" })
    }

    // MARK: - 8. Pre-Release Seal Regression Tests (P0/P1)

    func testSFTPColdConnectionWithPassphraseAskPassAndBatchModeOrdering() async throws {
        let testRoot = URL(fileURLWithPath: "/tmp", isDirectory: true)
            .appendingPathComponent("tf-cold-sftp-ephemeral-\(UUID().uuidString.lowercased())", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: testRoot) }
        let builder = SSHLaunchBuilder(ephemeralRootDirectory: testRoot)
        let pwHost = Host(
            label: "ColdPW",
            hostname: "127.0.0.1",
            port: 2222,
            username: "ops",
            authMethod: .password
        )
        let pwConfig = SSHResolvedConfig(host: pwHost, password: "ColdPassword#123")
        let sftpSpec = try builder.buildSFTPLaunch(config: pwConfig)
        defer { builder.cleanup(sftpSpec) }

        // BatchMode=no MUST precede -b so OpenSSH first-match-wins honors it on cold sftp connections
        let batchModeIndex = try XCTUnwrap(sftpSpec.arguments.firstIndex(of: "BatchMode=no"))
        let dashBIndex = try XCTUnwrap(sftpSpec.arguments.firstIndex(of: "-b"))
        XCTAssertLessThan(batchModeIndex, dashBIndex, "BatchMode=no must appear before -b; args=\(sftpSpec.arguments)")
        XCTAssertNil(sftpSpec.environment["LC_ALL"], "SFTP must NOT set LC_ALL=C (breaks UTF-8 filenames)")
        XCTAssertEqual(sftpSpec.environment["LANG"], "en_US.UTF-8")
        XCTAssertEqual(sftpSpec.environment["LC_CTYPE"], "en_US.UTF-8")
        XCTAssertEqual(sftpSpec.environment["LC_TIME"], "C")

        // Interactive SSH launch keeps LANG=en_US.UTF-8 without forcing LC_ALL=C
        let sshSpec = try builder.buildSSHLaunch(config: pwConfig)
        defer { builder.cleanup(sshSpec) }
        XCTAssertEqual(sshSpec.environment["LANG"], "en_US.UTF-8")
        XCTAssertNotEqual(sshSpec.environment["LC_ALL"], "C")

        // Validation failure BEFORE askpass directory creation must leave zero orphan dirs in ephemeral root
        let beforeDirs = Set((try? FileManager.default.contentsOfDirectory(atPath: testRoot.path)) ?? [])
        let badExtraConfig = SSHResolvedConfig(
            host: pwHost,
            password: "ShouldNeverBeWritten",
            extraSSHOptions: ["-BadOption": "yes"]
        )
        XCTAssertThrowsError(try builder.buildSFTPLaunch(config: badExtraConfig))
        let afterDirs = Set((try? FileManager.default.contentsOfDirectory(atPath: testRoot.path)) ?? [])
        XCTAssertEqual(afterDirs.subtracting(beforeDirs), [], "Failed option validation must not leave temp askpass dirs")

        // Real cold-connection SFTP (ControlMaster=no, IdentityAgent=none) with passphrase-protected Ed25519 key
        let repoRoot = EphemeralSSHDFixture.locateRepoRoot()
        let fixture = try EphemeralSSHDFixture(repoRoot: repoRoot)
        defer { fixture.stop() }

        let keyDir = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("tf-cold-sftp-key-\(UUID().uuidString.prefix(8))", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: keyDir) }

        let passphrase = "ColdSFTP#Passphrase2026"
        let encryptedKey = try await SSHKeyGenerator().generateKeyPair(
            label: "Cold SFTP Encrypted",
            type: "ed25519",
            destinationDirectory: keyDir,
            passphrase: passphrase
        )

        // Authorize the passphrase-protected public key on the ephemeral sshd
        let authKeysURL = fixture.stateDir.appendingPathComponent("authorized_keys")
        let existingAuth = try String(contentsOf: authKeysURL, encoding: .utf8)
        try (existingAuth + "\n" + encryptedKey.publicKeyContent + "\n").write(to: authKeysURL, atomically: true, encoding: .utf8)

        let sentinelPath = "\(fixture.env.sftp_root)/cold-sftp-sentinel.txt"
        try "cold-ok".write(toFile: sentinelPath, atomically: true, encoding: .utf8)

        let host = Host(
            label: "Cold Passphrase SFTP",
            hostname: fixture.env.host,
            port: fixture.env.port,
            username: fixture.env.user,
            authMethod: .privateKey
        )
        let coldConfig = SSHResolvedConfig(
            host: host,
            privateKeyPath: encryptedKey.privateKeyPath,
            passphrase: passphrase,
            extraSSHOptions: [
                "StrictHostKeyChecking": "no",
                "UserKnownHostsFile": fixture.knownHostsPath,
                "IdentityAgent": "none",
                "ControlMaster": "no",
                "LogLevel": "ERROR"
            ]
        )

        let entries = try await SFTPClient().listDirectory(config: coldConfig, remotePath: fixture.env.sftp_root)
        XCTAssertTrue(entries.contains { $0.name == "cold-sftp-sentinel.txt" }, "Cold SFTP with passphrase askpass must list directory")
    }

    func testSSHJumpCredentialIsolationAndControlPathRouteIsolation() async throws {
        let builder = SSHLaunchBuilder()
        let repoRoot = EphemeralSSHDFixture.locateRepoRoot()
        let jumpFixture = try EphemeralSSHDFixture(repoRoot: repoRoot)
        let targetFixture = try EphemeralSSHDFixture(repoRoot: repoRoot)
        defer {
            jumpFixture.stop()
            targetFixture.stop()
        }

        // 1. ControlPath route isolation across different jump routes & keys (no secrets in ControlPath)
        let targetHost = Host(
            label: "Target",
            hostname: targetFixture.env.host,
            port: targetFixture.env.port,
            username: targetFixture.env.user,
            authMethod: .privateKey
        )
        let jumpHostA = Host(
            label: "JumpA",
            hostname: jumpFixture.env.host,
            port: jumpFixture.env.port,
            username: jumpFixture.env.user,
            authMethod: .privateKey
        )
        let jumpHostB = Host(
            label: "JumpB",
            hostname: "127.0.0.1",
            port: jumpFixture.env.port + 1,
            username: jumpFixture.env.user,
            authMethod: .privateKey
        )

        func extractControlPath(_ spec: SSHLaunchSpec) -> String? {
            spec.arguments.first { $0.hasPrefix("ControlPath=") }.map { String($0.dropFirst("ControlPath=".count)) }
        }

        let specDirect = try builder.buildSSHLaunch(config: SSHResolvedConfig(host: targetHost, privateKeyPath: targetFixture.env.client_key_path))
        let specViaA = try builder.buildSSHLaunch(config: SSHResolvedConfig(
            host: targetHost,
            jump: SSHJumpConfig(host: jumpHostA, privateKeyPath: jumpFixture.env.client_key_path),
            privateKeyPath: targetFixture.env.client_key_path
        ))
        let specViaB = try builder.buildSSHLaunch(config: SSHResolvedConfig(
            host: targetHost,
            jump: SSHJumpConfig(host: jumpHostB, privateKeyPath: jumpFixture.env.client_key_path),
            privateKeyPath: targetFixture.env.client_key_path
        ))
        defer {
            builder.cleanup(specDirect)
            builder.cleanup(specViaA)
            builder.cleanup(specViaB)
        }

        let cpDirect = try XCTUnwrap(extractControlPath(specDirect))
        let cpViaA = try XCTUnwrap(extractControlPath(specViaA))
        let cpViaB = try XCTUnwrap(extractControlPath(specViaB))
        XCTAssertNotEqual(cpDirect, cpViaA)
        XCTAssertNotEqual(cpViaA, cpViaB)
        XCTAssertNotEqual(cpDirect, cpViaB)
        XCTAssertFalse(cpViaA.contains("tf-ap-"))

        // Jump with authMethod != .password must ignore jump.password (matches target behavior)
        let agentJumpWithStalePw = Host(label: "AgentJumpStale", hostname: jumpFixture.env.host, port: jumpFixture.env.port, username: jumpFixture.env.user, authMethod: .sshAgent)
        let stalePwJumpSpec = try builder.buildSSHLaunch(config: SSHResolvedConfig(
            host: Host(label: "AgentTarget", hostname: targetFixture.env.host, port: targetFixture.env.port, username: targetFixture.env.user, authMethod: .sshAgent),
            jump: SSHJumpConfig(host: agentJumpWithStalePw, password: "StaleUnusedJumpPassword")
        ))
        defer { builder.cleanup(stalePwJumpSpec) }
        XCTAssertTrue(stalePwJumpSpec.arguments.contains("-J"), "Non-password jump with stale password and no key/passphrase should ignore password and use -J")
        XCTAssertNil(stalePwJumpSpec.askPassCleanupPath)

        // 2. Real two-hop SFTP with separate per-hop keys and passphrases
        let keyDir = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("tf-jump-keys-\(UUID().uuidString.prefix(8))", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: keyDir) }

        let jumpKey = try await SSHKeyGenerator().generateKeyPair(
            label: "Jump Key",
            type: "ed25519",
            destinationDirectory: keyDir,
            passphrase: "JumpSecret#Pass1"
        )
        let targetKey = try await SSHKeyGenerator().generateKeyPair(
            label: "Target Key",
            type: "ed25519",
            destinationDirectory: keyDir,
            passphrase: "TargetSecret#Pass2"
        )

        let jumpAuthURL = jumpFixture.stateDir.appendingPathComponent("authorized_keys")
        try (try String(contentsOf: jumpAuthURL, encoding: .utf8) + "\n" + jumpKey.publicKeyContent + "\n")
            .write(to: jumpAuthURL, atomically: true, encoding: .utf8)
        let targetAuthURL = targetFixture.stateDir.appendingPathComponent("authorized_keys")
        try (try String(contentsOf: targetAuthURL, encoding: .utf8) + "\n" + targetKey.publicKeyContent + "\n")
            .write(to: targetAuthURL, atomically: true, encoding: .utf8)

        let markerFile = "\(targetFixture.env.sftp_root)/two-hop-verified.txt"
        try "two-hop-ok".write(toFile: markerFile, atomically: true, encoding: .utf8)

        let twoHopConfig = SSHResolvedConfig(
            host: targetHost,
            jump: SSHJumpConfig(
                host: jumpHostA,
                privateKeyPath: jumpKey.privateKeyPath,
                passphrase: "JumpSecret#Pass1"
            ),
            privateKeyPath: targetKey.privateKeyPath,
            passphrase: "TargetSecret#Pass2",
            extraSSHOptions: [
                "StrictHostKeyChecking": "no",
                "UserKnownHostsFile": targetFixture.knownHostsPath,
                "IdentityAgent": "none",
                "ControlMaster": "no",
                "LogLevel": "ERROR"
            ]
        )

        let twoHopEntries = try await SFTPClient().listDirectory(config: twoHopConfig, remotePath: targetFixture.env.sftp_root)
        XCTAssertTrue(twoHopEntries.contains { $0.name == "two-hop-verified.txt" }, "Two-hop SFTP with isolated jump & target credentials must succeed")

        // 3. Target has password secret, jump has NO key/secret (agent unavailable) -> target secret MUST NOT leak to jump
        let targetPwHost = Host(
            label: "TargetPW",
            hostname: targetFixture.env.host,
            port: targetFixture.env.port,
            username: targetFixture.env.user,
            authMethod: .password
        )
        let agentOnlyJumpHost = Host(
            label: "AgentJump",
            hostname: jumpFixture.env.host,
            port: jumpFixture.env.port,
            username: jumpFixture.env.user,
            authMethod: .sshAgent
        )
        let targetSecret = "TARGET_ONLY_SECRET_DO_NOT_LEAK_999"
        let isolatedConfig = SSHResolvedConfig(
            host: targetPwHost,
            jump: SSHJumpConfig(host: agentOnlyJumpHost),
            password: targetSecret,
            extraSSHOptions: [
                "StrictHostKeyChecking": "no",
                "UserKnownHostsFile": jumpFixture.knownHostsPath,
                "IdentityAgent": "none",
                "ControlMaster": "no",
                "LogLevel": "ERROR"
            ]
        )

        let isolatedSpec = try builder.buildSFTPLaunch(config: isolatedConfig)
        defer { builder.cleanup(isolatedSpec) }

        let proxyOpt = try XCTUnwrap(isolatedSpec.arguments.first { $0.hasPrefix("ProxyCommand=") })
        let rawProxyToken = String(proxyOpt.dropFirst("ProxyCommand=".count).split(separator: " ").first ?? "")
        let proxyPath = rawProxyToken.trimmingCharacters(in: CharacterSet(charactersIn: "'"))
        let proxyScript = try String(contentsOfFile: proxyPath, encoding: .utf8)
        XCTAssertTrue(proxyScript.contains("unset SSH_ASKPASS"), "Jump proxy without secret must unset SSH_ASKPASS")
        XCTAssertTrue(proxyScript.contains("export SSH_ASKPASS_REQUIRE=never"), "Jump proxy without secret must disable SSH_ASKPASS_REQUIRE")
        XCTAssertFalse(proxyScript.contains(targetSecret), "Target secret must never appear in jump-proxy.sh")

        // Execute jump-proxy.sh directly with parent SSH_ASKPASS pointing to a canary that writes a file if ever called
        let canaryDir = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("tf-canary-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: canaryDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: canaryDir) }
        let canaryHitFile = canaryDir.appendingPathComponent("leaked")
        let canaryScript = canaryDir.appendingPathComponent("canary-askpass.sh")
        try "#!/bin/sh\necho LEAKED > '\(canaryHitFile.path)'\necho '\(targetSecret)'\n".write(to: canaryScript, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: canaryScript.path)

        let jumpRun = try await ProcessRunner.run(
            executablePath: proxyPath,
            arguments: [targetFixture.env.host, String(targetFixture.env.port)],
            environment: [
                "PATH": "/usr/bin:/bin",
                "SSH_ASKPASS": canaryScript.path,
                "SSH_ASKPASS_REQUIRE": "force",
                "DISPLAY": ":0",
                "SSH_AUTH_SOCK": "/tmp/nonexistent-agent-sock-\(UUID().uuidString)"
            ],
            timeout: 10
        )
        XCTAssertNotEqual(jumpRun.exitCode, 0, "Jump without valid key/agent should fail authentication cleanly")
        XCTAssertFalse(FileManager.default.fileExists(atPath: canaryHitFile.path), "Jump process MUST NEVER invoke target's SSH_ASKPASS!")
    }

    func testSFTPClientTrailingSpaceDirectoryRecursiveDeleteProtectsSibling() async throws {
        let repoRoot = EphemeralSSHDFixture.locateRepoRoot()
        let fixture = try EphemeralSSHDFixture(repoRoot: repoRoot)
        defer { fixture.stop() }

        let sftp = SFTPClient()
        let config = fixture.resolvedConfig()
        let remoteRoot = fixture.env.sftp_root

        let siblingDir = "\(remoteRoot)/archive"
        let trailingSpaceDir = "\(remoteRoot)/archive "
        let nestedInTrailing = "\(trailingSpaceDir)/nested"

        try await sftp.makeDirectory(config: config, remotePath: siblingDir)
        try await sftp.makeDirectory(config: config, remotePath: trailingSpaceDir)
        try await sftp.makeDirectory(config: config, remotePath: nestedInTrailing)

        let sentinelData = Data([0xDE, 0xAD, 0xBE, 0xEF, 0x00, 0x11, 0x22, 0x33]) + Data("keep-archive-sibling-exact".utf8)
        let localDir = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("tf-trailing-space-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: localDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: localDir) }

        let localSentinel = localDir.appendingPathComponent("sentinel.bin")
        try sentinelData.write(to: localSentinel)
        let remoteSiblingSentinel = "\(siblingDir)/sentinel.bin"
        try await sftp.upload(config: config, localURL: localSentinel, remotePath: remoteSiblingSentinel, progress: nil)
        try await sftp.writeTextFile(config: config, remotePath: "\(nestedInTrailing)/delete-me.txt", content: "trash")

        // Delete ONLY "archive " recursively
        try await sftp.remove(config: config, remotePath: trailingSpaceDir, isDirectory: true)

        let rootEntries = try await sftp.listDirectory(config: config, remotePath: remoteRoot)
        XCTAssertFalse(rootEntries.contains { $0.name == "archive " }, "'archive ' must be deleted")
        XCTAssertTrue(rootEntries.contains { $0.name == "archive" }, "Sibling 'archive' must survive")

        let downloadedSibling = localDir.appendingPathComponent("verified-sibling.bin")
        try await sftp.download(config: config, remotePath: remoteSiblingSentinel, localURL: downloadedSibling, progress: nil)
        XCTAssertEqual(try Data(contentsOf: downloadedSibling), sentinelData, "Sibling sentinel file must remain intact byte-for-byte")
    }

    func testSFTPClientSpacedOwnerGroupStrictDeleteAbortNonUTF8RejectionAndAtomicDownload() async throws {
        let sftp = SFTPClient()

        // 1. Spaced owner & group parsing (Traditional + ISO date + leading/trailing spaces in filename)
        let spacedListing = """
        sftp> ls -lna
        total 24
        drwxr-xr-x    2 john doe   domain users      96 Dec  1 18:15   spaced dir\(" ")
        -rw-r--r--    1 alice bob  domain users    2048 2026-12-01 18:15:30 report final .txt
        """
        let entries = try sftp.parseListingStrict(output: spacedListing, basePath: "/srv/data")
        XCTAssertEqual(entries.count, 2)
        let dirEntry = try XCTUnwrap(entries.first { $0.isDirectory })
        XCTAssertEqual(dirEntry.name, "  spaced dir ")
        XCTAssertEqual(dirEntry.fullPath, "/srv/data/  spaced dir ")
        let fileEntry = try XCTUnwrap(entries.first { !$0.isDirectory })
        XCTAssertEqual(fileEntry.name, "report final .txt")
        XCTAssertEqual(fileEntry.size, 2048)

        // 2. Strict mode aborts on unparseable line BEFORE executing any rm/rmdir
        let malformedListing = """
        sftp> ls -lna
        -rw-r--r-- 1 501 20 12 Dec 1 18:15 ok.txt
        UNPARSEABLE_GARBAGE_LINE_WITHOUT_VALID_FORMAT
        """
        XCTAssertThrowsError(try sftp.parseListingStrict(output: malformedListing, basePath: "/srv/data")) { error in
            guard case TermFlowEngineError.sftpError = error else {
                XCTFail("Expected TermFlowEngineError.sftpError, got \(error)")
                return
            }
        }

        // End-to-end strict recursive delete abort using a fake SFTP command script that logs every batch
        let mockDir = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("tf-strict-sftp-mock-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: mockDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: mockDir) }

        let logFile = mockDir.appendingPathComponent("commands.log")
        let fakeSFTP = mockDir.appendingPathComponent("fake-sftp.sh")
        let fakeScript = """
        #!/bin/sh
        input=$(/bin/cat)
        printf '%s\\n---\\n' "$input" >> '\(logFile.path)'
        case "$input" in
          rmdir*)
            echo "Couldn't remove directory: Failure" >&2
            exit 1
            ;;
          *ls\\ -lna*)
            echo "sftp> cd \\"/remote/target\\""
            echo "sftp> ls -lna"
            echo "-rw-r--r-- 1 501 20 10 Dec 1 18:15 child.txt"
            echo "CORRUPT_UNPARSEABLE_ENTRY"
            exit 0
            ;;
          *)
            exit 0
            ;;
        esac
        """
        try fakeScript.write(to: fakeSFTP, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: fakeSFTP.path)

        struct FakeSFTPLaunchBuilder: SSHLaunchBuilderProtocol {
            let scriptPath: String
            func buildSSHLaunch(config: SSHResolvedConfig) throws -> SSHLaunchSpec {
                SSHLaunchSpec(executablePath: scriptPath, arguments: [], environment: ["PATH": "/usr/bin:/bin"])
            }
            func buildLocalShellLaunch(shellPath: String, workingDirectory: String?) -> SSHLaunchSpec {
                SSHLaunchSpec(executablePath: "/bin/sh")
            }
            func cleanup(_ spec: SSHLaunchSpec) {}
        }

        let strictSFTP = SFTPClient(launchBuilder: FakeSFTPLaunchBuilder(scriptPath: fakeSFTP.path))
        let dummyConfig = SSHResolvedConfig(host: Host(label: "Mock", hostname: "127.0.0.1"))
        do {
            try await strictSFTP.remove(config: dummyConfig, remotePath: "/remote/target", isDirectory: true)
            XCTFail("Expected strict recursive delete to abort on unparseable listing line")
        } catch let error as TermFlowEngineError {
            guard case .sftpError = error else {
                XCTFail("Expected TermFlowEngineError.sftpError, got \(error)")
                return
            }
        }
        let loggedCommands = try String(contentsOf: logFile, encoding: .utf8)
        XCTAssertFalse(loggedCommands.contains("rm \"/remote/target/child.txt\""), "No child rm command may execute after unparseable listing")

        // 3. Real sshd tests for readTextFile NUL / Latin-1 rejection & atomic download failure safety
        let repoRoot = EphemeralSSHDFixture.locateRepoRoot()
        let fixture = try EphemeralSSHDFixture(repoRoot: repoRoot)
        defer { fixture.stop() }

        let config = fixture.resolvedConfig()
        let remoteRoot = fixture.env.sftp_root

        let nulPath = "\(remoteRoot)/has-nul.bin"
        try Data([0x48, 0x65, 0x00, 0x6C, 0x6F]).write(to: URL(fileURLWithPath: nulPath))
        do {
            _ = try await sftp.readTextFile(config: config, remotePath: nulPath, maxBytes: 4096)
            XCTFail("Expected readTextFile to reject NUL-containing binary file")
        } catch let error as TermFlowEngineError {
            guard case .sftpError = error else {
                XCTFail("Expected sftpError for NUL bytes, got \(error)")
                return
            }
        }

        let latin1Path = "\(remoteRoot)/latin1-non-utf8.txt"
        try Data([0x43, 0x61, 0x66, 0xE9, 0xFF, 0xFE]).write(to: URL(fileURLWithPath: latin1Path))
        do {
            _ = try await sftp.readTextFile(config: config, remotePath: latin1Path, maxBytes: 4096)
            XCTFail("Expected readTextFile to reject invalid UTF-8 (Latin-1) bytes")
        } catch let error as TermFlowEngineError {
            guard case .sftpError = error else {
                XCTFail("Expected sftpError for non-UTF-8 bytes, got \(error)")
                return
            }
        }

        // Atomic download failure must preserve existing local file and clean up .part file
        let localTarget = mockDir.appendingPathComponent("existing-local.conf")
        let originalLocalContent = "ORIGINAL_LOCAL_DATA_MUST_SURVIVE"
        try originalLocalContent.write(to: localTarget, atomically: true, encoding: .utf8)

        do {
            try await sftp.download(
                config: config,
                remotePath: "\(remoteRoot)/nonexistent-remote-file.bin",
                localURL: localTarget,
                progress: nil
            )
            XCTFail("Expected download of missing remote file to fail")
        } catch {
            // Expected failure
        }

        XCTAssertEqual(try String(contentsOf: localTarget, encoding: .utf8), originalLocalContent)
        let leftoverParts = try FileManager.default.contentsOfDirectory(atPath: mockDir.path)
            .filter { $0.hasPrefix(".tf-dl-") && $0.hasSuffix(".part") }
        XCTAssertTrue(leftoverParts.isEmpty, "Failed download must clean up temporary .part file; found: \(leftoverParts)")
    }

    func testPortForwardManagerRemoteTunnelRealTrafficRejectionAndStatusCallbacks() async throws {
        let repoRoot = EphemeralSSHDFixture.locateRepoRoot()
        let fixture = try EphemeralSSHDFixture(repoRoot: repoRoot)
        defer { fixture.stop() }

        let localHTTPPort = try EphemeralSSHDFixture.allocateFreeTCPPort()
        let remoteListenPort = try EphemeralSSHDFixture.allocateFreeTCPPort()
        let expectedBody = "TERMFLOW_REMOTE_FORWARD_VERIFIED_\(localHTTPPort)_\(remoteListenPort)"

        // Start a real local Python HTTP server on 127.0.0.1:localHTTPPort
        let serverProcess = Process()
        serverProcess.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        serverProcess.arguments = [
            "-c",
            """
            import http.server, sys
            body = sys.argv[2].encode('utf-8')
            class H(http.server.BaseHTTPRequestHandler):
                def do_GET(self):
                    self.send_response(200)
                    self.send_header('Content-Type', 'text/plain')
                    self.send_header('Content-Length', str(len(body)))
                    self.end_headers()
                    self.wfile.write(body)
                def log_message(self, *args):
                    pass
            http.server.HTTPServer(('127.0.0.1', int(sys.argv[1])), H).serve_forever()
            """,
            String(localHTTPPort),
            expectedBody
        ]
        serverProcess.standardOutput = FileHandle.nullDevice
        serverProcess.standardError = FileHandle.nullDevice
        try serverProcess.run()
        defer {
            let pid = serverProcess.processIdentifier
            if serverProcess.isRunning {
                serverProcess.terminate()
            }
            if pid > 0 {
                var status: Int32 = 0
                var reaped = false
                for _ in 0..<30 {
                    let rc = waitpid(pid, &status, WNOHANG)
                    if rc == pid || rc < 0 {
                        reaped = true
                        break
                    }
                    usleep(10_000)
                }
                if !reaped {
                    _ = Darwin.kill(pid, SIGKILL)
                    _ = waitpid(pid, &status, WNOHANG)
                }
            }
        }

        let sessionConfig = URLSessionConfiguration.ephemeral
        sessionConfig.connectionProxyDictionary = [:]
        sessionConfig.timeoutIntervalForRequest = 5
        let directSession = URLSession(configuration: sessionConfig)

        var httpReady = false
        for _ in 0..<40 {
            if let (_, resp) = try? await directSession.data(from: URL(string: "http://127.0.0.1:\(localHTTPPort)/health")!),
               (resp as? HTTPURLResponse)?.statusCode == 200 {
                httpReady = true
                break
            }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        XCTAssertTrue(httpReady, "Local Python HTTP server failed to start")

        final class StatusEventRecorder: @unchecked Sendable {
            private let lock = NSLock()
            private var events: [(UUID, TunnelStatus)] = []
            func record(_ id: UUID, _ status: TunnelStatus) {
                lock.lock()
                events.append((id, status))
                lock.unlock()
            }
            var all: [(UUID, TunnelStatus)] {
                lock.lock()
                defer { lock.unlock() }
                return events
            }
        }

        let recorder = StatusEventRecorder()
        let manager = PortForwardManager()
        defer { manager.stopAllSynchronously() }
        await manager.setStatusChangeHandler { id, status in
            recorder.record(id, status)
        }

        let config = fixture.resolvedConfig()

        // 1. Real -R remote forward traffic & confirmation
        let remoteRule = PortForwardRule(
            label: "Remote HTTP Tunnel",
            hostId: config.host.id,
            direction: .remote,
            bindAddress: "127.0.0.1",
            localPort: localHTTPPort,
            remoteHost: "127.0.0.1",
            remotePort: remoteListenPort
        )

        let remoteStatus = try await manager.start(rule: remoteRule, config: config)
        guard case .running(let remotePID) = remoteStatus else {
            XCTFail("Expected -R tunnel to reach .running after remote forward confirmation; got \(remoteStatus)")
            return
        }
        XCTAssertGreaterThan(remotePID, 0)

        let (data, response) = try await directSession.data(from: URL(string: "http://127.0.0.1:\(remoteListenPort)/health")!)
        let httpResp = try XCTUnwrap(response as? HTTPURLResponse)
        XCTAssertEqual(httpResp.statusCode, 200)
        XCTAssertEqual(String(data: data, encoding: .utf8), expectedBody)

        // 2. Unexpected process exit must trigger setStatusChangeHandler with .failed(...)
        _ = Darwin.kill(remotePID, SIGKILL)
        var sawFailedCallback = false
        for _ in 0..<60 {
            if recorder.all.contains(where: { id, st in
                guard id == remoteRule.id else { return false }
                if case .failed = st { return true }
                return false
            }) {
                sawFailedCallback = true
                break
            }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        XCTAssertTrue(sawFailedCallback, "Unexpected tunnel exit must notify statusChangeHandler with .failed; events=\(recorder.all)")
        let finalRemoteStatus = await manager.status(for: remoteRule.id)
        if case .failed = finalRemoteStatus {
            // Expected
        } else {
            XCTFail("Expected .failed status after unexpected exit, got \(finalRemoteStatus)")
        }

        // 3. Rejected -R remote forward (remote listen port already occupied) must return .failed (NOT fake .running)
        let occupiedRemotePort = try EphemeralSSHDFixture.allocateFreeTCPPort()
        let sock = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        XCTAssertGreaterThanOrEqual(sock, 0)
        defer { Darwin.close(sock) }
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = UInt16(occupiedRemotePort).bigEndian
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        let bindRC = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.bind(sock, sockPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        XCTAssertEqual(bindRC, 0)
        XCTAssertEqual(Darwin.listen(sock, 4), 0)

        let rejectedRule = PortForwardRule(
            label: "Rejected Remote Tunnel",
            hostId: config.host.id,
            direction: .remote,
            bindAddress: "127.0.0.1",
            localPort: localHTTPPort,
            remoteHost: "127.0.0.1",
            remotePort: occupiedRemotePort
        )
        let rejectedStatus = try await manager.start(rule: rejectedRule, config: config)
        guard case .failed(let errorMessage) = rejectedStatus else {
            XCTFail("Expected rejected -R tunnel to return .failed, got \(rejectedStatus)")
            return
        }
        XCTAssertFalse(errorMessage.contains("debug1:"), "UI error text must filter debug1: lines; got: \(errorMessage)")
    }

    // MARK: - 9. Round 2 Hardening Regression Tests (P0-2, P1-1, P1-2, P1-8)

    private func startCustomEphemeralSSHD(
        authorizedPublicKeys: String,
        extraConfigLines: [String]
    ) throws -> (stateDir: URL, port: Int, pid: Int32, logURL: URL, knownHostsPath: String, stop: () -> Void) {
        let stateDir = URL(fileURLWithPath: "/tmp", isDirectory: true)
            .appendingPathComponent("tf-r2-sshd-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: stateDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])

        let port = try EphemeralSSHDFixture.allocateFreeTCPPort()
        let hostKey = stateDir.appendingPathComponent("ssh_host_ed25519_key")
        let authKeys = stateDir.appendingPathComponent("authorized_keys")
        let cfgURL = stateDir.appendingPathComponent("sshd_config")
        let logURL = stateDir.appendingPathComponent("sshd.log")
        let pidURL = stateDir.appendingPathComponent("sshd.pid")
        let knownHostsPath = stateDir.appendingPathComponent("known_hosts").path

        let keygen = Process()
        keygen.executableURL = URL(fileURLWithPath: "/usr/bin/ssh-keygen")
        keygen.arguments = ["-t", "ed25519", "-N", "", "-f", hostKey.path, "-q"]
        try keygen.run()
        keygen.waitUntilExit()
        XCTAssertEqual(keygen.terminationStatus, 0)

        try authorizedPublicKeys.write(to: authKeys, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: hostKey.path)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: authKeys.path)

        var configLines = [
            "ListenAddress 127.0.0.1",
            "Port \(port)",
            "HostKey \(hostKey.path)",
            "AuthorizedKeysFile \(authKeys.path)",
            "Subsystem sftp /usr/libexec/sftp-server",
            "AllowTcpForwarding yes",
            "PubkeyAuthentication yes",
            "UsePAM no",
            "StrictModes no",
            "LogLevel VERBOSE",
            "PidFile \(pidURL.path)"
        ]
        configLines.append(contentsOf: extraConfigLines)
        try (configLines.joined(separator: "\n") + "\n").write(to: cfgURL, atomically: true, encoding: .utf8)

        let sshd = Process()
        sshd.executableURL = URL(fileURLWithPath: "/usr/sbin/sshd")
        sshd.arguments = ["-f", cfgURL.path, "-E", logURL.path]
        try sshd.run()
        sshd.waitUntilExit()
        guard sshd.terminationStatus == 0 else {
            let logText = (try? String(contentsOf: logURL, encoding: .utf8)) ?? ""
            try? FileManager.default.removeItem(at: stateDir)
            throw NSError(domain: "CustomSSHD", code: Int(sshd.terminationStatus), userInfo: [NSLocalizedDescriptionKey: "sshd failed: \(logText)"])
        }

        // Wait for pid file and TCP listener
        var pid: Int32 = 0
        let deadline = Date().addingTimeInterval(5.0)
        while Date() < deadline {
            if let pidText = try? String(contentsOf: pidURL, encoding: .utf8),
               let parsed = Int32(pidText.trimmingCharacters(in: .whitespacesAndNewlines)),
               parsed > 0 {
                pid = parsed
                break
            }
            usleep(20_000)
        }
        XCTAssertGreaterThan(pid, 0)

        let stop: () -> Void = {
            if pid > 0 && Darwin.kill(pid, 0) == 0 {
                _ = Darwin.kill(pid, SIGTERM)
                for _ in 0..<25 {
                    if Darwin.kill(pid, 0) != 0 { break }
                    usleep(20_000)
                }
                if Darwin.kill(pid, 0) == 0 {
                    _ = Darwin.kill(pid, SIGKILL)
                }
            }
            try? FileManager.default.removeItem(at: stateDir)
        }

        return (stateDir, port, pid, logURL, knownHostsPath, stop)
    }

    func testSSHAskPassP02TwoStageAuthNoLeakAndPromptHardening() async throws {
        let testRoot = URL(fileURLWithPath: "/tmp", isDirectory: true)
            .appendingPathComponent("tf-r2-p02-ephemeral-\(UUID().uuidString.lowercased())", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: testRoot) }
        let builder = SSHLaunchBuilder(ephemeralRootDirectory: testRoot)

        // Generate an encrypted key inside a >110 UTF-8 byte path (with multi-byte UTF-8 near byte 100!)
        let longKeyDir = URL(fileURLWithPath: "/tmp", isDirectory: true)
            .appendingPathComponent("tf-p02-very-long-key-directory-segment-1234567890-abcdef", isDirectory: true)
            .appendingPathComponent("nested-中文路径-测试边界-0123456789abcdef", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: longKeyDir.deletingLastPathComponent()) }

        let keyPassphrase = "LocalKeyPassphrase#NeverSendRemote2026"
        let encryptedKey = try await SSHKeyGenerator().generateKeyPair(
            label: "LongPathKey",
            type: "ed25519",
            destinationDirectory: longKeyDir,
            passphrase: keyPassphrase
        )
        XCTAssertGreaterThan(encryptedKey.privateKeyPath.utf8.count, 110, "Key path must exceed 100 UTF-8 bytes to verify %.100s truncation")

        // Path A: Unauthorized encrypted key on SFTP/Tunnel with server enabling Password + KbdInteractive -> MUST NOT fall back
        let pathAServer = try startCustomEphemeralSSHD(
            authorizedPublicKeys: "",
            extraConfigLines: [
                "PasswordAuthentication yes",
                "KbdInteractiveAuthentication yes"
            ]
        )
        defer { pathAServer.stop() }

        let currentUser = NSUserName()
        let pathAHost = Host(
            label: "PathA",
            hostname: "127.0.0.1",
            port: pathAServer.port,
            username: currentUser,
            authMethod: .privateKey
        )
        let pathAConfig = SSHResolvedConfig(
            host: pathAHost,
            privateKeyPath: encryptedKey.privateKeyPath,
            passphrase: keyPassphrase,
            extraSSHOptions: [
                "StrictHostKeyChecking": "no",
                "UserKnownHostsFile": pathAServer.knownHostsPath,
                "IdentityAgent": "none",
                "ControlMaster": "no",
                "LogLevel": "ERROR"
            ]
        )
        let pathASpec = try builder.buildSFTPLaunch(config: pathAConfig)
        defer { builder.cleanup(pathASpec) }
        XCTAssertTrue(pathASpec.arguments.contains("PasswordAuthentication=no"))
        XCTAssertTrue(pathASpec.arguments.contains("KbdInteractiveAuthentication=no"))

        let sftpWithBuilder = SFTPClient(launchBuilder: builder)
        do {
            _ = try await sftpWithBuilder.listDirectory(config: pathAConfig, remotePath: "/tmp")
            XCTFail("Unauthorized key on SFTP must fail without falling back to password/kbd-interactive")
        } catch {
            // Expected failure
        }

        // Path B: Real two-stage AuthenticationMethods publickey,password sshd + >110-byte key path
        let pathBServer = try startCustomEphemeralSSHD(
            authorizedPublicKeys: encryptedKey.publicKeyContent + "\n",
            extraConfigLines: [
                "PasswordAuthentication yes",
                "KbdInteractiveAuthentication no",
                "AuthenticationMethods publickey,password"
            ]
        )
        defer { pathBServer.stop() }

        let pathBHost = Host(
            label: "PathB",
            hostname: "127.0.0.1",
            port: pathBServer.port,
            username: currentUser,
            authMethod: .privateKey
        )
        let pathBConfig = SSHResolvedConfig(
            host: pathBHost,
            privateKeyPath: encryptedKey.privateKeyPath,
            passphrase: keyPassphrase,
            extraSSHOptions: [
                "StrictHostKeyChecking": "no",
                "UserKnownHostsFile": pathBServer.knownHostsPath,
                "IdentityAgent": "none",
                "ControlMaster": "no",
                "BatchMode": "no",
                "PasswordAuthentication": "yes"
            ]
        )
        let pathBSpec = try builder.buildSSHLaunch(config: pathBConfig)
        defer { builder.cleanup(pathBSpec) }

        let runResult = try await ProcessRunner.run(
            executablePath: pathBSpec.executablePath,
            arguments: pathBSpec.arguments + ["true"],
            environment: pathBSpec.environment,
            timeout: 10
        )
        XCTAssertNotEqual(runResult.exitCode, 0, "Two-stage publickey,password must fail at stage 2 rather than leaking passphrase as password")

        // Give sshd a brief moment to flush sshd.log
        try await Task.sleep(nanoseconds: 100_000_000)
        let sshdLog = (try? String(contentsOf: pathBServer.logURL, encoding: .utf8)) ?? ""
        XCTAssertTrue(
            sshdLog.contains("Partial publickey for ") || sshdLog.contains("Accepted partial publickey"),
            "Stage 1 must unlock >110-byte key via %.100s prompt; sshd.log:\n\(sshdLog)"
        )
        XCTAssertFalse(sshdLog.contains("Accepted password"), "Stage 2 must never authenticate with leaked passphrase")

        let cleanupDir = try XCTUnwrap(pathBSpec.askPassCleanupPath)
        let targetLockPath = URL(fileURLWithPath: cleanupDir).appendingPathComponent("target-used.lock").path
        XCTAssertTrue(FileManager.default.fileExists(atPath: targetLockPath), "Stage 1 should have consumed target-used.lock")

        // Direct test: simulated remote keyboard-interactive challenge & password prompt MUST be rejected by passphrase helper
        let freshPassphraseSpec = try builder.buildSSHLaunch(config: pathBConfig)
        defer { builder.cleanup(freshPassphraseSpec) }
        let freshPassphraseAskPass = try XCTUnwrap(freshPassphraseSpec.environment["SSH_ASKPASS"])
        let freshLock = URL(fileURLWithPath: try XCTUnwrap(freshPassphraseSpec.askPassCleanupPath))
            .appendingPathComponent("target-used.lock").path

        let spoofedRemoteChallenge = try await ProcessRunner.run(
            executablePath: freshPassphraseAskPass,
            arguments: ["(\(currentUser)@127.0.0.1) Enter passphrase for key '\(encryptedKey.privateKeyPath)': "],
            timeout: 5
        )
        XCTAssertNotEqual(spoofedRemoteChallenge.exitCode, 0)
        XCTAssertTrue(spoofedRemoteChallenge.stdoutString.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: freshLock), "Rejected prompt must not consume single-use lock")

        let stage2PasswordPrompt = try await ProcessRunner.run(
            executablePath: freshPassphraseAskPass,
            arguments: ["\(currentUser)@127.0.0.1's password: "],
            timeout: 5
        )
        XCTAssertNotEqual(stage2PasswordPrompt.exitCode, 0)
        XCTAssertTrue(stage2PasswordPrompt.stdoutString.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: freshLock), "Password prompt must not consume passphrase lock")

        // Verify password helper allows code@token.example.com without false-positive rejection & enforces single-use lock
        let tokenUserHost = Host(label: "TokenHost", hostname: "token.example.com", port: 22, username: "code", authMethod: .password)
        let pwSpec1 = try builder.buildSSHLaunch(config: SSHResolvedConfig(host: tokenUserHost, password: "ValidPW#1"))
        defer { builder.cleanup(pwSpec1) }
        let pwScript1 = try XCTUnwrap(pwSpec1.environment["SSH_ASKPASS"])
        let res1 = try await ProcessRunner.run(executablePath: pwScript1, arguments: ["code@token.example.com's password: "], timeout: 5)
        XCTAssertEqual(res1.exitCode, 0)
        XCTAssertEqual(res1.stdoutString, "ValidPW#1")
        let res1Second = try await ProcessRunner.run(executablePath: pwScript1, arguments: ["code@token.example.com's password: "], timeout: 5)
        XCTAssertNotEqual(res1Second.exitCode, 0)
        XCTAssertTrue(res1Second.stdoutString.isEmpty)

        let pwSpec2 = try builder.buildSSHLaunch(config: SSHResolvedConfig(host: tokenUserHost, password: "ValidPW#2"))
        defer { builder.cleanup(pwSpec2) }
        let pwScript2 = try XCTUnwrap(pwSpec2.environment["SSH_ASKPASS"])
        let res2 = try await ProcessRunner.run(executablePath: pwScript2, arguments: ["(code@token.example.com) Password: "], timeout: 5)
        XCTAssertEqual(res2.exitCode, 0)
        XCTAssertEqual(res2.stdoutString, "ValidPW#2")

        // Verify passphrase without privateKeyPath does NOT arm an askpass helper
        let noKeyPassphraseHost = Host(label: "NoKey", hostname: "127.0.0.1", port: 22, username: "ops", authMethod: .privateKey)
        let noKeySpec = try builder.buildSSHLaunch(config: SSHResolvedConfig(host: noKeyPassphraseHost, privateKeyPath: nil, passphrase: "ShouldNotArm"))
        defer { builder.cleanup(noKeySpec) }
        XCTAssertNil(noKeySpec.environment["SSH_ASKPASS"])
        XCTAssertNil(noKeySpec.askPassCleanupPath)

        // Verify dual-hop jump + target use independent jump-used.lock and target-used.lock
        let dualJumpHost = Host(label: "DualJump", hostname: "jump.example.com", port: 22, username: "ops", authMethod: .password)
        let dualSpec = try builder.buildSSHLaunch(config: SSHResolvedConfig(
            host: tokenUserHost,
            jump: SSHJumpConfig(host: dualJumpHost, password: "JumpPW#1"),
            password: "TargetPW#1"
        ))
        defer { builder.cleanup(dualSpec) }
        let dualDir = URL(fileURLWithPath: try XCTUnwrap(dualSpec.askPassCleanupPath))
        let jumpScript = dualDir.appendingPathComponent("jump-askpass.sh").path
        let targetScript = dualDir.appendingPathComponent("askpass.sh").path
        let jumpCall = try await ProcessRunner.run(executablePath: jumpScript, arguments: ["ops@jump.example.com's password: "], timeout: 5)
        XCTAssertEqual(jumpCall.exitCode, 0)
        XCTAssertEqual(jumpCall.stdoutString, "JumpPW#1")
        let targetCall = try await ProcessRunner.run(executablePath: targetScript, arguments: ["code@token.example.com's password: "], timeout: 5)
        XCTAssertEqual(targetCall.exitCode, 0)
        XCTAssertEqual(targetCall.stdoutString, "TargetPW#1")
        XCTAssertTrue(FileManager.default.fileExists(atPath: dualDir.appendingPathComponent("jump-used.lock").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: dualDir.appendingPathComponent("target-used.lock").path))
    }

    func testSFTPClientChineseUTF8FilenamesRoundTrip() async throws {
        let repoRoot = EphemeralSSHDFixture.locateRepoRoot()
        let fixture = try EphemeralSSHDFixture(repoRoot: repoRoot)
        defer { fixture.stop() }

        let sftp = SFTPClient()
        let config = fixture.resolvedConfig()
        let remoteRoot = fixture.env.sftp_root

        let chineseDirName = "测试目录 2026"
        let chineseFileName = "中文配置 空格.conf"
        let remoteDirPath = "\(remoteRoot)/\(chineseDirName)"
        let remoteFilePath = "\(remoteDirPath)/\(chineseFileName)"

        try await sftp.makeDirectory(config: config, remotePath: remoteDirPath)

        let originalText = "# 中文配置测试\nserver_name = 测试服务器;\n"
        try await sftp.writeTextFile(config: config, remotePath: remoteFilePath, content: originalText)

        // listDirectory on parent and child MUST return raw UTF-8 names (not \346 octal escapes)
        let rootEntries = try await sftp.listDirectory(config: config, remotePath: remoteRoot)
        XCTAssertTrue(rootEntries.contains { $0.name == chineseDirName && $0.isDirectory }, "Expected raw UTF-8 dir name; got: \(rootEntries.map(\.name))")

        let dirEntries = try await sftp.listDirectory(config: config, remotePath: remoteDirPath)
        let fileEntry = try XCTUnwrap(dirEntries.first { $0.name == chineseFileName }, "Expected raw UTF-8 filename; got: \(dirEntries.map(\.name))")
        XCTAssertEqual(fileEntry.fullPath, remoteFilePath)

        // readTextFile & download
        let readBack = try await sftp.readTextFile(config: config, remotePath: remoteFilePath, maxBytes: 65536)
        XCTAssertEqual(readBack, originalText)

        let localDir = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("tf-utf8-sftp-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: localDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: localDir) }
        let localDownload = localDir.appendingPathComponent(chineseFileName)
        try await sftp.download(config: config, remotePath: remoteFilePath, localURL: localDownload, progress: nil)
        XCTAssertEqual(try String(contentsOf: localDownload, encoding: .utf8), originalText)

        // remove file and directory
        try await sftp.remove(config: config, remotePath: remoteFilePath, isDirectory: false)
        try await sftp.remove(config: config, remotePath: remoteDirPath, isDirectory: true)
        let afterDelete = try await sftp.listDirectory(config: config, remotePath: remoteRoot)
        XCTAssertFalse(afterDelete.contains { $0.name == chineseDirName })
    }

    func testSSHLaunchBuilderInteractiveAuthSentinelAndOptionBlock() async throws {
        let testRoot = URL(fileURLWithPath: "/tmp", isDirectory: true)
            .appendingPathComponent("tf-r2-sentinel-ephemeral-\(UUID().uuidString.lowercased())", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: testRoot) }
        let builder = SSHLaunchBuilder(ephemeralRootDirectory: testRoot)

        // 1. extraSSHOptions must reject LocalCommand / PermitLocalCommand (case-insensitive)
        let baseHost = Host(label: "SentinelHost", hostname: "127.0.0.1", port: 22, username: "ops")
        XCTAssertThrowsError(try builder.buildSSHLaunch(config: SSHResolvedConfig(host: baseHost, extraSSHOptions: ["LocalCommand": "/usr/bin/id"])))
        XCTAssertThrowsError(try builder.buildSSHLaunch(config: SSHResolvedConfig(host: baseHost, extraSSHOptions: ["permitlocalcommand": "yes"])))

        // 2. requiresAuthSentinel: false preserves ControlMaster=auto and authSentinelPath == nil
        let muxSpec = try builder.buildInteractiveSSHLaunch(config: SSHResolvedConfig(host: baseHost), requiresAuthSentinel: false)
        defer { builder.cleanup(muxSpec) }
        XCTAssertTrue(muxSpec.arguments.contains("ControlMaster=auto"))
        XCTAssertNil(muxSpec.authSentinelPath)

        // 3. requiresAuthSentinel: true disables mux, adds PermitLocalCommand/LocalCommand, and fires on real sshd
        let repoRoot = EphemeralSSHDFixture.locateRepoRoot()
        let fixture = try EphemeralSSHDFixture(repoRoot: repoRoot)
        defer { fixture.stop() }

        let sentinelSpec = try builder.buildInteractiveSSHLaunch(config: fixture.resolvedConfig(), requiresAuthSentinel: true)
        defer { builder.cleanup(sentinelSpec) }
        XCTAssertTrue(sentinelSpec.arguments.contains("ControlMaster=no"))
        XCTAssertTrue(sentinelSpec.arguments.contains("ControlPath=none"))
        XCTAssertTrue(sentinelSpec.arguments.contains("PermitLocalCommand=yes"))
        let sentinelPath = try XCTUnwrap(sentinelSpec.authSentinelPath)
        let cleanupPath = try XCTUnwrap(sentinelSpec.askPassCleanupPath)
        XCTAssertTrue(sentinelSpec.arguments.contains { $0.hasPrefix("LocalCommand=/usr/bin/touch ") && $0.contains(sentinelPath) })
        XCTAssertFalse(FileManager.default.fileExists(atPath: sentinelPath))

        let pty = PTYSessionController()
        try pty.start(
            executable: sentinelSpec.executablePath,
            arguments: sentinelSpec.arguments,
            environment: sentinelSpec.environment,
            cols: 80,
            rows: 24
        )
        defer { pty.terminate() }

        let deadline = Date().addingTimeInterval(6.0)
        var sentinelAppeared = false
        while Date() < deadline {
            if FileManager.default.fileExists(atPath: sentinelPath) {
                sentinelAppeared = true
                break
            }
            try await Task.sleep(nanoseconds: 40_000_000)
        }
        XCTAssertTrue(sentinelAppeared, "OpenSSH LocalCommand must touch auth-ok sentinel after real authentication")

        pty.write("exit\n")
        builder.cleanup(sentinelSpec)
        XCTAssertFalse(FileManager.default.fileExists(atPath: cleanupPath))
    }

    func testSSHLaunchBuilderJumpPortInheritZeroVsExplicit22WithRealSSHConfig() async throws {
        let testRoot = URL(fileURLWithPath: "/tmp", isDirectory: true)
            .appendingPathComponent("tf-r5-jumpport-\(UUID().uuidString.lowercased())", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: testRoot) }
        let builder = SSHLaunchBuilder(ephemeralRootDirectory: testRoot)

        let bastionId = UUID()
        let bastionPort0 = Host(id: bastionId, label: "Bastion", hostname: "bastion", port: 0, username: "ops", authMethod: .sshAgent)
        let bastionPort22 = Host(id: bastionId, label: "Bastion", hostname: "bastion", port: 22, username: "ops", authMethod: .sshAgent)
        let bastionPwPort0 = Host(id: bastionId, label: "Bastion", hostname: "bastion", port: 0, username: "ops", authMethod: .password)
        let bastionPwPort22 = Host(id: bastionId, label: "Bastion", hostname: "bastion", port: 22, username: "ops", authMethod: .password)
        let target = Host(label: "Private", hostname: "10.0.0.50", port: 22, username: "deploy", authMethod: .sshAgent)

        // 1. Direct buildSSHLaunch: port=0 omits -p, port=22 passes -p 22
        let direct0 = try builder.buildSSHLaunch(config: SSHResolvedConfig(host: bastionPort0))
        let direct22 = try builder.buildSSHLaunch(config: SSHResolvedConfig(host: bastionPort22))
        defer {
            builder.cleanup(direct0)
            builder.cleanup(direct22)
        }
        XCTAssertFalse(direct0.arguments.contains("-p"), "Direct port=0 must omit -p; args=\(direct0.arguments)")
        XCTAssertTrue(direct22.arguments.contains("-p"))
        XCTAssertTrue(direct22.arguments.contains("22"))

        // 2. Managed-password jump (jump-proxy.sh): port=0 omits -p, port=22 includes -p 22
        let proxySpec0 = try builder.buildSSHLaunch(config: SSHResolvedConfig(
            host: target,
            jump: SSHJumpConfig(host: bastionPwPort0, password: "JumpPW#0")
        ))
        let proxySpec22 = try builder.buildSSHLaunch(config: SSHResolvedConfig(
            host: target,
            jump: SSHJumpConfig(host: bastionPwPort22, password: "JumpPW#22")
        ))
        defer {
            builder.cleanup(proxySpec0)
            builder.cleanup(proxySpec22)
        }
        let proxyPath0 = try XCTUnwrap(proxySpec0.askPassCleanupPath).appending("/jump-proxy.sh")
        let proxyPath22 = try XCTUnwrap(proxySpec22.askPassCleanupPath).appending("/jump-proxy.sh")
        let script0 = try String(contentsOfFile: proxyPath0, encoding: .utf8)
        let script22 = try String(contentsOfFile: proxyPath22, encoding: .utf8)
        XCTAssertFalse(script0.contains(" -p "), "jump-proxy.sh for port=0 must omit -p; script:\n\(script0)")
        XCTAssertTrue(script22.contains(" -p 22 "), "jump-proxy.sh for port=22 must pass -p 22; script:\n\(script22)")

        // ControlPath differs between jump port=0 and jump port=22
        let cp0 = proxySpec0.arguments.first { $0.hasPrefix("ControlPath=") }
        let cp22 = proxySpec22.arguments.first { $0.hasPrefix("ControlPath=") }
        XCTAssertNotNil(cp0)
        XCTAssertNotNil(cp22)
        XCTAssertNotEqual(cp0, cp22)

        // 3. Native -J jump: port=0 generates ops@bastion (no :22), port=22 generates ops@bastion:22
        let nativeJ0 = try builder.buildSSHLaunch(config: SSHResolvedConfig(host: target, jump: SSHJumpConfig(host: bastionPort0)))
        let nativeJ22 = try builder.buildSSHLaunch(config: SSHResolvedConfig(host: target, jump: SSHJumpConfig(host: bastionPort22)))
        defer {
            builder.cleanup(nativeJ0)
            builder.cleanup(nativeJ22)
        }
        XCTAssertTrue(nativeJ0.arguments.contains("-J"))
        XCTAssertTrue(nativeJ0.arguments.contains("ops@bastion"), "Expected ops@bastion without :22; args=\(nativeJ0.arguments)")
        XCTAssertFalse(nativeJ0.arguments.contains("ops@bastion:22"))
        XCTAssertTrue(nativeJ22.arguments.contains("-J"))
        XCTAssertTrue(nativeJ22.arguments.contains("ops@bastion:22"), "Expected ops@bastion:22; args=\(nativeJ22.arguments)")

        // 4. Real OpenSSH `ssh -G -F <temp_ssh_config>` effective port verification
        let tempCfgDir = URL(fileURLWithPath: "/tmp", isDirectory: true)
            .appendingPathComponent("tf-r5-sshcfg-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: tempCfgDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempCfgDir) }

        let sshConfigURL = tempCfgDir.appendingPathComponent("config")
        try """
        Host bastion
            HostName 127.0.0.1
            User ops
            Port 2222
        """.write(to: sshConfigURL, atomically: true, encoding: .utf8)

        func resolveEffectivePort(extraArgs: [String]) async throws -> String {
            let res = try await ProcessRunner.run(
                executablePath: "/usr/bin/ssh",
                arguments: ["-G", "-F", sshConfigURL.path] + extraArgs,
                timeout: 5
            )
            XCTAssertEqual(res.exitCode, 0, "ssh -G failed: \(res.stderrString)")
            for line in res.stdoutString.split(separator: "\n") {
                if line.hasPrefix("port ") {
                    return String(line.dropFirst("port ".count)).trimmingCharacters(in: .whitespacesAndNewlines)
                }
            }
            return ""
        }

        // Direct path matches ssh_config Port 2222 for port=0 and explicit 22 for port=22
        let resolvedDirect0 = try await resolveEffectivePort(extraArgs: direct0.arguments)
        let resolvedDirect22 = try await resolveEffectivePort(extraArgs: direct22.arguments)
        XCTAssertEqual(resolvedDirect0, "2222")
        XCTAssertEqual(resolvedDirect22, "22")

        // Jump proxy inner ssh invocation (without -p for port=0 vs -p 22 for port=22) resolves identically
        let resolvedJump0 = try await resolveEffectivePort(extraArgs: ["--", "ops@bastion"])
        let resolvedJump22 = try await resolveEffectivePort(extraArgs: ["-p", "22", "--", "ops@bastion"])
        XCTAssertEqual(resolvedJump0, "2222")
        XCTAssertEqual(resolvedJump22, "22")

        // Native -J preserves ProxyJump without :22 for port=0 so OpenSSH inherits Port 2222 from ssh_config
        let resNativeJ0 = try await ProcessRunner.run(
            executablePath: "/usr/bin/ssh",
            arguments: ["-G", "-F", sshConfigURL.path] + nativeJ0.arguments,
            timeout: 5
        )
        XCTAssertEqual(resNativeJ0.exitCode, 0)
        XCTAssertTrue(resNativeJ0.stdoutString.contains("proxyjump ops@bastion\n"), "Expected proxyjump ops@bastion; got:\n\(resNativeJ0.stdoutString)")

        let resNativeJ22 = try await ProcessRunner.run(
            executablePath: "/usr/bin/ssh",
            arguments: ["-G", "-F", sshConfigURL.path] + nativeJ22.arguments,
            timeout: 5
        )
        XCTAssertEqual(resNativeJ22.exitCode, 0)
        XCTAssertTrue(resNativeJ22.stdoutString.contains("proxyjump ops@bastion:22\n"), "Expected proxyjump ops@bastion:22; got:\n\(resNativeJ22.stdoutString)")
    }

    func testPersistentSFTPSessionReusesSingleProcessAndRecoversAfterError() async throws {
        let sftpServerPath = "/usr/libexec/sftp-server"
        guard FileManager.default.isExecutableFile(atPath: sftpServerPath) else {
            throw XCTSkip("Local sftp-server unavailable at \(sftpServerPath)")
        }

        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("TermFlowPersistentSFTP-\(UUID().uuidString)", isDirectory: true)
        let dirA = tempRoot.appendingPathComponent("Alpha Dir", isDirectory: true)
        let dirB = tempRoot.appendingPathComponent("Beta", isDirectory: true)
        try FileManager.default.createDirectory(at: dirA, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: dirB, withIntermediateDirectories: true)
        try Data("hello".utf8).write(to: dirA.appendingPathComponent("notes.txt"))
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let session = PersistentSFTPSession()
        session.customSpecBuilder = { _ in
            SSHLaunchSpec(
                executablePath: "/usr/bin/sftp",
                arguments: ["-b", "-", "-D", sftpServerPath],
                environment: [
                    "LANG": "en_US.UTF-8",
                    "LC_CTYPE": "en_US.UTF-8",
                    "LC_TIME": "C"
                ]
            )
        }
        defer { session.closeSynchronously() }

        let dummyConfig = SSHResolvedConfig(
            host: Host(label: "LocalSFTP", hostname: "127.0.0.1", username: "local")
        )

        let rootEntries = try await session.listDirectory(config: dummyConfig, remotePath: tempRoot.path)
        XCTAssertEqual(rootEntries.map(\.name), ["Alpha Dir", "Beta"])
        XCTAssertTrue(rootEntries.allSatisfy(\.isDirectory))

        // Nonexistent directory fails cleanly without killing the persistent worker
        do {
            _ = try await session.listDirectory(config: dummyConfig, remotePath: tempRoot.appendingPathComponent("Missing").path)
            XCTFail("Expected missing directory to throw")
        } catch {
            // Expected error
        }

        // Subsequent request on the same warm worker succeeds immediately
        let dirAEntries = try await session.listDirectory(config: dummyConfig, remotePath: dirA.path)
        XCTAssertEqual(dirAEntries.map(\.name), ["notes.txt"])
        XCTAssertEqual(dirAEntries.first?.isDirectory, false)

        await session.close()
    }

    func testSFTPClientMoveFolderAndRecursiveFolderUploadDownload() async throws {
        let repoRoot = EphemeralSSHDFixture.locateRepoRoot()
        let fixture = try EphemeralSSHDFixture(repoRoot: repoRoot)
        defer { fixture.stop() }

        let sftp = SFTPClient()
        let config = fixture.resolvedConfig()
        let remoteRoot = fixture.env.sftp_root

        let localWorkDir = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("tf-sftp-dir-test-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: localWorkDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: localWorkDir) }

        // Build local source folder with nested folders, empty subfolder, spaces, and Chinese filename
        let srcFolder = localWorkDir.appendingPathComponent("deploy bundle", isDirectory: true)
        let nestedDir = srcFolder.appendingPathComponent("configs/子目录", isDirectory: true)
        let emptySubDir = srcFolder.appendingPathComponent("empty dir", isDirectory: true)
        try FileManager.default.createDirectory(at: nestedDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: emptySubDir, withIntermediateDirectories: true)

        let rootFileData = Data("root-readme-v1\n".utf8)
        let nestedFileData = Data((0..<4096).map { UInt8(($0 * 7) & 0xff) })
        try rootFileData.write(to: srcFolder.appendingPathComponent("README.txt"))
        try nestedFileData.write(to: nestedDir.appendingPathComponent("配置 2026.bin"))

        // 1. Recursive folder upload via SFTPClient.upload
        let remoteUploadedFolder = "\(remoteRoot)/deploy bundle"
        let uploadProgress = ProgressRecorder()
        try await sftp.upload(config: config, localURL: srcFolder, remotePath: remoteUploadedFolder) { p in
            uploadProgress.record(p)
        }
        XCTAssertEqual(uploadProgress.all.last?.fractionCompleted, 1.0)

        let uploadedChildren = try await sftp.listDirectory(config: config, remotePath: remoteUploadedFolder)
        XCTAssertTrue(uploadedChildren.contains { $0.name == "README.txt" && !$0.isDirectory })
        XCTAssertTrue(uploadedChildren.contains { $0.name == "configs" && $0.isDirectory })
        XCTAssertTrue(uploadedChildren.contains { $0.name == "empty dir" && $0.isDirectory })

        // 2. Move folder into another remote folder via rename
        let remoteArchiveDir = "\(remoteRoot)/archive folder"
        try await sftp.makeDirectory(config: config, remotePath: remoteArchiveDir)
        let remoteMovedFolder = "\(remoteArchiveDir)/deploy bundle"
        try await sftp.rename(config: config, oldPath: remoteUploadedFolder, newPath: remoteMovedFolder)

        let rootAfterMove = try await sftp.listDirectory(config: config, remotePath: remoteRoot)
        XCTAssertFalse(rootAfterMove.contains { $0.name == "deploy bundle" })
        let archiveAfterMove = try await sftp.listDirectory(config: config, remotePath: remoteArchiveDir)
        XCTAssertTrue(archiveAfterMove.contains { $0.name == "deploy bundle" && $0.isDirectory })

        // 3. Recursive folder download (including overwriting an existing local directory cleanly)
        let downloadTarget = localWorkDir.appendingPathComponent("downloaded bundle", isDirectory: true)
        try FileManager.default.createDirectory(at: downloadTarget, withIntermediateDirectories: true)
        try Data("stale".utf8).write(to: downloadTarget.appendingPathComponent("stale.txt"))

        let downloadProgress = ProgressRecorder()
        try await sftp.downloadDirectory(config: config, remotePath: remoteMovedFolder, localURL: downloadTarget) { p in
            downloadProgress.record(p)
        }
        XCTAssertEqual(downloadProgress.all.last?.fractionCompleted, 1.0)

        XCTAssertFalse(FileManager.default.fileExists(atPath: downloadTarget.appendingPathComponent("stale.txt").path))
        XCTAssertEqual(try Data(contentsOf: downloadTarget.appendingPathComponent("README.txt")), rootFileData)
        XCTAssertEqual(
            try Data(contentsOf: downloadTarget.appendingPathComponent("configs/子目录/配置 2026.bin")),
            nestedFileData
        )
        var isEmptyDir: ObjCBool = false
        XCTAssertTrue(
            FileManager.default.fileExists(
                atPath: downloadTarget.appendingPathComponent("empty dir").path,
                isDirectory: &isEmptyDir
            ) && isEmptyDir.boolValue
        )
    }
}
