import AppKit
import Darwin
import Foundation
import SwiftUI
import TermFlowCore
import TermFlowEngine
import TermFlowUI

public func runTier2Boundaries(ctx: E2EContext) async -> [TestCaseResult] {
    var results: [TestCaseResult] = []

    // MARK: - F-A Boundaries (5 Tests)

    results.append(await runTestCase("T2-FA-01", group: "F-A", features: ["#1", "#12", "#27"]) {
        let iso = try ctx.makeIsolatedEnv(name: "t2fa01")
        let hZero = Host(label: "ZeroPort", hostname: "127.0.0.1", port: 0, username: "u")
        let hNeg = Host(label: "NegPort", hostname: "127.0.0.1", port: -22, username: "u")
        let hOver = Host(label: "OverPort", hostname: "127.0.0.1", port: 70000, username: "u")

        let idZero = SSHResolvedConfig(host: hZero).endpointIdentity
        let idNeg = SSHResolvedConfig(host: hNeg).endpointIdentity
        try checkEqual(idZero.port, nil, "SFTPEndpointIdentity port=0 must normalize to nil")
        try checkEqual(idNeg.port, nil, "SFTPEndpointIdentity port=-22 must normalize to nil")

        let builder = SSHLaunchBuilder(ephemeralRootDirectory: iso.ephemeralRoot)
        var threwOver = false
        do {
            _ = try builder.buildSSHLaunch(config: SSHResolvedConfig(host: hOver, extraSSHOptions: ["UserKnownHostsFile": iso.knownHostsURL.path]))
        } catch {
            threwOver = true
        }
        try check(threwOver, "port 70000 must be rejected by SSHLaunchBuilder")

        // Also test port=0/negative does not crash SSHLaunchBuilder (either normalizes to 22 or throws cleanly)
        _ = try? builder.buildSSHLaunch(config: SSHResolvedConfig(host: hZero, extraSSHOptions: ["UserKnownHostsFile": iso.knownHostsURL.path]))
        return "port <= 0 normalized to nil & port > 65535 rejected cleanly"
    })

    results.append(await runTestCase("T2-FA-02", group: "F-A", features: ["#12"]) {
        let iso = try ctx.makeIsolatedEnv(name: "t2fa02")
        let builder = SSHLaunchBuilder(ephemeralRootDirectory: iso.ephemeralRoot)

        let badHosts = [
            Host(label: "OptInj", hostname: "-oProxyCommand=id", port: 22, username: "root"),
            Host(label: "CtrlUser", hostname: "127.0.0.1", port: 22, username: "root\n"),
            Host(label: "SpaceHost", hostname: "bastion -p 99", port: 22, username: "ops")
        ]
        for h in badHosts {
            var threw = false
            do {
                _ = try builder.buildSSHLaunch(config: SSHResolvedConfig(host: h, extraSSHOptions: ["UserKnownHostsFile": iso.knownHostsURL.path]))
            } catch {
                threw = true
            }
            try check(threw, "SSHLaunchBuilder must reject dangerous host/username: \(h.label)")
        }

        // Verify extraSSHOptions with leading '-' or null byte rejected
        var threwOpt = false
        do {
            _ = try builder.buildSSHLaunch(config: ctx.makePrimaryResolvedConfig(extraOptions: ["-oProxyCommand": "id"]))
        } catch {
            threwOpt = true
        }
        try check(threwOpt, "Leading '-' in extraSSHOptions key must be rejected")

        // Verify valid launch places '--' before target
        let validSpec = try builder.buildSSHLaunch(config: ctx.makePrimaryResolvedConfig(knownHostsPath: iso.knownHostsURL.path))
        defer { builder.cleanup(validSpec) }
        guard let ddIdx = validSpec.arguments.firstIndex(of: "--") else {
            throw E2EFailure("Expected '--' separator before user@host in SSH arguments")
        }
        try check(ddIdx == validSpec.arguments.count - 2, "'--' must immediately precede user@host target")
        return "option injection, control chars rejected & '--' separator verified"
    })

    results.append(await runTestCase("T2-FA-03", group: "F-A", features: ["#12", "#19"]) {
        let iso = try ctx.makeIsolatedEnv(name: "t2fa03")
        // 1) Wrong private key against real sshd
        let badKey = iso.dataDir.appendingPathComponent("wrong_id_ed25519")
        _ = try await runSubprocess(executable: "/usr/bin/ssh-keygen", arguments: ["-t", "ed25519", "-N", "", "-f", badKey.path, "-q"])

        let builder = SSHLaunchBuilder(ephemeralRootDirectory: iso.ephemeralRoot)
        let badConfig = ctx.makePrimaryResolvedConfig(
            knownHostsPath: iso.knownHostsURL.path,
            privateKeyPath: badKey.path,
            extraOptions: ["BatchMode": "yes", "NumberOfPasswordPrompts": "0"]
        )
        let spec = try builder.buildInteractiveSSHLaunch(config: badConfig, requiresAuthSentinel: true)
        let driver = PTYDriver()
        try driver.start(spec: spec)
        let code = await driver.waitForExit(timeout: 6.0)
        driver.terminate()
        try check(code != nil && code != 0, "Wrong key must exit non-zero, got \(String(describing: code))")
        if let sentinel = spec.authSentinelPath {
            try check(!FileManager.default.fileExists(atPath: sentinel), "Auth sentinel must NOT exist on failed auth")
        }
        builder.cleanup(spec)

        // 2) Wrong password against mock PAM ssh responder + verify AskPass dir cleanup
        let pwHost = ctx.makePrimaryHost(label: "BadPAM", authMethod: .password)
        let pwSpec = try builder.buildInteractiveSSHLaunch(
            config: SSHResolvedConfig(host: pwHost, password: "wrong-password", extraSSHOptions: ["UserKnownHostsFile": iso.knownHostsURL.path]),
            requiresAuthSentinel: true
        )
        let pamDriver = PTYDriver()
        try pamDriver.startCustom(
            executable: "/usr/bin/python3",
            arguments: [ctx.mockRespondersPath.path, "mock-pam-ssh", "--expected-password", "correct-password"],
            environment: pwSpec.environment
        )
        let pamExit = await pamDriver.waitForExit(timeout: 5.0)
        pamDriver.terminate()
        try check(pamExit != nil && pamExit != 0, "Wrong PAM password must fail")
        if let sentinel = pwSpec.authSentinelPath {
            try check(!FileManager.default.fileExists(atPath: sentinel), "PAM sentinel must NOT exist on wrong password")
        }
        builder.cleanup(pwSpec)
        if let cleanupDir = pwSpec.askPassCleanupPath {
            try check(!FileManager.default.fileExists(atPath: cleanupDir), "AskPass temp dir must be cleaned up on failure")
        }
        return "bad key & bad PAM password fail cleanly without sentinel or askpass leak"
    })

    results.append(await runTestCase("T2-FA-04", group: "F-A", features: ["#12", "#19"]) {
        let iso = try ctx.makeIsolatedEnv(name: "t2fa04")
        let deadPort = try findFreeLocalPort()
        let deadHost = Host(label: "DeadPort", hostname: "127.0.0.1", port: deadPort, username: ctx.sshdEnv.user, authMethod: .privateKey)
        let builder = SSHLaunchBuilder(ephemeralRootDirectory: iso.ephemeralRoot)
        let config = SSHResolvedConfig(
            host: deadHost,
            privateKeyPath: ctx.sshdEnv.client_key_path,
            extraSSHOptions: ["UserKnownHostsFile": iso.knownHostsURL.path, "ConnectTimeout": "2"]
        )
        let spec = try builder.buildInteractiveSSHLaunch(config: config, requiresAuthSentinel: true)
        defer { builder.cleanup(spec) }

        let t0 = CFAbsoluteTimeGetCurrent()
        let driver = PTYDriver()
        try driver.start(spec: spec)
        let exitCode = await driver.waitForExit(timeout: 6.0)
        driver.terminate()
        let elapsed = CFAbsoluteTimeGetCurrent() - t0
        try check(exitCode != nil && exitCode != 0, "Unreachable port should exit non-zero promptly")
        try check(elapsed < 5.5, "Connection failure took too long: \(elapsed)s")
        return "unreachable port transitioned out cleanly in \(String(format: "%.2f", elapsed))s"
    })

    results.append(await runTestCase("T2-FA-05", group: "F-A", features: ["#12"]) {
        let iso = try ctx.makeIsolatedEnv(name: "t2fa05")
        let longName = String(repeating: "a", count: 80) + ".example.internal"
        let longUser = String(repeating: "u", count: 50)
        let target = Host(label: "LongV6", hostname: longName, port: 2222, username: longUser, authMethod: .privateKey)
        let jumpV6 = Host(label: "JumpV6", hostname: "::1", port: 2202, username: "bastion", authMethod: .privateKey)

        let builder = SSHLaunchBuilder(ephemeralRootDirectory: iso.ephemeralRoot)
        // Non-isolated jump uses standard -J bastion@[::1]:2202
        let plainJumpSpec = try builder.buildInteractiveSSHLaunch(
            config: SSHResolvedConfig(
                host: target,
                jump: SSHJumpConfig(host: jumpV6),
                privateKeyPath: ctx.sshdEnv.client_key_path,
                extraSSHOptions: ["UserKnownHostsFile": iso.knownHostsURL.path]
            ),
            requiresAuthSentinel: false
        )
        defer { builder.cleanup(plainJumpSpec) }
        guard let jIdx = plainJumpSpec.arguments.firstIndex(of: "-J"), jIdx + 1 < plainJumpSpec.arguments.count else {
            throw E2EFailure("Expected -J jump host argument for non-isolated IPv6 jump")
        }
        try checkEqual(plainJumpSpec.arguments[jIdx + 1], "bastion@[::1]:2202", "IPv6 ProxyJump formatting")

        // Isolated jump (own privateKeyPath) + very long hostname/username still keeps ControlPath <= 88B
        let isolatedSpec = try builder.buildInteractiveSSHLaunch(
            config: SSHResolvedConfig(
                host: target,
                jump: SSHJumpConfig(host: jumpV6, privateKeyPath: ctx.sshdEnv.client_key_path),
                privateKeyPath: ctx.sshdEnv.client_key_path,
                extraSSHOptions: ["UserKnownHostsFile": iso.knownHostsURL.path]
            ),
            requiresAuthSentinel: false
        )
        defer { builder.cleanup(isolatedSpec) }
        try check(
            isolatedSpec.arguments.contains(where: { $0.hasPrefix("ProxyCommand=") }),
            "Expected ProxyCommand= isolation when jump specifies custom privateKeyPath"
        )
        guard let cpArg = isolatedSpec.arguments.first(where: { $0.hasPrefix("ControlPath=") }) else {
            throw E2EFailure("Expected ControlPath= option")
        }
        let cpPath = String(cpArg.dropFirst("ControlPath=".count))
        try check(cpPath.utf8.count <= 88, "ControlPath exceeded 88 bytes: \(cpPath.utf8.count)")
        return "IPv6 jump bracketed + ProxyCommand isolation + ControlPath \(cpPath.utf8.count) bytes (<=88)"
    })

    // MARK: - F-B Boundaries (5 Tests)

    results.append(await runTestCase("T2-FB-01", group: "F-B", features: ["#13", "#19"]) {
        let iso = try ctx.makeIsolatedEnv(name: "t2fb01")
        let builder = SSHLaunchBuilder(ephemeralRootDirectory: iso.ephemeralRoot)
        let spec = try builder.buildInteractiveSSHLaunch(config: ctx.makePrimaryResolvedConfig(knownHostsPath: iso.knownHostsURL.path), requiresAuthSentinel: false)
        defer { builder.cleanup(spec) }

        let driver = PTYDriver()
        try driver.start(spec: spec)
        defer { driver.terminate() }

        driver.write("printf '__BURST_%s__\\n' 'READY'\r")
        _ = try await driver.waitForSubstring("__BURST_READY__", timeout: 6.0)

        let startBytes = driver.byteCount
        driver.write("python3 -c 'import sys; sys.stdout.write((\"B\"*99+\"\\n\")*50000)' && printf '__BURST_%s__\\n' 'END'\r")
        _ = try await driver.waitForSubstring("__BURST_END__", fromOffset: startBytes, timeout: 10.0)
        let receivedBytes = driver.byteCount - startBytes
        try check(receivedBytes >= 4_500_000, "Expected >=4.5MB burst, got \(receivedBytes) bytes")

        let pingOff = driver.byteCount
        driver.write("printf '__POST_BURST_%s__\\n' 'PING'\r")
        _ = try await driver.waitForSubstring("__POST_BURST_PING__", fromOffset: pingOff, timeout: 2.0)
        driver.write("exit\r")
        _ = await driver.waitForExit(timeout: 3.0)
        return "5MB / 50k lines PTY burst drained cleanly (\(receivedBytes) bytes)"
    })

    results.append(await runTestCase("T2-FB-02", group: "F-B", features: ["#8", "#20"]) {
        let tracker = TerminalInputTracker(minQueryLength: 2)
        tracker.updateWorkingDirectory("/")
        let res = tracker.applySubmittedCommand("cd /tmp\necho '你好世界 🚀'\n")
        try check(res.directoryChanged, "Multiline command with cd /tmp must update CWD")
        try checkEqual(tracker.state.currentWorkingDirectory, "/tmp", "CWD after multiline cd")

        let iso = try ctx.makeIsolatedEnv(name: "t2fb02")
        let builder = SSHLaunchBuilder(ephemeralRootDirectory: iso.ephemeralRoot)
        let spec = try builder.buildInteractiveSSHLaunch(config: ctx.makePrimaryResolvedConfig(knownHostsPath: iso.knownHostsURL.path), requiresAuthSentinel: false)
        defer { builder.cleanup(spec) }

        let driver = PTYDriver()
        try driver.start(spec: spec)
        defer { driver.terminate() }
        driver.write("printf '%s\\n' '你好世界 🚀' && printf 'a$b`c\\n'\r")
        _ = try await driver.waitForSubstring("你好世界 🚀", timeout: 6.0)
        _ = try await driver.waitForSubstring("a$b`c", timeout: 4.0)
        driver.write("exit\r")
        _ = await driver.waitForExit(timeout: 3.0)
        return "splitShellSegments + UTF-8 CJK/emoji + quotes verified"
    })

    results.append(await runTestCase("T2-FB-03", group: "F-B", features: ["#10"]) {
        let iso = try ctx.makeIsolatedEnv(name: "t2fb03")
        let store = CommandHistoryStore(dataDirectory: iso.dataDir)
        let rec1 = store.record(rawCommand: "AWS_SECRET_ACCESS_KEY=xyz123 TOKEN=abc curl https://example.com", hostId: nil)
        let rec2 = store.record(rawCommand: "export PASSWORD=secret_val_99", hostId: nil)
        let rec3 = store.record(rawCommand: "git status", hostId: nil)
        store.flushForTesting()

        try check(!rec1 && !rec2, "Sensitive env-var commands must not be recorded")
        try check(rec3, "Normal command must be recorded")
        let content = (try? String(contentsOf: iso.dataDir.appendingPathComponent("command-history.json"), encoding: .utf8)) ?? ""
        try check(!content.contains("xyz123") && !content.contains("secret_val_99"), "Plaintext secret leaked to command-history.json")
        return "sensitive env-var commands excluded from command-history.json"
    })

    results.append(await runTestCase("T2-FB-04", group: "F-B", features: ["#13"]) {
        let driver = PTYDriver()
        try driver.startCustom(executable: "/bin/sh", arguments: ["-c", "trap '' TERM; echo __STUBBORN_READY__; sleep 60"])
        _ = try await driver.waitForSubstring("__STUBBORN_READY__", timeout: 4.0)
        guard let pid = driver.pty.childPID else {
            throw E2EFailure("Expected valid childPID")
        }
        driver.terminate()
        let deadline = Date().addingTimeInterval(3.0)
        while isProcessAlive(pid) && Date() < deadline {
            try await Task.sleep(nanoseconds: 30_000_000)
        }
        try check(!isProcessAlive(pid), "Stubborn SIGTERM-ignoring child PID \(pid) survived terminate()")
        return "SIGTERM->SIGKILL escalation reaped stubborn child PID \(pid)"
    })

    results.append(await runTestCase("T2-FB-05", group: "F-B", features: ["#8"]) {
        let tracker = TerminalInputTracker(minQueryLength: 2)
        // Prompt without trailing space
        tracker.observeTerminalOutput("user@host>")
        try check(tracker.state.hasObservedShellPrompt, "Prompt without trailing space must be observed")

        // Multi-line prompt with RPROMPT & OSC 7 + OSC 133
        let tracker2 = TerminalInputTracker(minQueryLength: 2)
        tracker2.observeTerminalOutput("\u{1b}]7;file://localhost/var/log\u{07}\u{1b}]133;D;0\u{07}╭─user@host /var/log\n╰─$ ")
        try check(tracker2.state.hasObservedShellPrompt, "Multi-line + OSC 7/133 prompt must be observed")
        try checkEqual(tracker2.state.currentWorkingDirectory, "/var/log", "OSC 7 CWD extraction")
        return "no-trailing-space, multi-line & OSC 7/133 prompt detection ok"
    })

    // MARK: - F-C Boundaries (7 Tests)

    results.append(await runTestCase("T2-FC-01", group: "F-C", features: ["#14", "#15", "#25"]) {
        let iso = try ctx.makeIsolatedEnv(name: "t2fc01")
        let emptyDir = URL(fileURLWithPath: ctx.sshdEnv.sftp_root).appendingPathComponent("empty_\(UUID().uuidString.prefix(6))")
        try FileManager.default.createDirectory(at: emptyDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: emptyDir) }

        let session = PersistentSFTPSession(launchBuilder: SSHLaunchBuilder(ephemeralRootDirectory: iso.ephemeralRoot))
        let config = ctx.makePrimaryResolvedConfig(knownHostsPath: iso.knownHostsURL.path)
        let entries = try await session.listDirectory(config: config, remotePath: emptyDir.path)
        await session.close()
        try checkEqual(entries.count, 0, "Empty directory must return []")

        let engine = TerminalCompletionEngine()
        let items = engine.complete(currentLine: "cd ", activeQuery: "cd ", pathContext: TerminalPathContext.extract(from: "cd ", currentDirectory: emptyDir.path), directoryEntries: entries, commandHistory: [], snippets: [], limit: 8, snippetContext: .local)
        try check(items.isEmpty, "Empty directory completions must be empty")
        return "empty remote dir returned [] cleanly"
    })

    results.append(await runTestCase("T2-FC-02", group: "F-C", features: ["#8", "#15"]) {
        let iso = try ctx.makeIsolatedEnv(name: "t2fc02")
        let session = PersistentSFTPSession(launchBuilder: SSHLaunchBuilder(ephemeralRootDirectory: iso.ephemeralRoot))
        let config = ctx.makePrimaryResolvedConfig(knownHostsPath: iso.knownHostsURL.path)
        try await withPersistentSFTPCleanup(session) {
            // Warm session first
            _ = try await session.listDirectory(config: config, remotePath: ctx.sshdEnv.sftp_root)

            var threw = false
            do {
                _ = try await session.listDirectory(config: config, remotePath: "/no/such/path_e2e_999")
            } catch {
                threw = true
            }
            try check(threw, "Non-existent directory must throw sftpError")

            // Subsequent valid request on SAME persistent session must succeed rapidly without teardown crash
            let t0 = CFAbsoluteTimeGetCurrent()
            let okEntries = try await session.listDirectory(config: config, remotePath: ctx.sshdEnv.sftp_root)
            let elapsedMs = (CFAbsoluteTimeGetCurrent() - t0) * 1000.0
            _ = okEntries
            try check(elapsedMs < 1500.0, "Worker should stay warm after benign missing dir, took \(elapsedMs)ms")
        }

        let tracker = TerminalInputTracker()
        tracker.updateWorkingDirectory("/tmp")
        tracker.applySubmittedCommand("cd /no/such/path_e2e_999")
        // Verify prompt recovery resets or keeps valid path string
        tracker.observeTerminalOutput("zsh: cd: no such file or directory: /no/such/path_e2e_999\nuser@host:/tmp$ ")
        try checkEqual(tracker.state.currentWorkingDirectory, "/tmp", "Prompt after failed cd restores /tmp")
        return "missing dir threw sftpError without killing persistent worker"
    })

    results.append(await runTestCase("T2-FC-03", group: "F-C", features: ["#15"]) {
        let iso = try ctx.makeIsolatedEnv(name: "t2fc03")
        let lockedDir = URL(fileURLWithPath: ctx.sshdEnv.sftp_root).appendingPathComponent("locked_\(UUID().uuidString.prefix(6))")
        try FileManager.default.createDirectory(at: lockedDir, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: lockedDir.path)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: lockedDir.path)
            try? FileManager.default.removeItem(at: lockedDir)
        }

        let session = PersistentSFTPSession(launchBuilder: SSHLaunchBuilder(ephemeralRootDirectory: iso.ephemeralRoot))
        let config = ctx.makePrimaryResolvedConfig(knownHostsPath: iso.knownHostsURL.path)
        try await withPersistentSFTPCleanup(session) {
            if geteuid() != 0 {
                var threw = false
                do {
                    _ = try await session.listDirectory(config: config, remotePath: lockedDir.path)
                } catch {
                    threw = true
                }
                try check(threw, "chmod 000 directory should throw permission error for non-root user")
            }
            // Verify worker remains usable afterward
            _ = try await session.listDirectory(config: config, remotePath: ctx.sshdEnv.sftp_root)
        }
        return "chmod 000 permission-denied handled without worker teardown"
    })

    results.append(await runTestCase("T2-FC-04", group: "F-C", features: ["#9", "#14", "#25"]) {
        let iso = try ctx.makeIsolatedEnv(name: "t2fc04")
        let root = URL(fileURLWithPath: ctx.sshdEnv.sftp_root).appendingPathComponent("sym_\(UUID().uuidString.prefix(6))")
        let realSub = root.appendingPathComponent("real_subdir")
        let realFile = root.appendingPathComponent("real_file.txt")
        try FileManager.default.createDirectory(at: realSub, withIntermediateDirectories: true)
        try Data("file".utf8).write(to: realFile)
        try FileManager.default.createSymbolicLink(atPath: root.appendingPathComponent("link_to_dir").path, withDestinationPath: realSub.path)
        try FileManager.default.createSymbolicLink(atPath: root.appendingPathComponent("link_to_file").path, withDestinationPath: realFile.path)
        try FileManager.default.createSymbolicLink(atPath: root.appendingPathComponent("broken_link").path, withDestinationPath: "/nonexistent_target_xyz")
        defer { try? FileManager.default.removeItem(at: root) }

        let sftp = SFTPClient(launchBuilder: SSHLaunchBuilder(ephemeralRootDirectory: iso.ephemeralRoot))
        let config = ctx.makePrimaryResolvedConfig(knownHostsPath: iso.knownHostsURL.path)
        let entries = try await sftp.listDirectory(config: config, remotePath: root.path)

        let dirLink = entries.first(where: { $0.name == "link_to_dir" })
        let fileLink = entries.first(where: { $0.name == "link_to_file" })
        let broken = entries.first(where: { $0.name == "broken_link" })
        try check(dirLink?.isSymlink == true && dirLink?.isDirectory == true, "link_to_dir must be symlink & directory")
        try check(fileLink?.isSymlink == true && fileLink?.isDirectory == false, "link_to_file must be symlink & NOT directory")
        try check(broken?.isSymlink == true, "broken_link must appear without crashing")

        let engine = TerminalCompletionEngine()
        let items = engine.complete(
            currentLine: "cd link_",
            activeQuery: "cd link_",
            pathContext: TerminalPathContext.extract(from: "cd link_", currentDirectory: root.path),
            directoryEntries: entries,
            commandHistory: [],
            snippets: [],
            limit: 8,
            snippetContext: .local
        )
        try check(items.contains(where: { $0.displayText == "link_to_dir/" && $0.isDirectoryItem }), "Dir symlink completion must have trailing '/'")
        try check(!items.contains(where: { $0.displayText == "link_to_file/" }), "File symlink must not be suggested as directory")
        return "dir symlink, file symlink, broken symlink & trailing '/' completion verified"
    })

    results.append(await runTestCase("T2-FC-05", group: "F-C", features: ["#9", "#14"]) {
        let iso = try ctx.makeIsolatedEnv(name: "t2fc05")
        let localDir = try ctx.makeSubdir("t2fc05-local-\(UUID().uuidString.prefix(6))")
        let remoteDir = URL(fileURLWithPath: ctx.sshdEnv.sftp_root).appendingPathComponent("t2fc05_\(UUID().uuidString.prefix(6))")
        try FileManager.default.createDirectory(at: remoteDir.appendingPathComponent("my dir/子目录 01"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: remoteDir) }

        let specialNames = [" leading_space.txt", "quote'name\".txt", "$(whoami).txt", "`id`.txt"]
        let sftp = SFTPClient(launchBuilder: SSHLaunchBuilder(ephemeralRootDirectory: iso.ephemeralRoot))
        let config = ctx.makePrimaryResolvedConfig(knownHostsPath: iso.knownHostsURL.path)

        for name in specialNames {
            let localSrc = localDir.appendingPathComponent(name)
            try Data("payload:\(name)".utf8).write(to: localSrc)
            let remotePath = remoteDir.appendingPathComponent(name).path
            try await sftp.upload(config: config, localURL: localSrc, remotePath: remotePath, progress: nil)
            let dlPath = localDir.appendingPathComponent("dl_\(name)")
            try await sftp.download(config: config, remotePath: remotePath, localURL: dlPath, progress: nil)
            let dlStr = try String(contentsOf: dlPath, encoding: .utf8)
            try checkEqual(dlStr, "payload:\(name)", "Roundtrip content for \(name)")
        }
        let entries = try await sftp.listDirectory(config: config, remotePath: remoteDir.path)
        for name in specialNames {
            try check(entries.contains(where: { $0.name == name }), "Listing missing literal name: \(name)")
        }

        let escapedCmd = TerminalCompletionEngine.escapeShellToken("$(whoami).txt")
        try check(!escapedCmd.contains("$(whoami)") || escapedCmd.hasPrefix("'") || escapedCmd.contains("\\$"), "escapeShellToken must neutralize $(): \(escapedCmd)")
        return "spaces, leading space, quotes, CJK, $(), backticks preserved literally"
    })

    results.append(await runTestCase("T2-FC-06", group: "F-C", features: ["#14"]) {
        let iso = try ctx.makeIsolatedEnv(name: "t2fc06")
        let remoteDir = URL(fileURLWithPath: ctx.sshdEnv.sftp_root).appendingPathComponent("t2fc06_\(UUID().uuidString.prefix(6))")
        try FileManager.default.createDirectory(at: remoteDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: remoteDir) }

        let largeFile = remoteDir.appendingPathComponent("large.bin")
        try Data(repeating: 0x41, count: 1_200_000).write(to: largeFile)
        let binaryFile = remoteDir.appendingPathComponent("nonutf8.bin")
        try Data([0xFF, 0xFE, 0x80, 0x81, 0x00]).write(to: binaryFile)

        let sftp = SFTPClient(launchBuilder: SSHLaunchBuilder(ephemeralRootDirectory: iso.ephemeralRoot))
        let config = ctx.makePrimaryResolvedConfig(knownHostsPath: iso.knownHostsURL.path)

        var threwLarge = false
        do {
            _ = try await sftp.readTextFile(config: config, remotePath: largeFile.path, maxBytes: 512_000)
        } catch let err as TermFlowEngineError {
            if case .fileTooLarge = err { threwLarge = true }
        }
        try check(threwLarge, "readTextFile > maxBytes must throw fileTooLarge")

        var threwBinary = false
        do {
            _ = try await sftp.readTextFile(config: config, remotePath: binaryFile.path, maxBytes: 512_000)
        } catch {
            threwBinary = true
        }
        try check(threwBinary, "Non-UTF8 binary file must fail readTextFile decode guard")

        var threwDir = false
        do {
            _ = try await sftp.readTextFile(config: config, remotePath: remoteDir.path, maxBytes: 512_000)
        } catch {
            threwDir = true
        }
        try check(threwDir, "Directory must be rejected by readTextFile size/dir guard")
        return "maxBytes, non-UTF8 binary, and directory size guards verified"
    })

    results.append(await runTestCase("T2-FC-07", group: "F-C", features: ["#25"]) {
        let (pDot, pRoot, jSub) = await MainActor.run {
            (SFTPController.parentRemotePath(of: "."), SFTPController.parentRemotePath(of: "/"), SFTPController.joinRemotePath(".", "sub"))
        }
        try checkEqual(pDot, "/", "parentRemotePath(.)")
        try checkEqual(pRoot, "/", "parentRemotePath(/)")
        try checkEqual(jSub, "sub", "joinRemotePath(., sub)")

        let iso = try ctx.makeIsolatedEnv(name: "t2fc07")
        let sftp = SFTPClient(launchBuilder: SSHLaunchBuilder(ephemeralRootDirectory: iso.ephemeralRoot))
        let host = ctx.makePrimaryHost()
        let config = ctx.makePrimaryResolvedConfig(host: host, knownHostsPath: iso.knownHostsURL.path)
        let ctrl = await MainActor.run {
            SFTPController(
                sftpService: sftp,
                knownHosts: KnownHostsManager(fileURL: iso.knownHostsURL),
                initialHostId: host.id,
                hostResolver: { $0 == host.id ? host : nil },
                configResolver: { _ in config }
            )
        }
        await MainActor.run {
            ctrl.selectedRemoteId = "stale-id"
            ctrl.connectAndLoadRemote(path: ctx.sshdEnv.sftp_root)
        }
        for _ in 0..<40 {
            let done = await MainActor.run { !ctrl.isRemoteLoading && ctrl.isRemoteConnected }
            if done { break }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        let selectedAfter = await MainActor.run { ctrl.selectedRemoteId }
        try checkEqual(selectedAfter, nil, "selectedRemoteId must clear on directory load")
        await MainActor.run { ctrl.cancelAllTasks() }
        return "parentRemotePath(.)=='/' & selectedRemoteId clear verified"
    })

    // MARK: - F-D Boundaries (6 Tests)

    results.append(await runTestCase("T2-FD-01", group: "F-D", features: ["#7", "#22"]) {
        let tracker = TerminalInputTracker(minQueryLength: 2)
        tracker.observeTerminalOutput("\u{1b}[?1049h")
        tracker.handleUserInputText("pu")
        try check(tracker.state.isAlternateScreen && !tracker.state.shouldShowPopup, "Alt screen 1049h must suppress popup")

        // Same-chunk 1049l followed by 1049h -> last wins (alt screen remains true)
        tracker.observeTerminalOutput("\u{1b}[?1049l\u{1b}[?1049h")
        try check(tracker.state.isAlternateScreen, "Same-chunk 1049l..1049h must leave isAlternateScreen=true")

        // Exit alt screen -> popup capability restored
        tracker.observeTerminalOutput("\u{1b}[?1049luser@host:~$ ")
        tracker.handleUserInputText("pu")
        try check(!tracker.state.isAlternateScreen && tracker.state.shouldShowPopup, "Exiting alt screen must restore popup")
        return "alt-screen 1049h/l suppression & last-wins recovery ok"
    })

    results.append(await runTestCase("T2-FD-02", group: "F-D", features: ["#7", "#22"]) {
        let tracker = TerminalInputTracker(minQueryLength: 2)
        tracker.observeTerminalOutput("Enter passphrase for key '/tmp/k': ")
        tracker.handleUserInputText("pu")
        try check(tracker.state.isPasswordPrompt && !tracker.state.shouldShowPopup, "Passphrase prompt must suppress popup")

        tracker.observeTerminalOutput("Password:")
        tracker.handleUserInputText("pu")
        try check(tracker.state.isPasswordPrompt && !tracker.state.shouldShowPopup, "Bare Password: prompt must suppress popup")

        tracker.observeTerminalOutput("\nuser@host:~$ ")
        tracker.handleUserInputText("pu")
        try check(!tracker.state.isPasswordPrompt && tracker.state.shouldShowPopup, "Normal shell prompt must restore popup")
        return "password & passphrase prompt suppression + recovery ok"
    })

    results.append(await runTestCase("T2-FD-03", group: "F-D", features: ["#7", "#22"]) {
        // Go template untouched
        let goCmd = "docker ps --format '{{.Names}} {{.Ports}}'"
        try checkEqual(SnippetMatcher.extractVariables(from: goCmd).count, 0, "Go template must yield 0 vars")
        try checkEqual(SnippetMatcher.expandVariables(in: goCmd, values: [:]), goCmd, "Go template must remain verbatim")

        // Repeated variable deduplication
        let repVars = SnippetMatcher.extractVariables(from: "echo {{x:def}} {{x}}")
        try checkEqual(repVars.count, 1, "Repeated variable deduplication")
        try checkEqual(repVars[0].defaultValue, "def", "Default preserved across repeat")

        let repVars2 = SnippetMatcher.extractVariables(from: "cp {{file}} {{file:a.txt}}")
        try checkEqual(repVars2.count, 1, "Repeated variable reverse order")
        try checkEqual(repVars2[0].defaultValue, "a.txt", "Default backfilled from later occurrence")

        // Clearing default to "" in TerminalPaneController variable prompt must substitute ""
        let snip = Snippet(label: "Echo", command: "echo {{msg:hello}}")
        let pane = await MainActor.run { TerminalPaneController(title: "T2-FD-03") }
        let sent = LockedArray<String>()
        await MainActor.run {
            pane.sessionStatus = .connected
            pane.sendTextToTerminal = { sent.append($0) }
            pane.triggerExternalSnippet(snip, execute: true, onSnippetUsed: { _ in })
            pane.updateVariablePromptValue(for: "msg", value: "")
            pane.submitVariablePrompt(onSnippetUsed: { _ in })
        }
        try checkEqual(sent.last, "echo \r", "Cleared default must expand to empty string, not revert to 'hello'")
        return "Go templates, repeated var dedup, and cleared default->'' verified"
    })

    results.append(await runTestCase("T2-FD-04", group: "F-D", features: ["#7", "#22"]) {
        let tracker = TerminalInputTracker(minQueryLength: 2)
        tracker.handleUserInputText("中文pu")
        let payload = tracker.buildReplacementPayload(for: "ls -la", execute: true)
        let expectedBackspaces = String(repeating: "\u{7f}", count: 4)
        try checkEqual(payload, expectedBackspaces + "ls -la\r", "Multibyte CJK backspace count must be 4 chars, not UTF-8 bytes")

        tracker.handleNavigationInterrupt()
        try checkEqual(tracker.state.activeQuery, "", "navigationInterrupt must dismiss active query")
        return "CJK char-count backspace (4) & navigationInterrupt verified"
    })

    results.append(await runTestCase("T2-FD-05", group: "F-D", features: ["#7", "#22"]) {
        let snippets = [Snippet(label: "Docker Pull", command: "docker pull python:3.12-slim")]
        let pane = await MainActor.run { TerminalPaneController(title: "T2-FD-05", minQueryLength: 2) }
        var settings = AppSettings()
        settings.inlineSnippetMinChars = 2

        await MainActor.run {
            _ = pane.handleKeyEvent(.printable("p"), snippets: snippets, settings: settings, onSnippetUsed: { _ in })
        }
        let shownAt1 = await MainActor.run { pane.isPopoverVisible }
        try check(!shownAt1, "1 char must NOT trigger popup when minChars=2")

        await MainActor.run {
            _ = pane.handleKeyEvent(.printable("u"), snippets: snippets, settings: settings, onSnippetUsed: { _ in })
        }
        let shownAt2 = await MainActor.run { pane.isPopoverVisible }
        try check(shownAt2, "2 chars must trigger popup")

        let viewFitsNarrow = await MainActor.run { () -> Bool in
            let popover = InlineSnippetPopoverView(overlay: pane.overlayState, enterBehavior: .insertAndRun, palette: AppChromePalette(theme: ThemeCatalog.all[0]), onSelect: { _, _ in })
            let (win, hostView) = hostSwiftUIViewInWindow(popover, width: 360, height: 260)
            let w = hostView.fittingSize.width
            win.close()
            return w <= 360
        }
        try check(viewFitsNarrow, "InlineSnippetPopoverView must fit inside 360pt narrow pane")
        return "minChars 1 vs 2 boundary & 360pt narrow popover fit verified"
    })

    results.append(await runTestCase("T2-FD-06", group: "F-D", features: ["#6", "#26"]) {
        let iso = try ctx.makeIsolatedEnv(name: "t2fd06")
        let sEmpty = Snippet(label: "EmptyCat", command: "ls", category: "   ", subCategory: "  ")
        try checkEqual(Snippet.normalizeCategory(sEmpty.category), "未分组", "Snippet.normalizeCategory fallback")
        try checkEqual(sEmpty.subCategory, nil, "Whitespace subCategory normalizes to nil")

        let vault = await MainActor.run {
            VaultStore(dataDirectory: iso.dataDir, secrets: LocalEncryptedSecretStore(directory: iso.dataDir), seedSampleDataIfEmpty: false)
        }
        await MainActor.run {
            vault.upsertSnippet(sEmpty)
            vault.updateSnippetsCategory(ids: [sEmpty.id], category: "  ")
        }
        let cat = await MainActor.run { vault.snippets.first?.category }
        try checkEqual(cat, "未分组", "VaultStore.updateSnippetsCategory empty fallback")
        return "empty/whitespace category fallback consistency verified"
    })

    // MARK: - F-E Boundaries (5 Tests)

    results.append(await runTestCase("T2-FE-01", group: "F-E", features: ["#16"]) {
        let iso = try ctx.makeIsolatedEnv(name: "t2fe01")
        let (busyFD, busyPort) = try startTCPOccupyingListener()
        defer { Darwin.close(busyFD) }

        let host = ctx.makePrimaryHost()
        let config = ctx.makePrimaryResolvedConfig(host: host, knownHostsPath: iso.knownHostsURL.path)
        let rule = PortForwardRule(label: "BusyPort", hostId: host.id, direction: .local, bindAddress: "127.0.0.1", localPort: busyPort, remoteHost: "127.0.0.1", remotePort: 80)

        let mgr = PortForwardManager(launchBuilder: SSHLaunchBuilder(ephemeralRootDirectory: iso.ephemeralRoot))
        let st = try await mgr.start(rule: rule, config: config)
        guard case .failed(let msg) = st else {
            throw E2EFailure("Expected .failed for occupied local port, got \(st)")
        }
        try check(msg.lowercased().contains("in use") || msg.contains("\(busyPort)"), "Expected port-in-use error, got \(msg)")
        return "occupied local port rejected immediately: \(msg)"
    })

    results.append(await runTestCase("T2-FE-02", group: "F-E", features: ["#16"]) {
        let iso = try ctx.makeIsolatedEnv(name: "t2fe02")
        let host = ctx.makePrimaryHost()
        let config = ctx.makePrimaryResolvedConfig(host: host, knownHostsPath: iso.knownHostsURL.path)
        let mgr = PortForwardManager(launchBuilder: SSHLaunchBuilder(ephemeralRootDirectory: iso.ephemeralRoot))

        let badRules = [
            PortForwardRule(label: "Z1", hostId: host.id, direction: .local, localPort: 0, remotePort: 80),
            PortForwardRule(label: "N1", hostId: host.id, direction: .local, localPort: -1, remotePort: 80),
            PortForwardRule(label: "H1", hostId: host.id, direction: .local, localPort: 65536, remotePort: 80),
            PortForwardRule(label: "R0", hostId: host.id, direction: .local, localPort: 18080, remotePort: 0),
            PortForwardRule(label: "R70k", hostId: host.id, direction: .local, localPort: 18081, remotePort: 70000)
        ]
        for rule in badRules {
            var failedCleanly = false
            do {
                let st = try await mgr.start(rule: rule, config: config)
                if case .failed = st { failedCleanly = true }
            } catch {
                failedCleanly = true
            }
            try check(failedCleanly, "Invalid port rule \(rule.label) must fail cleanly")
        }
        return "invalid port bounds (0, -1, 65536, 70000) rejected cleanly"
    })

    results.append(await runTestCase("T2-FE-03", group: "F-E", features: ["#16"]) {
        let iso = try ctx.makeIsolatedEnv(name: "t2fe03")
        let deadPort = try findFreeLocalPort()
        let fwdPort = try findFreeLocalPort()
        let deadHost = Host(label: "DeadTunnel", hostname: "127.0.0.1", port: deadPort, username: ctx.sshdEnv.user, authMethod: .privateKey)
        let config = SSHResolvedConfig(host: deadHost, privateKeyPath: ctx.sshdEnv.client_key_path, extraSSHOptions: ["UserKnownHostsFile": iso.knownHostsURL.path])
        let rule = PortForwardRule(label: "DeadL", hostId: deadHost.id, direction: .local, localPort: fwdPort, remoteHost: "127.0.0.1", remotePort: 80)

        let mgr = PortForwardManager(launchBuilder: SSHLaunchBuilder(ephemeralRootDirectory: iso.ephemeralRoot))
        let st = try await mgr.start(rule: rule, config: config)
        guard case .failed = st else {
            throw E2EFailure("Expected .failed for unreachable SSH host, got \(st)")
        }
        return "unreachable SSH tunnel transitioned to .failed cleanly"
    })

    results.append(await runTestCase("T2-FE-04", group: "F-E", features: ["#16"]) {
        let iso = try ctx.makeIsolatedEnv(name: "t2fe04")
        let fwdPort = try findFreeLocalPort()
        let httpFixture = try await MockResponderProcess(
            scriptURL: ctx.mockRespondersPath,
            arguments: ["http-echo", "--token", "loglevel-ok"],
            readyFile: iso.dataDir.appendingPathComponent("http_fe04.ready.json")
        )
        defer { httpFixture.stop() }

        let host = ctx.makePrimaryHost()
        let config = ctx.makePrimaryResolvedConfig(host: host, knownHostsPath: iso.knownHostsURL.path, extraOptions: ["LogLevel": "DEBUG3"])
        let rule = PortForwardRule(label: "LogGuard", hostId: host.id, direction: .local, localPort: fwdPort, remoteHost: "127.0.0.1", remotePort: httpFixture.port)

        let mgr = PortForwardManager(launchBuilder: SSHLaunchBuilder(ephemeralRootDirectory: iso.ephemeralRoot))
        try await withPortForwardCleanup(mgr) {
            let st = try await mgr.start(rule: rule, config: config)
            guard case .running(_) = st else {
                throw E2EFailure("LogLevel=DEBUG3 interference broke tunnel startup: \(st)")
            }
        }
        return "PortForwardManager LogLevel guard survived DEBUG3 override"
    })

    results.append(await runTestCase("T2-FE-05", group: "F-E", features: ["#16"]) {
        let iso = try ctx.makeIsolatedEnv(name: "t2fe05")
        let fwdPort = try findFreeLocalPort()
        let remotePort = fwdPort < 65535 ? fwdPort + 1 : fwdPort - 1
        let host = ctx.makePrimaryHost()
        let config = ctx.makePrimaryResolvedConfig(host: host, knownHostsPath: iso.knownHostsURL.path)
        let rule = PortForwardRule(label: "Toggle", hostId: host.id, direction: .local, localPort: fwdPort, remoteHost: "127.0.0.1", remotePort: remotePort)

        let mgr = PortForwardManager(launchBuilder: SSHLaunchBuilder(ephemeralRootDirectory: iso.ephemeralRoot))
        try await withPortForwardCleanup(mgr) {
            for _ in 0..<2 {
                async let startTask = mgr.start(rule: rule, config: config)
                try await Task.sleep(nanoseconds: 30_000_000)
                await mgr.stop(ruleId: rule.id)
                _ = try? await startTask
                await mgr.stop(ruleId: rule.id)
            }
            try checkEqual(await mgr.status(for: rule.id), .stopped, "Final status after rapid toggle")
        }
        return "rapid start/stop tunnel toggle left zero crash & .stopped state"
    })

    // MARK: - F-F Boundaries (5 Tests)

    results.append(await runTestCase("T2-FF-01", group: "F-F", features: ["#16"]) {
        let dir = try ctx.makeSubdir("t2ff01-\(UUID().uuidString.prefix(6))")
        let zeroFile = dir.appendingPathComponent("empty_key")
        let badPEM = dir.appendingPathComponent("bad_key")
        try Data().write(to: zeroFile)
        try Data("-----BEGIN OPENSSH PRIVATE KEY-----\ntruncated\n".utf8).write(to: badPEM)

        let gen = SSHKeyGenerator()
        for path in [dir.appendingPathComponent("nonexistent").path, zeroFile.path, badPEM.path] {
            var threw = false
            do {
                _ = try await gen.inspectPublicKey(at: path)
            } catch {
                threw = true
            }
            try check(threw, "Expected inspectPublicKey error for \(path)")
        }
        return "missing, 0-byte, and truncated PEM keys rejected cleanly"
    })

    results.append(await runTestCase("T2-FF-02", group: "F-F", features: ["#16"]) {
        let dir = try ctx.makeSubdir("t2ff02-\(UUID().uuidString.prefix(6))")
        let keyURL = dir.appendingPathComponent("enc_key")
        _ = try await runSubprocess(executable: "/usr/bin/ssh-keygen", arguments: ["-t", "ed25519", "-N", "pass123", "-f", keyURL.path, "-q"])
        try FileManager.default.removeItem(atPath: keyURL.path + ".pub")

        let gen = SSHKeyGenerator()
        var threw = false
        let t0 = CFAbsoluteTimeGetCurrent()
        do {
            _ = try await gen.inspectPublicKey(at: keyURL.path)
        } catch {
            threw = true
        }
        let elapsed = CFAbsoluteTimeGetCurrent() - t0
        try check(threw && elapsed < 3.0, "Encrypted key without .pub must fail promptly without hanging")
        return "encrypted key inspection rejected cleanly in \(String(format: "%.2f", elapsed))s"
    })

    results.append(await runTestCase("T2-FF-03", group: "F-F", features: ["#5"]) {
        let iso = try ctx.makeIsolatedEnv(name: "t2ff03")
        let khURL = iso.knownHostsURL
        let keyMaterial = "AAAAC3NzaC1lZDI1NTE5AAAAIMockKeyOne111111111111111111111111111111"
        try "[127.0.0.1]:2222,alias.local ssh-ed25519 \(keyMaterial)\n".write(to: khURL, atomically: true, encoding: .utf8)

        let wrappedRows: [(text: String, isWrapped: Bool)] = [
            ("@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@", false),
            ("@    WARNING: REMOTE HOST IDENTIFICATION", false),
            (" HAS CHANGED!     @", true),
            ("Offending ED25519 key in \(khURL.path):1", false),
            ("Host key for [127.0.0.1]:2222 has change", false),
            ("d and you have requested strict checking.", true)
        ]
        let unwrapped = SSHHostKeyMismatchParser.unwrapTerminalRows(wrappedRows)
        guard let mismatch = SSHHostKeyMismatchParser.parse(from: unwrapped, defaultKnownHostsPath: khURL.path) else {
            throw E2EFailure("Failed to parse unwrapped mismatch")
        }
        let khMgr = KnownHostsManager(fileURL: khURL)
        let affected = try khMgr.removeConflictingEntries(for: mismatch)
        try checkEqual(affected, 1, "Affected lines count")
        let after = try String(contentsOf: khURL, encoding: .utf8)
        try check(!after.contains("[127.0.0.1]:2222") && after.contains("alias.local"), "Sibling host alias.local must be preserved on comma-separated line")
        return "soft-wrapped mismatch unwrap + comma-separated prune verified"
    })

    results.append(await runTestCase("T2-FF-04", group: "F-F", features: ["#5"]) {
        let iso = try ctx.makeIsolatedEnv(name: "t2ff04")
        let khURL = iso.knownHostsURL
        let initial = "10.0.0.1 ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIMockKeyOne111111111111111111111111111111\n"
        try initial.write(to: khURL, atomically: true, encoding: .utf8)
        let mgr = KnownHostsManager(fileURL: khURL)
        for badLine in [0, -1, 99] {
            var threw = false
            do {
                try mgr.removeEntry(lineNumber: badLine)
            } catch {
                threw = true
            }
            try check(threw, "Expected error for invalid lineNumber \(badLine)")
        }
        try checkEqual(try String(contentsOf: khURL, encoding: .utf8), initial, "known_hosts corrupted after invalid removeEntry")
        return "invalid line numbers (0, -1, >total) threw cleanly without corruption"
    })

    results.append(await runTestCase("T2-FF-05", group: "F-F", features: ["#4", "#5"]) {
        let sshDir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".ssh", isDirectory: true)
        var beforeHashes: [String: String] = [:]
        if let items = try? FileManager.default.contentsOfDirectory(at: sshDir, includingPropertiesForKeys: nil) {
            for u in items where !u.hasDirectoryPath {
                if let d = try? Data(contentsOf: u) {
                    beforeHashes[u.lastPathComponent] = sha256Hex(of: d)
                }
            }
        }
        // Exercise importer + isolated KnownHostsManager
        let iso = try ctx.makeIsolatedEnv(name: "t2ff05")
        _ = SSHConfigImporter().parse(configText: "Host test\n  HostName 127.0.0.1\n  User ops\n")
        _ = try KnownHostsManager(fileURL: iso.knownHostsURL).loadEntries()

        var afterHashes: [String: String] = [:]
        if let items = try? FileManager.default.contentsOfDirectory(at: sshDir, includingPropertiesForKeys: nil) {
            for u in items where !u.hasDirectoryPath {
                if let d = try? Data(contentsOf: u) {
                    afterHashes[u.lastPathComponent] = sha256Hex(of: d)
                }
            }
        }
        try checkEqual(afterHashes, beforeHashes, "~/.ssh/ files changed during Keychain/KnownHosts/Importer ops")
        return "~/.ssh/ immutability verified across \(beforeHashes.count) files"
    })

    // MARK: - F-G Boundaries (5 Tests)

    results.append(await runTestCase("T2-FG-01", group: "F-G", features: ["#1"]) {
        let iso = try ctx.makeIsolatedEnv(name: "t2fg01")
        let vaultFile = iso.dataDir.appendingPathComponent("vault.json")
        let corruptBytes = Data("{corrupt_json_payload".utf8)
        try corruptBytes.write(to: vaultFile)

        let vault = await MainActor.run {
            VaultStore(dataDirectory: iso.dataDir, secrets: LocalEncryptedSecretStore(directory: iso.dataDir), seedSampleDataIfEmpty: true)
        }
        let locked = await MainActor.run { vault.isCorruptVaultLocked }
        let err = await MainActor.run { vault.lastLoadError }
        try check(locked, "isCorruptVaultLocked must be true for corrupt vault.json")
        try check(!(err?.isEmpty ?? true), "lastLoadError must be populated")
        try checkEqual(try Data(contentsOf: vaultFile), corruptBytes, "Corrupt vault.json must NOT be silently overwritten")
        let backups = try FileManager.default.contentsOfDirectory(atPath: iso.dataDir.path).filter { $0.hasPrefix("vault.corrupt-") }
        try check(!backups.isEmpty, "vault.corrupt-* backup must be created")
        return "corrupt vault locked, backed up, and original preserved"
    })

    results.append(await runTestCase("T2-FG-02", group: "F-G", features: ["#3", "#4"]) {
        let iso = try ctx.makeIsolatedEnv(name: "t2fg02")
        let vault = await MainActor.run {
            VaultStore(dataDirectory: iso.dataDir, secrets: LocalEncryptedSecretStore(directory: iso.dataDir), seedSampleDataIfEmpty: false)
        }
        let keepHost = Host(label: "KeepMe", hostname: "10.1.1.1", username: "u")
        await MainActor.run {
            vault.upsertHost(keepHost)
            try? vault.saveNow()
        }

        for badPayload in ["{}", "[1,2]", "not-json-at-all"] {
            var threw = false
            do {
                _ = try await MainActor.run { try vault.importSnapshotWithReport(Data(badPayload.utf8), merge: false) }
            } catch {
                threw = true
            }
            try check(threw, "Malformed payload \(badPayload) must throw")
        }
        let stillHasHost = await MainActor.run { vault.hosts.contains(where: { $0.id == keepHost.id }) }
        try check(stillHasHost, "Failed import must not wipe existing vault")

        // Also test import-termius-export.py --replace-samples on empty export
        let emptyExport = iso.dataDir.appendingPathComponent("empty_export.json")
        try Data("{\"hosts\":[],\"groups\":[],\"snippets\":[]}".utf8).write(to: emptyExport)
        let res = try await runSubprocess(
            executable: "/usr/bin/python3",
            arguments: [ctx.projectRoot.appendingPathComponent("scripts/import-termius-export.py").path, emptyExport.path, "--vault", iso.dataDir.appendingPathComponent("vault.json").path, "--replace-samples"]
        )
        try check(res.exitCode != 0, "--replace-samples on empty dataset must refuse to modify vault")
        return "malformed JSON & empty --replace-samples rejected without wiping vault"
    })

    results.append(await runTestCase("T2-FG-03", group: "F-G", features: ["#2"]) {
        let iso = try ctx.makeIsolatedEnv(name: "t2fg03")
        let store = LocalEncryptedSecretStore(directory: iso.dataDir)
        try store.saveSecret("my-secret", forKey: "k1")

        // Truncate secrets.enc -> must throw
        let encURL = iso.dataDir.appendingPathComponent("secrets.enc")
        try Data([0x01, 0x02, 0x03]).write(to: encURL)
        let store2 = LocalEncryptedSecretStore(directory: iso.dataDir)
        var threwTrunc = false
        do {
            _ = try store2.loadSecret(forKey: "k1")
        } catch {
            threwTrunc = true
        }
        try check(threwTrunc, "Corrupt secrets.enc must throw error")

        // Delete secrets.key -> must throw when secrets.enc exists (restore valid enc first)
        let iso2 = try ctx.makeIsolatedEnv(name: "t2fg03b")
        let store3 = LocalEncryptedSecretStore(directory: iso2.dataDir)
        try store3.saveSecret("secret2", forKey: "k2")
        try FileManager.default.removeItem(at: iso2.dataDir.appendingPathComponent("secrets.key"))
        let store4 = LocalEncryptedSecretStore(directory: iso2.dataDir)
        var threwMissingKey = false
        do {
            _ = try store4.loadSecret(forKey: "k2")
        } catch {
            threwMissingKey = true
        }
        try check(threwMissingKey, "Missing secrets.key with existing secrets.enc must throw")
        return "corrupt secrets.enc & missing secrets.key threw cleanly"
    })

    results.append(await runTestCase("T2-FG-04", group: "F-G", features: ["#3"]) {
        let iso = try ctx.makeIsolatedEnv(name: "t2fg04")
        let vault = await MainActor.run {
            VaultStore(dataDirectory: iso.dataDir, secrets: LocalEncryptedSecretStore(directory: iso.dataDir), seedSampleDataIfEmpty: false)
        }
        let danglingHost = Host(label: "Dangling", hostname: "10.0.0.2", username: "u", keyId: UUID(), groupId: UUID(), jumpHostId: UUID())
        let orphanRule = PortForwardRule(label: "OrphanRule", hostId: UUID(), direction: .local, localPort: 9000, remotePort: 80)
        let snap = VaultSnapshot(groups: [], hosts: [danglingHost], keys: [], snippets: [], portForwards: [orphanRule], settings: AppSettings())
        let data = try makeVaultJSONEncoder().encode(snap)

        let report = try await MainActor.run { try vault.importSnapshotWithReport(data, merge: false) }
        try check(report.repairedReferencesCount >= 3, "Expected >=3 repairedReferencesCount, got \(report.repairedReferencesCount)")
        try checkEqual(report.removedOrphanRulesCount, 1, "removedOrphanRulesCount")
        let importedHost = await MainActor.run { vault.hosts.first }
        try check(importedHost?.groupId == nil && importedHost?.jumpHostId == nil && importedHost?.keyId == nil, "Dangling FKs must be cleared")
        let rulesCount = await MainActor.run { vault.portForwards.count }
        try checkEqual(rulesCount, 0, "Orphan PortForwardRule must be removed")
        return "dangling FKs repaired & orphan PortForwardRule removed"
    })

    results.append(await runTestCase("T2-FG-05", group: "F-G", features: ["#1"]) {
        let iso = try ctx.makeIsolatedEnv(name: "t2fg05")
        let vault = await MainActor.run {
            VaultStore(dataDirectory: iso.dataDir, secrets: LocalEncryptedSecretStore(directory: iso.dataDir), seedSampleDataIfEmpty: false)
        }
        for i in 0..<20 {
            let h = Host(label: "Rapid-\(i)", hostname: "10.0.0.\(i + 1)", username: "u")
            await MainActor.run {
                vault.upsertHost(h)
                try? vault.saveNow()
            }
        }
        let vaultData = try Data(contentsOf: iso.dataDir.appendingPathComponent("vault.json"))
        let decoded = try makeVaultJSONDecoder().decode(VaultSnapshot.self, from: vaultData)
        try checkEqual(decoded.hosts.count, 20, "All 20 rapid hosts persisted")
        let tmps = try FileManager.default.contentsOfDirectory(atPath: iso.dataDir.path).filter { $0.contains(".tmp") }
        try check(tmps.isEmpty, "Leftover .tmp files found: \(tmps)")
        return "20x rapid atomic saves yielded valid JSON & zero .tmp leftovers"
    })

    // MARK: - F-H Boundaries (5 Tests)

    results.append(await runTestCase("T2-FH-01", group: "F-H", features: ["#11", "#27"]) {
        let fallback = ThemeCatalog.theme(id: "nonexistent-theme-xyz")
        try checkEqual(fallback.id, "termflow-midnight", "Unknown theme must fall back to termflow-midnight")
        var settings = AppSettings()
        settings.fontSize = 100.0
        settings.lineHeight = 5.0
        settings.inlineSnippetMinChars = 99
        let iso = try ctx.makeIsolatedEnv(name: "t2fh01")
        let vault = await MainActor.run {
            VaultStore(dataDirectory: iso.dataDir, secrets: LocalEncryptedSecretStore(directory: iso.dataDir), seedSampleDataIfEmpty: false)
        }
        await MainActor.run {
            vault.settings = settings
            let vm = AppWorkspaceViewModel(vault: vault, services: makeIsolatedServices(ephemeralRoot: iso.ephemeralRoot, knownHostsURL: iso.knownHostsURL))
            let tab = vm.openLocalShell()
            if let pane = vm.paneControllers[tab.activePaneId] {
                let tv = TermFlowSwiftTermView(frame: NSRect(x: 0, y: 0, width: 800, height: 400), controller: pane, workspace: vm)
                tv.applyAppearance(theme: fallback, settings: settings)
                tv.shutdownCleanly()
            }
            vm.shutdownAllSessions()
        }
        return "unknown theme fallback & extreme typography bounds applied cleanly"
    })

    results.append(await runTestCase("T2-FH-02", group: "F-H", features: ["#23", "#27"]) {
        let deepDir = try ctx.makeSubdir("very-long-nested-directory-name-for-920pt-settings-layout-test/\(UUID().uuidString)")
        let ok = await MainActor.run { () -> Bool in
            let vault = VaultStore(dataDirectory: deepDir, secrets: LocalEncryptedSecretStore(directory: deepDir), seedSampleDataIfEmpty: false)
            let vm = AppWorkspaceViewModel(vault: vault, services: makeIsolatedServices(ephemeralRoot: deepDir, knownHostsURL: deepDir.appendingPathComponent("kh")))
            for i in 1...6 {
                _ = vm.openLocalShell(title: "Tab-\(i)")
            }
            vm.destination = .vaults
            vm.selectedVaultSection = .settings
            let (winSet, hostSet) = hostSwiftUIViewInWindow(TermFlowRootView(workspace: vm), width: 920, height: 640)
            hostSet.sizingOptions = [.minSize, .intrinsicContentSize]
            winSet.layoutIfNeeded()
            hostSet.layoutSubtreeIfNeeded()
            let settingsWidthOk = hostSet.fittingSize.width > 0 && hostSet.frame.width <= 920.5
            winSet.close()

            let (winTab, hostTab) = hostSwiftUIViewInWindow(TopTabBarView(workspace: vm, palette: vm.palette), width: 920, height: WindowChromeMetrics.titlebarHeight)
            hostTab.sizingOptions = [.minSize, .intrinsicContentSize]
            winTab.layoutIfNeeded()
            hostTab.layoutSubtreeIfNeeded()
            let tabFitOk = hostTab.fittingSize.width > 0 && hostTab.frame.width <= 920.5
            winTab.close()

            vm.shutdownAllSessions()
            return settingsWidthOk && tabFitOk
        }
        try check(ok, "920x640 SettingsView / 6-tab TopTabBarView overflowed 920pt width")
        return "920pt narrow SettingsView + 6-tab TopTabBarView layout fit verified"
    })

    results.append(await runTestCase("T2-FH-03", group: "F-H", features: ["#24"]) {
        let iso = try ctx.makeIsolatedEnv(name: "t2fh03")
        try await MainActor.run {
            let vault = VaultStore(dataDirectory: iso.dataDir, secrets: LocalEncryptedSecretStore(directory: iso.dataDir), seedSampleDataIfEmpty: false)
            let vm = AppWorkspaceViewModel(vault: vault, services: makeIsolatedServices(ephemeralRoot: iso.ephemeralRoot, knownHostsURL: iso.knownHostsURL))
            let tab = vm.openLocalShell()
            guard let pane = vm.paneControllers[tab.activePaneId] else {
                throw E2EFailure("Pane controller missing")
            }
            let emptyMatches = vm.searchCommandPalette(query: "zzzz_no_match_999")
            try check(emptyMatches.isEmpty, "Expected empty matches for nonsense palette query")

            vm.isCommandPalettePresented = true
            let (win, hosting) = hostSwiftUIViewInWindow(TermFlowRootView(workspace: vm), width: 960, height: 640)
            defer {
                pane.terminateSession(using: vm.services.launchBuilder)
                vm.shutdownAllSessions()
                win.close()
            }
            guard let termView = findSubview(ofType: TermFlowSwiftTermView.self, in: hosting) else {
                throw E2EFailure("TermFlowSwiftTermView not mounted in TermFlowRootView")
            }

            try dispatchKeyEvent(window: win, keyCode: 53, characters: "\u{1b}")
            try check(!vm.isCommandPalettePresented, "Esc must close CommandPaletteView")
            try check(win.firstResponder === termView, "Closing CommandPaletteView via Esc must restore firstResponder to TermFlowSwiftTermView")
        }
        return "empty Command Palette query + real Esc close & terminal focus restoration ok"
    })

    results.append(await runTestCase("T2-FH-04", group: "F-H", features: ["#17"]) {
        let iso = try ctx.makeIsolatedEnv(name: "t2fh04")
        let workDir = try ctx.makeSubdir("t2fh04-upd-\(UUID().uuidString.prefix(6))")
        let appCopy = workDir.appendingPathComponent("TermFlow.app")
        try FileManager.default.copyItem(at: ctx.appBundleURL, to: appCopy)
        // Tamper signature by modifying executable bytes
        let execURL = appCopy.appendingPathComponent("Contents/MacOS/TermFlow")
        if let fh = try? FileHandle(forUpdating: execURL) {
            try fh.seekToEnd()
            try fh.write(contentsOf: Data("TAMPERED".utf8))
            try fh.close()
        }
        let zipURL = workDir.appendingPathComponent("TermFlow-tampered.zip")
        _ = try await runSubprocess(executable: "/usr/bin/ditto", arguments: ["-c", "-k", "--keepParent", appCopy.path, zipURL.path])

        // 1) Downgrade v1.0.0 <= 1.2.0
        let mockDown = try await MockResponderProcess(
            scriptURL: ctx.mockRespondersPath,
            arguments: ["mock-github-releases", "--tag", "v1.0.0", "--zip-path", zipURL.path],
            readyFile: iso.dataDir.appendingPathComponent("gh_down.ready.json")
        )
        let svcDown = AppUpdateService(latestReleaseAPIURL: URL(string: "http://127.0.0.1:\(mockDown.port)/repos/shenxianmq/TermFlow/releases/latest")!, currentVersionString: "1.2.0")
        let relDown = try await svcDown.fetchLatestRelease()
        mockDown.stop()
        try check(!(relDown.version > svcDown.currentVersion), "Downgrade v1.0.0 must not be newer than 1.2.0")

        // 2) Tampered signature on v9.9.9 -> must throw codeSignatureInvalid
        let mockBad = try await MockResponderProcess(
            scriptURL: ctx.mockRespondersPath,
            arguments: ["mock-github-releases", "--tag", "v9.9.9", "--zip-path", zipURL.path],
            readyFile: iso.dataDir.appendingPathComponent("gh_bad.ready.json")
        )
        defer { mockBad.stop() }
        let svcBad = AppUpdateService(latestReleaseAPIURL: URL(string: "http://127.0.0.1:\(mockBad.port)/repos/shenxianmq/TermFlow/releases/latest")!, currentVersionString: "1.2.0")
        let relBad = try await svcBad.fetchLatestRelease()
        var rejectedSig = false
        do {
            _ = try await svcBad.downloadAndPrepareUpdate(from: relBad, progress: nil)
        } catch let err as AppUpdateError {
            if case .codeSignatureInvalid = err {
                rejectedSig = true
            }
        }
        try check(rejectedSig, "Tampered codesign archive must throw AppUpdateError.codeSignatureInvalid")
        return "downgrade check & tampered codesign rejection verified"
    })

    results.append(await runTestCase("T2-FH-05", group: "F-H", features: ["#1"]) {
        let base = try ctx.makeSubdir("t2fh05-\(UUID().uuidString.prefix(6))")
        let nestedDir = base.appendingPathComponent("a/b/c", isDirectory: true)
        let vault1 = await MainActor.run {
            VaultStore(dataDirectory: nestedDir, secrets: LocalEncryptedSecretStore(directory: nestedDir), seedSampleDataIfEmpty: false)
        }
        await MainActor.run {
            vault1.upsertHost(Host(label: "NestedHost", hostname: "10.0.0.1", username: "u"))
            try? vault1.saveNow()
        }
        try check(FileManager.default.fileExists(atPath: nestedDir.appendingPathComponent("vault.json").path), "Nested missing TERMFLOW_DATA_DIR must be created automatically")

        // Unwritable file path acting as dataDirectory -> fails gracefully without crashing
        let blockingFile = base.appendingPathComponent("not-a-directory")
        try Data("block".utf8).write(to: blockingFile)
        let vault2 = await MainActor.run {
            VaultStore(dataDirectory: blockingFile, secrets: LocalEncryptedSecretStore(directory: blockingFile), seedSampleDataIfEmpty: false)
        }
        var saveThrew = false
        do {
            try await MainActor.run { try vault2.saveNow() }
        } catch {
            saveThrew = true
        }
        try check(saveThrew, "Saving to unwritable/file dataDirectory must throw gracefully without crash")
        return "nested dir auto-create & unwritable path graceful error ok"
    })

    return results
}
