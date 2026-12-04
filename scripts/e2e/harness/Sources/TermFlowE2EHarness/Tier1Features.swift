import AppKit
import Darwin
import Foundation
import SwiftUI
import TermFlowCore
import TermFlowEngine
import TermFlowUI

public func runTier1Features(ctx: E2EContext) async -> [TestCaseResult] {
    var results: [TestCaseResult] = []

    // MARK: - F-A: Entering a Server (6 Tests)

    results.append(await runTestCase("T1-FA-01", group: "F-A", features: ["#12", "#19"]) {
        let iso = try ctx.makeIsolatedEnv(name: "t1fa01")
        let secrets = LocalEncryptedSecretStore(directory: iso.dataDir)
        let vault = await MainActor.run {
            VaultStore(dataDirectory: iso.dataDir, secrets: secrets, seedSampleDataIfEmpty: false)
        }
        let keyEntry = SSHKeyEntry(label: "ephemeral-key", privateKeyPath: ctx.sshdEnv.client_key_path, publicKeyContent: "", keyType: "ed25519", fingerprint: "")
        let host = ctx.makePrimaryHost(label: "T1-FA-01-Host", authMethod: .privateKey, keyId: keyEntry.id)
        await MainActor.run {
            vault.upsertKey(keyEntry)
            vault.upsertHost(host)
            try? vault.saveNow()
        }

        let builder = SSHLaunchBuilder(ephemeralRootDirectory: iso.ephemeralRoot)
        let config = ctx.makePrimaryResolvedConfig(host: host, knownHostsPath: iso.knownHostsURL.path)
        let spec = try builder.buildInteractiveSSHLaunch(config: config, requiresAuthSentinel: true)
        defer { builder.cleanup(spec) }

        let argStr = spec.arguments.joined(separator: " ")
        try check(!argStr.contains("secret") && !argStr.contains("password="), "SSH arguments must not contain secrets")
        guard let sentinelPath = spec.authSentinelPath else {
            throw E2EFailure("Expected authSentinelPath when requiresAuthSentinel=true")
        }

        let driver = PTYDriver()
        try driver.start(spec: spec)
        defer { driver.terminate() }

        let deadline = Date().addingTimeInterval(6.0)
        while !FileManager.default.fileExists(atPath: sentinelPath) && Date() < deadline {
            try await Task.sleep(nanoseconds: 25_000_000)
        }
        try check(FileManager.default.fileExists(atPath: sentinelPath), "Auth sentinel file was not created upon SSH connect")

        driver.write("echo __T1_FA_01_OK__\r")
        _ = try await driver.waitForSubstring("__T1_FA_01_OK__", timeout: 6.0)
        driver.write("exit\r")
        _ = await driver.waitForExit(timeout: 3.0)

        await MainActor.run {
            vault.markHostConnected(id: host.id)
            try? vault.saveNow()
        }
        let reloaded = await MainActor.run {
            VaultStore(dataDirectory: iso.dataDir, secrets: LocalEncryptedSecretStore(directory: iso.dataDir), seedSampleDataIfEmpty: false)
        }
        let persistedHost = await MainActor.run { reloaded.hosts.first(where: { $0.id == host.id }) }
        try check(persistedHost?.lastConnectedAt != nil, "host.lastConnectedAt must persist in vault.json")
        return "sentinel verified, PTY echo ok, lastConnectedAt persisted"
    })

    results.append(await runTestCase("T1-FA-02", group: "F-A", features: ["#12", "#19"]) {
        let iso = try ctx.makeIsolatedEnv(name: "t1fa02")
        let keyDir = try ctx.makeSubdir("keys-t1fa02-\(UUID().uuidString.prefix(6))")
        let passphrase = "tf-pass-42"
        let keyGen = SSHKeyGenerator()
        let keyEntry = try await keyGen.generateKeyPair(label: "pass_ed25519", type: "ed25519", destinationDirectory: keyDir, passphrase: passphrase)
        try authorizeKeyOnSSHD(keyEntry.publicKeyContent, sshdEnv: ctx.sshdEnv)

        let secrets = LocalEncryptedSecretStore(directory: iso.dataDir)
        let secretKey = "key-pass-\(keyEntry.id.uuidString)"
        try secrets.saveSecret(passphrase, forKey: secretKey)
        let loadedPass = try secrets.loadSecret(forKey: secretKey)
        try checkEqual(loadedPass, passphrase, "LocalEncryptedSecretStore roundtrip")

        let builder = SSHLaunchBuilder(ephemeralRootDirectory: iso.ephemeralRoot)
        let host = ctx.makePrimaryHost(label: "T1-FA-02-PassKey", authMethod: .privateKey, keyId: keyEntry.id)
        let config = ctx.makePrimaryResolvedConfig(
            host: host,
            knownHostsPath: iso.knownHostsURL.path,
            passphrase: loadedPass,
            privateKeyPath: keyEntry.privateKeyPath
        )
        let spec = try builder.buildInteractiveSSHLaunch(config: config, requiresAuthSentinel: true)
        try check(!spec.arguments.joined(separator: " ").contains(passphrase), "Passphrase leaked in SSHLaunchSpec.arguments")
        guard let askPassPath = spec.environment["SSH_ASKPASS"] else {
            throw E2EFailure("Missing SSH_ASKPASS in launch environment")
        }
        let attrs = try FileManager.default.attributesOfItem(atPath: askPassPath)
        let perms = (attrs[.posixPermissions] as? NSNumber)?.intValue ?? 0
        try checkEqual(perms, 0o700, "askpass.sh permissions must be 0700")

        let driver = PTYDriver()
        try driver.start(spec: spec)
        let argvClean = try await checkSecretAbsentInProcessArgv(passphrase)
        try check(argvClean, "Passphrase appeared in process argv")

        if let sentinel = spec.authSentinelPath {
            let deadline = Date().addingTimeInterval(6.0)
            while !FileManager.default.fileExists(atPath: sentinel) && Date() < deadline {
                try await Task.sleep(nanoseconds: 25_000_000)
            }
            try check(FileManager.default.fileExists(atPath: sentinel), "Passphrase auth sentinel missing")
        }

        driver.write("echo __T1_FA_02_OK__\r")
        _ = try await driver.waitForSubstring("__T1_FA_02_OK__", timeout: 6.0)
        driver.write("exit\r")
        _ = await driver.waitForExit(timeout: 3.0)
        driver.terminate()

        builder.cleanup(spec)
        if let cleanupDir = spec.askPassCleanupPath {
            try check(!FileManager.default.fileExists(atPath: cleanupDir), "AskPass temp dir not cleaned up")
        }
        return "passphrase key auth + 0700 askpass + cleanup verified"
    })

    results.append(await runTestCase("T1-FA-03", group: "F-A", features: ["#12", "#19"]) {
        let iso = try ctx.makeIsolatedEnv(name: "t1fa03")
        let password = "pam-secret-99"
        let secrets = LocalEncryptedSecretStore(directory: iso.dataDir)
        try secrets.saveSecret(password, forKey: "host-pw-t1fa03")

        let builder = SSHLaunchBuilder(ephemeralRootDirectory: iso.ephemeralRoot)
        let host = ctx.makePrimaryHost(label: "T1-FA-03-PAM", authMethod: .password, passwordSecretId: "host-pw-t1fa03")
        let config = SSHResolvedConfig(
            host: host,
            password: try secrets.loadSecret(forKey: "host-pw-t1fa03"),
            extraSSHOptions: ["UserKnownHostsFile": iso.knownHostsURL.path]
        )
        let bareSpec = try builder.buildInteractiveSSHLaunch(config: config, requiresAuthSentinel: true)
        defer { builder.cleanup(bareSpec) }
        try check(!bareSpec.arguments.joined(separator: " ").contains(password), "Password must never appear in SSH arguments")
        guard let bareAskPass = bareSpec.environment["SSH_ASKPASS"] else {
            throw E2EFailure("SSH_ASKPASS missing for password auth")
        }

        // Verify askpass directly responds to bare "Password:" (PAM keyboard-interactive) and standard prompt (separate one-shot specs)
        let bareOut = try await runSubprocess(executable: bareAskPass, arguments: ["Password:"])
        try checkEqual(bareOut.stdout.trimmingCharacters(in: .newlines), password, "askpass bare Password: prompt")

        let stdSpec = try builder.buildInteractiveSSHLaunch(config: config, requiresAuthSentinel: true)
        defer { builder.cleanup(stdSpec) }
        guard let stdAskPass = stdSpec.environment["SSH_ASKPASS"] else {
            throw E2EFailure("SSH_ASKPASS missing for standard prompt spec")
        }
        let stdOut = try await runSubprocess(executable: stdAskPass, arguments: ["\(host.username)@\(host.hostname)'s password:"])
        try checkEqual(stdOut.stdout.trimmingCharacters(in: .newlines), password, "askpass standard prompt")

        // Drive mock PAM ssh inside PTYSessionController with fresh one-shot spec.environment
        let ptySpec = try builder.buildInteractiveSSHLaunch(config: config, requiresAuthSentinel: true)
        defer { builder.cleanup(ptySpec) }
        var env = ptySpec.environment
        if let sentinel = ptySpec.authSentinelPath {
            env["MOCK_PAM_SENTINEL"] = sentinel
        }
        let driver = PTYDriver()
        try driver.startCustom(
            executable: "/usr/bin/python3",
            arguments: [ctx.mockRespondersPath.path, "mock-pam-ssh", "--expected-password", password, "--prompt-text", "Password:"],
            environment: env
        )
        defer { driver.terminate() }

        _ = try await driver.waitForSubstring("mock-pam@127.0.0.1:~$", timeout: 5.0)
        if let sentinel = ptySpec.authSentinelPath {
            try check(FileManager.default.fileExists(atPath: sentinel), "Mock PAM sentinel should exist")
        }
        let argvClean = try await checkSecretAbsentInProcessArgv(password)
        try check(argvClean, "Password found in ps argv")
        driver.write("hello_pam\r")
        _ = try await driver.waitForSubstring("pam-exec:hello_pam", timeout: 4.0)
        driver.write("exit\r")
        _ = await driver.waitForExit(timeout: 3.0)
        return "bare Password: PAM askpass + PTY + zero argv leak verified"
    })

    results.append(await runTestCase("T1-FA-04", group: "F-A", features: ["#12", "#4"]) {
        guard let bastionEnv = ctx.bastionEnv else {
            throw E2EFailure("Dual sshd bastion env not provided")
        }
        let iso = try ctx.makeIsolatedEnv(name: "t1fa04")
        let bastion = try ctx.makeBastionHost(label: "Bastion-T1FA04")
        let target = ctx.makePrimaryHost(label: "Target-T1FA04", jumpHostId: bastion.id)

        let builder = SSHLaunchBuilder(ephemeralRootDirectory: iso.ephemeralRoot)
        let config = SSHResolvedConfig(
            host: target,
            jump: SSHJumpConfig(host: bastion, privateKeyPath: bastionEnv.client_key_path),
            privateKeyPath: ctx.sshdEnv.client_key_path,
            extraSSHOptions: ["UserKnownHostsFile": iso.knownHostsURL.path]
        )
        let spec = try builder.buildInteractiveSSHLaunch(config: config, requiresAuthSentinel: false)
        defer { builder.cleanup(spec) }

        let hasJump = spec.arguments.contains("-J") || spec.arguments.contains(where: { $0.hasPrefix("ProxyCommand=") })
        try check(hasJump, "Expected -J or isolated ProxyCommand= for ProxyJump in SSH arguments")
        if let cpArg = spec.arguments.first(where: { $0.hasPrefix("ControlPath=") }) {
            let cpPath = String(cpArg.dropFirst("ControlPath=".count))
            try check(cpPath.utf8.count <= 88, "ControlPath exceeds 88 bytes: \(cpPath.utf8.count)")
        } else {
            throw E2EFailure("Expected ControlPath= with ControlMaster=auto when requiresAuthSentinel=false")
        }

        let driver = PTYDriver()
        try driver.start(spec: spec)
        defer { driver.terminate() }

        driver.write("printf '__PROXY_JUMP_%s__:%s\\n' 'OK' \"$(uname -s)\"\r")
        _ = try await driver.waitForSubstring("__PROXY_JUMP_OK__:Darwin", timeout: 8.0)
        driver.write("exit\r")
        _ = await driver.waitForExit(timeout: 3.0)
        return "2-hop ProxyJump over dual ephemeral sshd + ControlPath<=88B ok"
    })

    results.append(await runTestCase("T1-FA-05", group: "F-A", features: ["#19"]) {
        let iso = try ctx.makeIsolatedEnv(name: "t1fa05")
        let keyEntry = SSHKeyEntry(label: "t1fa05-key", privateKeyPath: ctx.sshdEnv.client_key_path)
        let host = ctx.makePrimaryHost(label: "StartupHost", keyId: keyEntry.id, startupSnippet: "cd /tmp && pwd")
        try await { @MainActor () async throws in
            let vault = VaultStore(dataDirectory: iso.dataDir, secrets: LocalEncryptedSecretStore(directory: iso.dataDir), seedSampleDataIfEmpty: false)
            vault.upsertKey(keyEntry)
            vault.upsertHost(host)
            let vm = AppWorkspaceViewModel(vault: vault, services: makeIsolatedServices(ephemeralRoot: iso.ephemeralRoot, knownHostsURL: iso.knownHostsURL))
            let tab = vm.connectToHost(host)
            let pane = vm.paneControllers[tab.activePaneId]!
            let (win, hosting) = hostSwiftUIViewInWindow(TermFlowRootView(workspace: vm), width: 960, height: 640)
            defer {
                pane.terminateSession(using: vm.services.launchBuilder)
                vm.shutdownAllSessions()
                win.close()
            }

            guard let termView = findSubview(ofType: TermFlowSwiftTermView.self, in: hosting) else {
                throw E2EFailure("TermFlowSwiftTermView must be mounted in TermFlowRootView")
            }

            var observedTmpOutput = false
            let deadline = Date().addingTimeInterval(6.0)
            while Date() < deadline {
                if pane.sessionStatus == .connected,
                   let snap = termView.terminalContentSnapshot(region: .history(maximumScrollbackRows: 30), buffer: .active),
                   snap.rows.map(\.text).joined(separator: "\n").contains("/tmp") {
                    observedTmpOutput = true
                    break
                }
                try await Task.sleep(nanoseconds: 25_000_000)
            }
            try check(observedTmpOutput, "startupSnippet 'cd /tmp && pwd' did not execute/render /tmp in TermFlowSwiftTermView")
            try await Task.sleep(nanoseconds: 60_000_000)
            try checkEqual(pane.tracker.state.currentWorkingDirectory, "/tmp", "CWD tracker after startupSnippet")
        }()
        return "startupSnippet executed via TermFlowSwiftTermView & CWD=/tmp"
    })

    results.append(await runTestCase("T1-FA-06", group: "F-A", features: ["#1", "#19", "#27"]) {
        let iso = try ctx.makeIsolatedEnv(name: "t1fa06")
        let secrets = LocalEncryptedSecretStore(directory: iso.dataDir)
        let vault = await MainActor.run {
            VaultStore(dataDirectory: iso.dataDir, secrets: secrets, seedSampleDataIfEmpty: false)
        }
        var host = ctx.makePrimaryHost(label: "InitialLabel", themeId: "termflow-midnight", keepAliveSeconds: 15)
        await MainActor.run {
            vault.upsertHost(host)
            try? vault.saveNow()
        }
        let vm = await MainActor.run {
            AppWorkspaceViewModel(vault: vault, services: makeIsolatedServices(ephemeralRoot: iso.ephemeralRoot, knownHostsURL: iso.knownHostsURL))
        }
        _ = await MainActor.run { vm.connectToHost(host) }

        // Mutate host while session is open
        host.label = "UpdatedLabel"
        host.keepAliveSeconds = 60
        host.themeId = "dracula"
        await MainActor.run {
            vault.upsertHost(host)
            try? vault.saveNow()
        }

        let resolved = await MainActor.run { vm.resolveSSHConfig(for: host) }
        try checkEqual(resolved.host.label, "UpdatedLabel", "Live config box label")
        try checkEqual(resolved.host.keepAliveSeconds, 60, "Live config box keepAliveSeconds")
        try checkEqual(resolved.host.themeId, "dracula", "Live config box themeId")

        // Verify VaultsShellView(.hosts) / HostsView & HostEditorSheet layout + validation in dark & light palettes
        let darkPal = AppChromePalette(theme: ThemeCatalog.theme(id: "termflow-midnight"))
        let lightPal = AppChromePalette(theme: ThemeCatalog.theme(id: "clean-light"))
        try await MainActor.run {
            vm.destination = .vaults
            vm.selectedVaultSection = .hosts
            for (palName, pal) in [("dark", darkPal), ("light", lightPal)] {
                try assertHostedViewFits(VaultsShellView(workspace: vm, palette: pal), width: 920, height: 640, label: "HostsView-\(palName)-920")
                try assertHostedViewFits(VaultsShellView(workspace: vm, palette: pal), width: 1280, height: 820, label: "HostsView-\(palName)-1280")
                try assertHostedViewFits(HostEditorSheet(host: nil, workspace: vm, palette: pal), width: 580, height: 640, label: "HostEditorNew-\(palName)")
                try assertHostedViewFits(HostEditorSheet(host: host, workspace: vm, palette: pal), width: 580, height: 640, label: "HostEditorEdit-\(palName)")
            }
            let emptyVault = VaultStore(dataDirectory: iso.dataDir.appendingPathComponent("empty-hosts"), secrets: secrets, seedSampleDataIfEmpty: false)
            let emptyVM = AppWorkspaceViewModel(vault: emptyVault, services: makeIsolatedServices(ephemeralRoot: iso.ephemeralRoot, knownHostsURL: iso.knownHostsURL))
            emptyVM.selectedVaultSection = .hosts
            try assertHostedViewFits(VaultsShellView(workspace: emptyVM, palette: darkPal), width: 920, height: 640, label: "HostsView-empty-920")
            emptyVM.shutdownAllSessions()

            var emptyHostThrew = false
            do {
                _ = try HostEditorSheet.buildSavedHost(existingHost: nil, label: "X", hostname: "   ", portText: "22", username: "ops", authMethod: .sshAgent, keyId: nil, passwordInput: "", groupId: nil, jumpHostId: nil, tagsText: "", startupSnippet: "", themeId: "", keepAliveText: "30", compression: false, isFavorite: false, notes: "", secrets: secrets)
            } catch HostEditorError.emptyHostname {
                emptyHostThrew = true
            }
            try check(emptyHostThrew, "HostEditorSheet.buildSavedHost must reject empty hostname")

            var missingPwThrew = false
            do {
                _ = try HostEditorSheet.buildSavedHost(existingHost: nil, label: "X", hostname: "10.0.0.1", portText: "22", username: "ops", authMethod: .password, keyId: nil, passwordInput: "", groupId: nil, jumpHostId: nil, tagsText: "", startupSnippet: "", themeId: "", keepAliveText: "30", compression: false, isFavorite: false, notes: "", secrets: secrets)
            } catch HostEditorError.missingPassword {
                missingPwThrew = true
            }
            try check(missingPwThrew, "HostEditorSheet.buildSavedHost must reject missing password")

            let built = try HostEditorSheet.buildSavedHost(existingHost: nil, label: "Validated", hostname: "10.0.0.2", portText: "2222", username: "ops", authMethod: .sshAgent, keyId: nil, passwordInput: "", groupId: nil, jumpHostId: nil, tagsText: "prod, api", startupSnippet: "", themeId: "", keepAliveText: "-5", compression: true, isFavorite: true, notes: "ok", secrets: secrets)
            try check(built.port == 2222 && built.keepAliveSeconds == 0 && built.tags == ["prod", "api"], "HostEditorSheet.buildSavedHost field validation failed")
            vm.shutdownAllSessions()
        }
        return "Vault edit live sync + HostsView & HostEditorSheet layout/validation verified"
    })

    // MARK: - F-B: Typing Commands in a Server (6 Tests)

    results.append(await runTestCase("T1-FB-01", group: "F-B", features: ["#13", "#19"]) {
        let iso = try ctx.makeIsolatedEnv(name: "t1fb01")
        let builder = SSHLaunchBuilder(ephemeralRootDirectory: iso.ephemeralRoot)
        let config = ctx.makePrimaryResolvedConfig(knownHostsPath: iso.knownHostsURL.path)
        let spec = try builder.buildInteractiveSSHLaunch(config: config, requiresAuthSentinel: false)
        defer { builder.cleanup(spec) }

        let driver = PTYDriver()
        try driver.start(spec: spec)
        defer { driver.terminate() }

        let cmds: [(String, String)] = [
            ("pwd && echo __C1_DONE__", "__C1_DONE__"),
            ("echo alpha && echo __C2_DONE__", "alpha"),
            ("uname -s && echo __C3_DONE__", "Darwin"),
            ("printf '123\\n' && echo __C4_DONE__", "123"),
            ("date +%Y && echo __C5_DONE__", "__C5_DONE__"),
            ("echo __SIX_OK__", "__SIX_OK__"),
            ("echo __SEVEN_OK__", "__SEVEN_OK__"),
            ("echo __EIGHT_OK__", "__EIGHT_OK__"),
            ("echo __NINE_OK__", "__NINE_OK__"),
            ("echo __TEN_OK__", "__TEN_OK__")
        ]
        for (cmd, expected) in cmds {
            let offset = driver.byteCount
            driver.write(cmd + "\r")
            _ = try await driver.waitForSubstring(expected, fromOffset: offset, timeout: 6.0)
        }
        driver.write("exit\r")
        _ = await driver.waitForExit(timeout: 3.0)
        return "10 sequential SSH PTY commands executed cleanly with exact output"
    })

    results.append(await runTestCase("T1-FB-02", group: "F-B", features: ["#8", "#13", "#20"]) {
        let iso = try ctx.makeIsolatedEnv(name: "t1fb02")
        let builder = SSHLaunchBuilder(ephemeralRootDirectory: iso.ephemeralRoot)
        let config = ctx.makePrimaryResolvedConfig(knownHostsPath: iso.knownHostsURL.path)
        let spec = try builder.buildInteractiveSSHLaunch(config: config, requiresAuthSentinel: false)
        defer { builder.cleanup(spec) }

        let driver = PTYDriver()
        try driver.start(spec: spec)
        defer { driver.terminate() }

        driver.write("echo __READY_FB02__\r")
        _ = try await driver.waitForSubstring("__READY_FB02__", timeout: 6.0)

        let offset = driver.byteCount
        driver.write("tr '[:lower:]' '[:upper:]'\r")
        try await Task.sleep(nanoseconds: 150_000_000)
        driver.write("hello termflow\r")
        _ = try await driver.waitForSubstring("HELLO TERMFLOW", fromOffset: offset, timeout: 5.0)
        // Send Ctrl+D (\x04) to close interactive stdin
        driver.write("\u{04}")
        let afterOff = driver.byteCount
        driver.write("echo __AFTER_EOF__\r")
        _ = try await driver.waitForSubstring("__AFTER_EOF__", fromOffset: afterOff, timeout: 5.0)
        driver.write("exit\r")
        _ = await driver.waitForExit(timeout: 3.0)
        return "interactive subcommand + Ctrl+D EOF return to shell verified"
    })

    results.append(await runTestCase("T1-FB-03", group: "F-B", features: ["#20"]) {
        let iso = try ctx.makeIsolatedEnv(name: "t1fb03")
        // Verify IME NSTextInputClient state & Ctrl+C interruption on real PTY
        let trackerCheck = await MainActor.run { () -> Bool in
            let vault = VaultStore(dataDirectory: iso.dataDir, secrets: LocalEncryptedSecretStore(directory: iso.dataDir), seedSampleDataIfEmpty: false)
            let vm = AppWorkspaceViewModel(vault: vault, services: makeIsolatedServices(ephemeralRoot: iso.ephemeralRoot, knownHostsURL: iso.knownHostsURL))
            let tab = vm.openLocalShell(title: "IME-Test")
            guard let pane = vm.paneControllers[tab.activePaneId] else { return false }
            let termView = TermFlowSwiftTermView(frame: NSRect(x: 0, y: 0, width: 800, height: 500), controller: pane, workspace: vm)
            let (win, _) = hostSwiftUIViewInWindow(EmptyView(), width: 800, height: 500)
            win.contentView = termView
            win.makeFirstResponder(termView)
            termView.setMarkedText("zhongwen", selectedRange: NSRange(location: 8, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
            let markedDuring = termView.hasMarkedText()
            termView.insertText("中文目录", replacementRange: NSRange(location: NSNotFound, length: 0))
            let markedAfter = termView.hasMarkedText()
            termView.shutdownCleanly()
            win.close()
            vm.shutdownAllSessions()
            return markedDuring && !markedAfter
        }
        try check(trackerCheck, "TermFlowSwiftTermView IME setMarkedText/hasMarkedText/insertText cycle failed")

        // Verify Ctrl+C interrupts sleep 10 immediately on real SSH PTY
        let builder = SSHLaunchBuilder(ephemeralRootDirectory: iso.ephemeralRoot)
        let config = ctx.makePrimaryResolvedConfig(knownHostsPath: iso.knownHostsURL.path)
        let spec = try builder.buildInteractiveSSHLaunch(config: config, requiresAuthSentinel: false)
        defer { builder.cleanup(spec) }

        let driver = PTYDriver()
        try driver.start(spec: spec)
        defer { driver.terminate() }

        driver.write("echo __READY_FB03__\r")
        _ = try await driver.waitForSubstring("__READY_FB03__", timeout: 6.0)
        driver.write("sleep 10\r")
        try await Task.sleep(nanoseconds: 150_000_000)
        let t0 = CFAbsoluteTimeGetCurrent()
        driver.write("\u{03}") // Ctrl+C
        let off = driver.byteCount
        driver.write("echo __INTERRUPTED_OK__\r")
        _ = try await driver.waitForSubstring("__INTERRUPTED_OK__", fromOffset: off, timeout: 3.0)
        let elapsed = CFAbsoluteTimeGetCurrent() - t0
        try check(elapsed < 2.0, "Ctrl+C took too long to interrupt sleep 10: \(elapsed)s")
        driver.write("exit\r")
        _ = await driver.waitForExit(timeout: 3.0)
        return "IME composition cycle + immediate Ctrl+C interrupt (\(String(format: "%.2f", elapsed))s) ok"
    })

    results.append(await runTestCase("T1-FB-04", group: "F-B", features: ["#20"]) {
        let iso = try ctx.makeIsolatedEnv(name: "t1fb04")
        try await MainActor.run {
            let vault = VaultStore(dataDirectory: iso.dataDir, secrets: LocalEncryptedSecretStore(directory: iso.dataDir), seedSampleDataIfEmpty: false)
            let vm = AppWorkspaceViewModel(vault: vault, services: makeIsolatedServices(ephemeralRoot: iso.ephemeralRoot, knownHostsURL: iso.knownHostsURL))
            let tab = vm.openLocalShell(title: "Search-Test")
            guard let pane = vm.paneControllers[tab.activePaneId] else {
                throw E2EFailure("Pane controller missing")
            }
            let (win, hosting) = hostSwiftUIViewInWindow(TerminalWorkspaceView(tab: tab, workspace: vm, palette: vm.palette, isTabVisible: true), width: 920, height: 640)
            defer {
                pane.terminateSession(using: vm.services.launchBuilder)
                vm.shutdownAllSessions()
                win.close()
            }
            guard let termView = findSubview(ofType: TermFlowSwiftTermView.self, in: hosting) else {
                throw E2EFailure("TermFlowSwiftTermView not mounted inside TerminalWorkspaceView")
            }

            pumpMainRunLoop(seconds: 0.1)
            termView.feed(text: "ERROR_TOKEN_991\r\n")
            pumpMainRunLoop(seconds: 0.05)

            vm.toggleFindInActiveTerminal()
            pumpMainRunLoop(seconds: 0.08)
            try check(pane.isSearchBarVisible, "toggleFindInActiveTerminal must open TerminalSearchBarView")

            // Verify TerminalSearchBarView fits at both 920pt and narrow 480pt split-pane widths
            hosting.sizingOptions = [.minSize, .intrinsicContentSize]
            win.layoutIfNeeded()
            hosting.layoutSubtreeIfNeeded()
            try check(hosting.fittingSize.width > 0 && hosting.frame.width <= 920.5, "TerminalWorkspaceView+SearchBar overflowed 920pt: frame=\(hosting.frame.width)")
            win.setContentSize(NSSize(width: 480, height: 400))
            hosting.frame = NSRect(x: 0, y: 0, width: 480, height: 400)
            win.layoutIfNeeded()
            hosting.layoutSubtreeIfNeeded()
            pumpMainRunLoop(seconds: 0.05)
            try check(hosting.fittingSize.width > 0 && hosting.frame.width <= 480.5, "TerminalSearchBarView overflowed 480pt split pane: frame=\(hosting.frame.width)")

            pane.searchQuery = "ERROR_TOKEN_991"
            pane.findNext()
            try check(pane.searchMatchFound == true, "SwiftTerm findNext must match fed ERROR_TOKEN_991")
            pane.searchQuery = "NO_SUCH_TOKEN_XYZ_999"
            pane.findPrevious()
            try check(pane.searchMatchFound == false, "SwiftTerm findPrevious must report false for missing token")
            pane.searchQuery = "ERROR_TOKEN_991"
            pane.findNext()
            try check(pane.searchMatchFound == true, "SwiftTerm findNext restore match failed")

            try dispatchKeyEvent(window: win, keyCode: 53, characters: "\u{1b}")
            try check(!pane.isSearchBarVisible, "Esc must close TerminalSearchBarView")
            try check(win.firstResponder === termView, "Esc closing TerminalSearchBarView must restore focus to TermFlowSwiftTermView")
        }
        return "real SwiftTerm search bar open/next/prev/480pt-fit/Esc-close + focus restore verified"
    })

    results.append(await runTestCase("T1-FB-05", group: "F-B", features: ["#10"]) {
        let iso = try ctx.makeIsolatedEnv(name: "t1fb05")
        let hostA = UUID()
        let hostB = UUID()
        let store1 = CommandHistoryStore(dataDirectory: iso.dataDir)
        store1.record(rawCommand: "systemctl status nginx", hostId: hostA)
        store1.record(rawCommand: "journalctl -u nginx", hostId: hostA)
        store1.record(rawCommand: "docker ps", hostId: hostB)
        store1.flushForTesting()

        let historyFile = iso.dataDir.appendingPathComponent("command-history.json")
        try check(FileManager.default.fileExists(atPath: historyFile.path), "command-history.json not created")

        let store2 = CommandHistoryStore(dataDirectory: iso.dataDir)
        let cmdsA = store2.commands(for: hostA)
        let cmdsB = store2.commands(for: hostB)
        try checkEqual(cmdsA, ["journalctl -u nginx", "systemctl status nginx"], "Host A MRU order")
        try checkEqual(cmdsB, ["docker ps"], "Host B isolated history")
        try check(!cmdsB.contains("systemctl status nginx"), "Host A command leaked into Host B")
        return "per-host MRU command-history.json persistence & isolation verified"
    })

    results.append(await runTestCase("T1-FB-06", group: "F-B", features: ["#13", "#19"]) {
        let iso = try ctx.makeIsolatedEnv(name: "t1fb06")
        let builder = SSHLaunchBuilder(ephemeralRootDirectory: iso.ephemeralRoot)
        let config = ctx.makePrimaryResolvedConfig(knownHostsPath: iso.knownHostsURL.path)
        let spec = try builder.buildInteractiveSSHLaunch(config: config, requiresAuthSentinel: false)
        defer { builder.cleanup(spec) }

        let driver = PTYDriver()
        try driver.start(spec: spec, cols: 120, rows: 40)
        defer { driver.terminate() }

        driver.write("echo __READY_FB06__\r")
        _ = try await driver.waitForSubstring("__READY_FB06__", timeout: 6.0)

        let off1 = driver.byteCount
        driver.write("printf 'SIZE:%s:%s\\n' \"$(tput cols)\" \"$(tput lines)\"\r")
        _ = try await driver.waitForSubstring("SIZE:120:40", fromOffset: off1, timeout: 5.0)

        driver.resize(cols: 80, rows: 24)
        try await Task.sleep(nanoseconds: 150_000_000)
        let off2 = driver.byteCount
        driver.write("printf 'SIZE:%s:%s\\n' \"$(tput cols)\" \"$(tput lines)\"\r")
        _ = try await driver.waitForSubstring("SIZE:80:24", fromOffset: off2, timeout: 5.0)
        driver.write("exit\r")
        _ = await driver.waitForExit(timeout: 3.0)
        return "TIOCSWINSZ resize 120x40 -> 80x24 reflected via tput"
    })

    // MARK: - F-C: Subdirectory Appearance & State Sync (7 Tests)

    results.append(await runTestCase("T1-FC-01", group: "F-C", features: ["#14", "#15", "#25"]) {
        let iso = try ctx.makeIsolatedEnv(name: "t1fc01")
        let root = URL(fileURLWithPath: ctx.sshdEnv.sftp_root).appendingPathComponent("t1fc01_\(UUID().uuidString.prefix(6))")
        try FileManager.default.createDirectory(at: root.appendingPathComponent("alpha"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("beta/nested"), withIntermediateDirectories: true)
        let fileURL = root.appendingPathComponent("file.txt")
        try Data("hello sftp".utf8).write(to: fileURL)
        defer { try? FileManager.default.removeItem(at: root) }

        let session = PersistentSFTPSession(launchBuilder: SSHLaunchBuilder(ephemeralRootDirectory: iso.ephemeralRoot))
        let config = ctx.makePrimaryResolvedConfig(knownHostsPath: iso.knownHostsURL.path)
        let entries = try await session.listDirectory(config: config, remotePath: root.path)
        await session.close()

        let alpha = entries.first(where: { $0.name == "alpha" })
        let beta = entries.first(where: { $0.name == "beta" })
        let file = entries.first(where: { $0.name == "file.txt" })
        try check(alpha?.isDirectory == true, "alpha must be directory")
        try check(beta?.isDirectory == true, "beta must be directory")
        try check(file?.isDirectory == false && file?.size == 10, "file.txt size mismatch")
        try check(file?.modifiedDate != nil && !(file?.permissions.isEmpty ?? true), "file metadata missing")
        return "PersistentSFTPSession listed alpha, beta, file.txt accurately"
    })

    results.append(await runTestCase("T1-FC-02", group: "F-C", features: ["#8", "#9", "#21"]) {
        let iso = try ctx.makeIsolatedEnv(name: "t1fc02")
        let base = URL(fileURLWithPath: ctx.sshdEnv.sftp_root).appendingPathComponent("t1fc02_\(UUID().uuidString.prefix(6))")
        let deepDir = base.appendingPathComponent("subA/deepB")
        try FileManager.default.createDirectory(at: deepDir.appendingPathComponent("leafDir"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }

        let tracker = TerminalInputTracker(minQueryLength: 2)
        tracker.updateWorkingDirectory("~")
        tracker.applySubmittedCommand("cd \(base.path)/subA")
        try checkEqual(tracker.state.currentWorkingDirectory, "\(base.path)/subA", "after cd subA")
        tracker.applySubmittedCommand("cd deepB")
        try checkEqual(tracker.state.currentWorkingDirectory, "\(base.path)/subA/deepB", "after cd deepB")
        tracker.applySubmittedCommand("cd ..")
        try checkEqual(tracker.state.currentWorkingDirectory, "\(base.path)/subA", "after cd ..")
        tracker.applySubmittedCommand("pushd \(base.path)/subA/deepB")
        try checkEqual(tracker.state.currentWorkingDirectory, "\(base.path)/subA/deepB", "after pushd")
        tracker.applySubmittedCommand("popd")
        try checkEqual(tracker.state.currentWorkingDirectory, "\(base.path)/subA", "after popd")

        // Verify completion engine surfaces child directory deepB/ when in subA
        let sftp = PersistentSFTPSession(launchBuilder: SSHLaunchBuilder(ephemeralRootDirectory: iso.ephemeralRoot))
        let entries = try await sftp.listDirectory(config: ctx.makePrimaryResolvedConfig(knownHostsPath: iso.knownHostsURL.path), remotePath: "\(base.path)/subA")
        await sftp.close()

        let engine = TerminalCompletionEngine()
        let pathCtx = TerminalPathContext.extract(from: "cd de", currentDirectory: tracker.state.currentWorkingDirectory)
        try check(pathCtx != nil, "Expected TerminalPathContext for 'cd de'")
        let completions = engine.complete(
            currentLine: "cd de",
            activeQuery: "cd de",
            pathContext: pathCtx,
            directoryEntries: entries,
            commandHistory: [],
            snippets: [],
            limit: 8,
            snippetContext: .local
        )
        let hasDeepB = completions.contains { item in
            if case .directory(_, let repl, _) = item.kind {
                return item.displayText == "deepB" && repl == "deepB/"
            }
            return false
        }
        try check(hasDeepB, "Completion must suggest deepB with replacement 'deepB/'")
        return "cd / .. / pushd / popd CWD tracking + child dir completion ok"
    })

    results.append(await runTestCase("T1-FC-03", group: "F-C", features: ["#8", "#9", "#21"]) {
        // Test canonical ~/... normalization & Tab replacement
        let resTilde = TerminalInputTracker.resolvePath("~/projects", relativeTo: "/")
        let resVar = TerminalInputTracker.resolvePath("$HOME/projects", relativeTo: "/")
        try checkEqual(resTilde, "~/projects", "resolvePath(~/projects)")
        try checkEqual(resVar, "~/projects", "resolvePath($HOME/projects)")
        try checkEqual(TerminalDirectoryCompletionCache.sftpPath(from: "~/projects"), "projects", "sftpPath(~/projects)")

        let apiEntry = SFTPEntry(name: "api", fullPath: "~/projects/api", isDirectory: true, isSymlink: false, size: 0, permissions: "drwxr-xr-x", modifiedDate: nil)
        let pane = await MainActor.run { () -> TerminalPaneController in
            let p = TerminalPaneController(title: "T1-FC-03", minQueryLength: 2)
            p.tracker.updateWorkingDirectory("~/projects")
            p.directoryCache.seedEntries([apiEntry], for: "~/projects")
            return p
        }
        let sentPayloads = LockedArray<String>()
        await MainActor.run {
            pane.sendTextToTerminal = { sentPayloads.append($0) }
            for ch in "cd ap" {
                _ = pane.handleKeyEvent(.printable(String(ch)), snippets: [], settings: AppSettings(), onSnippetUsed: { _ in })
            }
        }
        let hasApiDir = await MainActor.run {
            pane.completions.contains { item in
                if case .directory(_, let repl, _) = item.kind {
                    return item.displayText == "api" && repl == "api/"
                }
                return false
            }
        }
        try check(hasApiDir, "Directory completion must include 'api' with replacement 'api/'")
        let consumedTab = await MainActor.run {
            pane.handleKeyEvent(.tab, snippets: [], settings: AppSettings(), onSnippetUsed: { _ in })
        }
        try check(consumedTab, "Tab must be consumed by inline completion popover")
        let lastSent = sentPayloads.last ?? ""
        try check(lastSent.contains("api/") && !lastSent.hasSuffix("\r") && !lastSent.hasSuffix("\n"), "Tab must insert api/ without newline, got \(lastSent.debugDescription)")
        return "~/projects & $HOME unification + api/ Tab completion verified"
    })

    results.append(await runTestCase("T1-FC-04", group: "F-C", features: ["#14", "#15", "#21", "#25"]) {
        let iso = try ctx.makeIsolatedEnv(name: "t1fc04")
        let root = URL(fileURLWithPath: ctx.sshdEnv.sftp_root).appendingPathComponent("t1fc04_\(UUID().uuidString.prefix(6))")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let config = ctx.makePrimaryResolvedConfig(knownHostsPath: iso.knownHostsURL.path)
        let persistent = PersistentSFTPSession(launchBuilder: SSHLaunchBuilder(ephemeralRootDirectory: iso.ephemeralRoot))

        let pane = await MainActor.run { () -> TerminalPaneController in
            let p = TerminalPaneController(title: "T1-FC-04", host: config.host, resolvedConfig: config, minQueryLength: 2)
            p.sessionStatus = .connected
            p.tracker.updateWorkingDirectory(root.path)
            p.directoryEntriesFetcher = { dir in
                let sftpDir = TerminalDirectoryCompletionCache.sftpPath(from: dir)
                return try await persistent.listDirectory(config: config, remotePath: sftpDir)
            }
            return p
        }

        // Seed cache before mkdir
        let beforeEntries = try await persistent.listDirectory(config: config, remotePath: root.path)
        await MainActor.run { pane.directoryCache.seedEntries(beforeEntries, for: root.path) }

        // 1) Terminal mkdir over real SSH + tracker invalidation
        let builder = SSHLaunchBuilder(ephemeralRootDirectory: iso.ephemeralRoot)
        let spec = try builder.buildInteractiveSSHLaunch(config: config, requiresAuthSentinel: false)
        defer { builder.cleanup(spec) }
        let driver = PTYDriver()
        try driver.start(spec: spec)
        defer { driver.terminate() }
        driver.write("mkdir -p \"\(root.path)/new_service/logs\" && printf '__MKDIR_%s__\\n' 'DONE'\r")
        _ = try await driver.waitForSubstring("__MKDIR_DONE__", timeout: 6.0)
        driver.write("exit\r")
        _ = await driver.waitForExit(timeout: 3.0)

        await MainActor.run {
            pane.tracker.handleUserInputText("mkdir -p new_service/logs")
            _ = pane.handleKeyEvent(.returnKey, snippets: [], settings: AppSettings(), onSnippetUsed: { _ in })
            for ch in "cd new_" {
                _ = pane.handleKeyEvent(.printable(String(ch)), snippets: [], settings: AppSettings(), onSnippetUsed: { _ in })
            }
        }
        // Wait for async cache refresh
        var foundNewService = false
        for _ in 0..<40 {
            let hasIt = await MainActor.run {
                pane.completions.contains { item in
                    if case .directory(_, let repl, _) = item.kind {
                        return item.displayText == "new_service" && repl == "new_service/"
                    }
                    return false
                }
            }
            if hasIt { foundNewService = true; break }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        try check(foundNewService, "Terminal completion cache did not surface new_service/ after mkdir")

        // 2) SFTPController makeDirectory -> AppWorkspaceViewModel automatic terminal cache invalidation
        let keyEntry = SSHKeyEntry(label: "t1fc04-key", privateKeyPath: ctx.sshdEnv.client_key_path)
        let host = ctx.makePrimaryHost(label: "T1FC04-Host", keyId: keyEntry.id)
        let (vm, uiPane) = await MainActor.run { () -> (AppWorkspaceViewModel, TerminalPaneController) in
            let vault = VaultStore(dataDirectory: iso.dataDir, secrets: LocalEncryptedSecretStore(directory: iso.dataDir), seedSampleDataIfEmpty: false)
            vault.upsertKey(keyEntry)
            vault.upsertHost(host)
            let vm = AppWorkspaceViewModel(vault: vault, services: makeIsolatedServices(ephemeralRoot: iso.ephemeralRoot, knownHostsURL: iso.knownHostsURL))
            let tab = vm.connectToHost(host)
            let uiPane = vm.paneControllers[tab.activePaneId]!
            uiPane.tracker.updateWorkingDirectory(root.path)
            uiPane.directoryCache.seedEntries(beforeEntries, for: root.path)
            vm.sftpController.selectHost(host.id)
            vm.sftpController.connectAndLoadRemote(path: root.path)
            return (vm, uiPane)
        }
        defer {
            Task { @MainActor in
                uiPane.terminateSession(using: vm.services.launchBuilder)
                vm.sftpController.cancelAllTasks()
                vm.shutdownAllSessions()
            }
        }
        for _ in 0..<60 {
            let loaded = await MainActor.run { !vm.sftpController.isRemoteLoading && vm.sftpController.isRemoteConnected }
            if loaded { break }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        await MainActor.run {
            vm.sftpController.presentNewFolder(isRemote: true)
            vm.sftpController.newFolderName = "ui_subdir"
            vm.sftpController.submitNewFolder()
        }
        var foundUiSubdirInSFTP = false
        for _ in 0..<60 {
            let ok = await MainActor.run {
                vm.sftpController.remoteEntries.contains(where: { $0.entry.name == "ui_subdir" && $0.entry.isDirectory })
            }
            if ok { foundUiSubdirInSFTP = true; break }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        try check(foundUiSubdirInSFTP, "SFTPController did not create/list ui_subdir")
        let cacheCleared = await MainActor.run { uiPane.directoryCache.cachedEntries(for: root.path) == nil }
        try check(cacheCleared, "SFTPController mutation must automatically invalidate AppWorkspaceViewModel terminal directoryCache")

        await persistent.close()
        return "bidirectional terminal mkdir <-> SFTPController automatic cache invalidation verified"
    })

    results.append(await runTestCase("T1-FC-05", group: "F-C", features: ["#14", "#25"]) {
        let iso = try ctx.makeIsolatedEnv(name: "t1fc05")
        let localDir = try ctx.makeSubdir("t1fc05-local-\(UUID().uuidString.prefix(6))")
        let remoteDir = URL(fileURLWithPath: ctx.sshdEnv.sftp_root).appendingPathComponent("t1fc05_\(UUID().uuidString.prefix(6))")
        try FileManager.default.createDirectory(at: remoteDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: remoteDir) }

        let srcFile = localDir.appendingPathComponent("sample.conf")
        let initialText = (0..<120).map { "line_\($0)=value_\($0)" }.joined(separator: "\n") + "\n"
        try Data(initialText.utf8).write(to: srcFile)

        let sftp = SFTPClient(launchBuilder: SSHLaunchBuilder(ephemeralRootDirectory: iso.ephemeralRoot))
        let config = ctx.makePrimaryResolvedConfig(knownHostsPath: iso.knownHostsURL.path)
        let remoteSample = remoteDir.appendingPathComponent("sample.conf").path
        let remoteRenamed = remoteDir.appendingPathComponent("app.conf").path

        final class ProgressTracker: @unchecked Sendable {
            let lock = NSLock()
            var values: [Double] = []
            func append(_ v: Double) { lock.lock(); values.append(v); lock.unlock() }
        }
        let upProg = ProgressTracker()
        try await sftp.upload(config: config, localURL: srcFile, remotePath: remoteSample) { p in
            upProg.append(p.fractionCompleted)
        }
        try check(upProg.values.first == 0.0 && upProg.values.last == 1.0, "Upload progress must report 0.0..1.0")

        try await sftp.rename(config: config, oldPath: remoteSample, newPath: remoteRenamed)
        try await sftp.chmod(config: config, remotePath: remoteRenamed, octalPermissions: "640")

        let readBack = try await sftp.readTextFile(config: config, remotePath: remoteRenamed, maxBytes: 512_000)
        try checkEqual(readBack, initialText, "readTextFile content")

        let editedText = readBack + "edited_by_e2e=true\n"
        try await sftp.writeTextFile(config: config, remotePath: remoteRenamed, content: editedText)

        let dlFile = localDir.appendingPathComponent("downloaded_app.conf")
        try await sftp.download(config: config, remotePath: remoteRenamed, localURL: dlFile, progress: nil)
        let dlText = try String(contentsOf: dlFile, encoding: .utf8)
        try checkEqual(dlText, editedText, "Downloaded file byte-for-byte parity")

        let entries = try await sftp.listDirectory(config: config, remotePath: remoteDir.path)
        let appEntry = entries.first(where: { $0.name == "app.conf" })
        try check(appEntry?.permissions.hasPrefix("-rw-r-----") == true, "chmod 640 permissions mismatch: \(appEntry?.permissions ?? "nil")")

        let leftoverParts = try FileManager.default.contentsOfDirectory(atPath: localDir.path).filter { $0.hasSuffix(".part") }
        try check(leftoverParts.isEmpty, "Found leftover .part files: \(leftoverParts)")
        return "upload, progress, rename, chmod 640, inline edit, atomic download verified"
    })

    results.append(await runTestCase("T1-FC-06", group: "F-C", features: ["#15", "#25"]) {
        let dir = try ctx.makeSubdir("t1fc06-local-\(UUID().uuidString.prefix(6))")
        let sub = dir.appendingPathComponent("sub_folder")
        try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
        try Data("abc".utf8).write(to: dir.appendingPathComponent("root.txt"))
        try Data("xyz".utf8).write(to: sub.appendingPathComponent("nested.txt"))

        let browser = LocalFileBrowser()
        let rootEntries = try browser.listDirectory(at: dir)
        try check(rootEntries.contains(where: { $0.name == "sub_folder" && $0.isDirectory }), "Local sub_folder missing")
        try check(rootEntries.contains(where: { $0.name == "root.txt" && !$0.isDirectory && $0.size == 3 }), "Local root.txt missing")

        let subEntries = try browser.listDirectory(at: sub)
        try check(subEntries.contains(where: { $0.name == "nested.txt" && $0.size == 3 }), "Local nested.txt missing")
        let parent = sub.deletingLastPathComponent()
        try checkEqual(parent.standardizedFileURL, dir.standardizedFileURL, "Parent navigation mismatch")
        return "LocalFileBrowser dir/file listing & parent navigation ok"
    })

    results.append(await runTestCase("T1-FC-07", group: "F-C", features: ["#25"]) {
        let iso = try ctx.makeIsolatedEnv(name: "t1fc07")
        let vault = await MainActor.run {
            VaultStore(dataDirectory: iso.dataDir, secrets: LocalEncryptedSecretStore(directory: iso.dataDir), seedSampleDataIfEmpty: false)
        }
        let host = ctx.makePrimaryHost(label: "JumpSFTP-Host")
        await MainActor.run { vault.upsertHost(host) }
        let vm = await MainActor.run {
            AppWorkspaceViewModel(vault: vault, services: makeIsolatedServices(ephemeralRoot: iso.ephemeralRoot, knownHostsURL: iso.knownHostsURL))
        }
        await MainActor.run {
            _ = vm.connectToHost(host)
            vm.openSFTP(for: host)
        }
        let ok = await MainActor.run {
            vm.destination == .sftp && vm.selectedSFTPHostId == host.id && vm.sftpController.selectedHostId == host.id
        }
        try check(ok, "openSFTP(for:) did not switch destination or preselect host")
        let (pNested, pTop) = await MainActor.run {
            (SFTPController.parentRemotePath(of: "/var/log/nginx"), SFTPController.parentRemotePath(of: "/var"))
        }
        try checkEqual(pNested, "/var/log", "parentRemotePath nested")
        try checkEqual(pTop, "/", "parentRemotePath top-level")
        let darkPal = AppChromePalette(theme: ThemeCatalog.theme(id: "termflow-midnight"))
        let lightPal = AppChromePalette(theme: ThemeCatalog.theme(id: "clean-light"))
        try await MainActor.run {
            for (palName, pal) in [("dark", darkPal), ("light", lightPal)] {
                try assertHostedViewFits(SFTPWorkspaceView(workspace: vm, palette: pal), width: 920, height: 640, label: "SFTPWorkspaceView-\(palName)-920")
                try assertHostedViewFits(SFTPWorkspaceView(workspace: vm, palette: pal), width: 1280, height: 820, label: "SFTPWorkspaceView-\(palName)-1280")
            }
            vm.shutdownAllSessions()
        }
        return "Jump-to-SFTP destination, parentRemotePath & SFTPWorkspaceView 920/1280 layout ok"
    })

    // MARK: - F-D: Snippets & Inline Autocomplete (7 Tests)

    results.append(await runTestCase("T1-FD-01", group: "F-D", features: ["#6", "#26"]) {
        let iso = try ctx.makeIsolatedEnv(name: "t1fd01")
        let vault = await MainActor.run {
            VaultStore(dataDirectory: iso.dataDir, secrets: LocalEncryptedSecretStore(directory: iso.dataDir), seedSampleDataIfEmpty: false)
        }
        let s = Snippet(label: "Compose Up", command: "docker compose up -d", category: "Docker", subCategory: "Compose")
        await MainActor.run {
            vault.upsertSnippet(s)
            vault.renameSnippetSubCategory(inCategory: "Docker", from: "Compose", to: "Stacks")
        }
        let renamedSub = await MainActor.run { vault.snippets.first(where: { $0.id == s.id })?.subCategory }
        try checkEqual(renamedSub, "Stacks", "Renamed subfolder")

        await MainActor.run {
            vault.dissolveSnippetSubCategory(inCategory: "Docker", name: "Stacks")
            try? vault.saveNow()
        }
        let reloaded = await MainActor.run {
            VaultStore(dataDirectory: iso.dataDir, secrets: LocalEncryptedSecretStore(directory: iso.dataDir), seedSampleDataIfEmpty: false)
        }
        let dissolved = await MainActor.run { reloaded.snippets.first(where: { $0.id == s.id }) }
        try check(dissolved?.category == "Docker" && dissolved?.subCategory == nil, "Dissolving subfolder must move snippet back to parent category")

        await MainActor.run {
            reloaded.deleteSnippet(id: s.id)
            try? reloaded.saveNow()
        }
        let countAfterDelete = await MainActor.run { reloaded.snippets.count }
        try checkEqual(countAfterDelete, 0, "Snippet delete persisted")
        return "Snippet CRUD, 1-level subfolder rename & dissolve persisted"
    })

    results.append(await runTestCase("T1-FD-02", group: "F-D", features: ["#6", "#26"]) {
        let iso = try ctx.makeIsolatedEnv(name: "t1fd02")
        let g1 = UUID(), g2 = UUID(), h1 = UUID(), h2 = UUID()
        let globalScope = SnippetScope.all
        let groupScope = SnippetScope.selected(groupIds: [g1], includeLocal: false)
        let hostScope = SnippetScope.selected(hostIds: [h1], includeLocal: false)
        let localOnlyScope = SnippetScope.dedicated(to: .local)

        let ctxLocal = SnippetTargetContext.local
        let ctxH1 = SnippetTargetContext.host(id: h1, groupId: g1)
        let ctxH2 = SnippetTargetContext.host(id: h2, groupId: g2)

        try check(globalScope.isApplicable(to: ctxLocal) && globalScope.isApplicable(to: ctxH1) && globalScope.isApplicable(to: ctxH2), "global scope must match all")
        try check(localOnlyScope.isApplicable(to: ctxLocal) && !localOnlyScope.isApplicable(to: ctxH1) && !localOnlyScope.isApplicable(to: ctxH2), "localOnly scope leak")
        try check(!groupScope.isApplicable(to: ctxLocal) && groupScope.isApplicable(to: ctxH1) && !groupScope.isApplicable(to: ctxH2), "group scope leak")
        try check(!hostScope.isApplicable(to: ctxLocal) && hostScope.isApplicable(to: ctxH1) && !hostScope.isApplicable(to: ctxH2), "host scope leak")

        let groups = [HostGroup(id: g1, name: "Prod", sortOrder: 0), HostGroup(id: g2, name: "Staging", sortOrder: 1)]
        let hosts = [Host(id: h1, label: "App-01", hostname: "10.0.0.1", username: "ops", groupId: g1), Host(id: h2, label: "Stage-01", hostname: "10.0.0.2", username: "ops", groupId: g2)]
        let darkPal = AppChromePalette(theme: ThemeCatalog.theme(id: "termflow-midnight"))
        let lightPal = AppChromePalette(theme: ThemeCatalog.theme(id: "clean-light"))
        try await MainActor.run {
            var currentScope = groupScope
            let binding = Binding(get: { currentScope }, set: { currentScope = $0 })
            for (palName, pal) in [("dark", darkPal), ("light", lightPal)] {
                try assertHostedViewFits(SnippetScopePickerView(scope: binding, groups: groups, hosts: hosts, palette: pal), width: 360, height: 320, label: "SnippetScopePicker-\(palName)-360")
                try assertHostedViewFits(SnippetScopePickerView(scope: binding, groups: groups, hosts: hosts, palette: pal), width: 480, height: 360, label: "SnippetScopePicker-\(palName)-480")
            }
        }
        _ = iso
        return "global/group/host/localOnly SnippetScope + SnippetScopePickerView 360/480 layout verified"
    })

    results.append(await runTestCase("T1-FD-03", group: "F-D", features: ["#7", "#22"]) {
        let snippets = [
            Snippet(label: "Git Pull", command: "git pull origin main"),
            Snippet(label: "Docker Pull", command: "docker pull python:3.12-slim"),
            Snippet(label: "View Key", command: "vi ~/.ssh/id_rsa.pub")
        ]
        let matcher = SnippetMatcher()
        let matches = matcher.match(query: "pu", in: snippets, limit: 8)
        try check(matches.count >= 2, "Expected >=2 matches for 'pu'")
        try check(!matches[0].commandMatchRanges.isEmpty, "Expected UTF-16 commandMatchRanges")

        let pane = await MainActor.run { TerminalPaneController(title: "T1-FD-03", minQueryLength: 2) }
        let sent = LockedArray<String>()
        let usedIds = LockedArray<UUID>()
        await MainActor.run {
            pane.sessionStatus = .connected
            pane.sendTextToTerminal = { sent.append($0) }
            _ = pane.handleKeyEvent(.printable("p"), snippets: snippets, settings: AppSettings(), onSnippetUsed: { usedIds.append($0) })
            _ = pane.handleKeyEvent(.printable("u"), snippets: snippets, settings: AppSettings(), onSnippetUsed: { usedIds.append($0) })
        }
        let visible = await MainActor.run { pane.isPopoverVisible && pane.tracker.state.shouldShowPopup }
        try check(visible, "Inline popup should be visible after typing 'pu'")

        let consumed = await MainActor.run {
            _ = pane.handleKeyEvent(.downArrow, snippets: snippets, settings: AppSettings(), onSnippetUsed: { usedIds.append($0) })
            return pane.handleKeyEvent(.returnKey, snippets: snippets, settings: AppSettings(), onSnippetUsed: { usedIds.append($0) })
        }
        try check(consumed, "Enter should be consumed after Down-selecting from open popup")
        let injected = sent.last ?? ""
        try check(injected.hasPrefix("\u{7f}\u{7f}") && injected.hasSuffix("\r"), "Expected 2 backspaces + command + \\r, got \(injected.debugDescription)")
        try checkEqual(usedIds.count, 1, "Usage callback count")
        return "inline 'pu' match, UTF-16 highlight ranges, and \\x7f replacement + execute ok"
    })

    results.append(await runTestCase("T1-FD-04", group: "F-D", features: ["#7", "#22"]) {
        let cmd = "docker logs -f --tail {{lines:100}} {{container}}"
        let vars = SnippetMatcher.extractVariables(from: cmd)
        try checkEqual(vars.count, 2, "Extracted variable count")
        try checkEqual(vars[0].name, "lines", "Var 0 name")
        try checkEqual(vars[0].defaultValue, "100", "Var 0 default")
        try checkEqual(vars[1].name, "container", "Var 1 name")
        try checkEqual(vars[1].defaultValue, nil, "Var 1 default")

        let snippet = Snippet(label: "Docker Logs", command: cmd)
        let pane = await MainActor.run { TerminalPaneController(title: "T1-FD-04") }
        let sent = LockedArray<String>()
        await MainActor.run {
            pane.sessionStatus = .connected
            pane.sendTextToTerminal = { sent.append($0) }
            pane.triggerExternalSnippet(snippet, execute: true, onSnippetUsed: { _ in })
        }
        let hasPrompt = await MainActor.run { pane.pendingVariablePrompt != nil }
        try check(hasPrompt, "pendingVariablePrompt should open for templated snippet")

        await MainActor.run {
            pane.updateVariablePromptValue(for: "lines", value: "50")
            pane.updateVariablePromptValue(for: "container", value: "api")
            pane.submitVariablePrompt(onSnippetUsed: { _ in })
        }
        try checkEqual(sent.last, "docker logs -f --tail 50 api\r", "Expanded variable payload")

        // Verify InlineVariablePromptView layout at narrow split-pane (280pt) and standard (480pt) in dark & light palettes
        let multiCmd = "kubectl -n {{ns:prod}} logs {{pod}} --tail={{lines:200}}"
        let multiSnip = Snippet(label: "K8s Logs", command: multiCmd)
        let multiPrompt = PendingSnippetVariables(snippet: multiSnip, variables: SnippetMatcher.extractVariables(from: multiCmd), shouldExecute: true)
        let darkPal = AppChromePalette(theme: ThemeCatalog.theme(id: "termflow-midnight"))
        let lightPal = AppChromePalette(theme: ThemeCatalog.theme(id: "clean-light"))
        try await MainActor.run {
            for (palName, pal) in [("dark", darkPal), ("light", lightPal)] {
                try assertHostedViewFits(
                    InlineVariablePromptView(prompt: multiPrompt, palette: pal, maxWidth: 280, onValueChange: { _, _ in }, onSubmit: { _ in }, onCancel: {}),
                    width: 280,
                    height: 320,
                    label: "InlineVariablePrompt-\(palName)-280"
                )
                try assertHostedViewFits(
                    InlineVariablePromptView(prompt: multiPrompt, palette: pal, maxWidth: 480, onValueChange: { _, _ in }, onSubmit: { _ in }, onCancel: {}),
                    width: 480,
                    height: 320,
                    label: "InlineVariablePrompt-\(palName)-480"
                )
            }
        }
        return "variable extract, default, overlay prompt, 280/480 layout & expansion verified"
    })

    results.append(await runTestCase("T1-FD-05", group: "F-D", features: ["#7", "#22"]) {
        let snippets = [Snippet(label: "Docker Pull", command: "docker pull python:3.12-slim", autoExecute: false)]
        let pane = await MainActor.run { TerminalPaneController(title: "T1-FD-05", minQueryLength: 2) }
        let sent = LockedArray<String>()
        let recordedCmds = LockedArray<String>()
        await MainActor.run {
            pane.sessionStatus = .connected
            pane.sendTextToTerminal = { sent.append($0) }
            pane.recordCommandHistoryHandler = { recordedCmds.append($0) }
            pane.observeTerminalOutput("user@host:~$ ", snippets: snippets, settings: AppSettings())
            for ch in "dock" {
                _ = pane.handleKeyEvent(.printable(String(ch)), snippets: snippets, settings: AppSettings(), onSnippetUsed: { _ in })
            }
            _ = pane.handleKeyEvent(.tab, snippets: snippets, settings: AppSettings(), onSnippetUsed: { _ in })
        }
        let promptPreserved = await MainActor.run { pane.tracker.state.hasObservedShellPrompt }
        try check(promptPreserved, "execute: false (Tab) must preserve hasObservedShellPrompt")
        let injected = sent.last ?? ""
        try check(!injected.hasSuffix("\r") && !injected.hasSuffix("\n"), "Tab insertOnly must not send newline")

        await MainActor.run {
            for ch in " --help" {
                _ = pane.handleKeyEvent(.printable(String(ch)), snippets: snippets, settings: AppSettings(), onSnippetUsed: { _ in })
            }
            _ = pane.handleKeyEvent(.returnKey, snippets: snippets, settings: AppSettings(), onSnippetUsed: { _ in })
        }
        try check(recordedCmds.last?.contains("docker pull python:3.12-slim --help") == true, "Continued typing + Enter did not record full command")
        return "insertOnly preserved hasObservedShellPrompt + post-edit history"
    })

    results.append(await runTestCase("T1-FD-06", group: "F-D", features: ["#22", "#26"]) {
        let iso = try ctx.makeIsolatedEnv(name: "t1fd06")
        let vault = await MainActor.run {
            VaultStore(dataDirectory: iso.dataDir, secrets: LocalEncryptedSecretStore(directory: iso.dataDir), seedSampleDataIfEmpty: false)
        }
        let snip = Snippet(label: "Check Uptime", command: "uptime", category: "System", subCategory: "Health")
        let multiVarSnip = Snippet(label: "Deploy MultiVar", command: "deploy --env {{env:prod}} --tag {{tag:latest}} --region {{region:us}}", category: "Deploy", subCategory: "Rollout")
        await MainActor.run {
            vault.upsertSnippet(snip)
            vault.upsertSnippet(multiVarSnip)
        }
        let vm = await MainActor.run {
            AppWorkspaceViewModel(vault: vault, services: makeIsolatedServices(ephemeralRoot: iso.ephemeralRoot, knownHostsURL: iso.knownHostsURL))
        }
        let sent = await MainActor.run { () -> String? in
            let tab = vm.openLocalShell(title: "Drawer-Test")
            guard let pane = vm.paneControllers[tab.activePaneId] else { return nil }
            var output: String?
            pane.sessionStatus = .connected
            pane.sendTextToTerminal = { output = $0 }
            pane.observeTerminalOutput("user@mac:~$ ", snippets: vault.snippets, settings: vault.settings)
            vm.isSnippetsDrawerOpen = true
            vm.runSnippetInActiveTerminal(snip, execute: true)
            let updatedUsage = vault.snippets.first(where: { $0.id == snip.id })?.usageCount ?? 0
            return updatedUsage == 1 ? output : nil
        }
        try checkEqual(sent, "uptime\r", "Drawer snippet execution payload")

        let darkPal = AppChromePalette(theme: ThemeCatalog.theme(id: "termflow-midnight"))
        let lightPal = AppChromePalette(theme: ThemeCatalog.theme(id: "clean-light"))
        try await MainActor.run {
            vm.destination = .vaults
            vm.selectedVaultSection = .snippets
            for (palName, pal) in [("dark", darkPal), ("light", lightPal)] {
                try assertHostedViewFits(
                    TerminalSnippetPickerPopoverView(workspace: vm, context: .local, targetDisplayName: "本地终端", palette: pal, onSelectSnippet: { _, _ in }, onClose: {}),
                    width: 380,
                    height: 480,
                    label: "TerminalSnippetPickerPopover-\(palName)-380"
                )
                try assertHostedViewFits(
                    VaultsShellView(workspace: vm, palette: pal),
                    width: 920,
                    height: 640,
                    label: "SnippetsManagerView-\(palName)-920"
                )
                try assertHostedViewFits(
                    VaultsShellView(workspace: vm, palette: pal),
                    width: 1280,
                    height: 820,
                    label: "SnippetsManagerView-\(palName)-1280"
                )
            }
            vm.shutdownAllSessions()
        }
        return "snippets drawer, TerminalSnippetPickerPopoverView & SnippetsManagerView 920/1280 layout verified"
    })

    results.append(await runTestCase("T1-FD-07", group: "F-D", features: ["#4"]) {
        let iso = try ctx.makeIsolatedEnv(name: "t1fd07")
        let fixtureDir = try ctx.makeSubdir("t1fd07-import-\(UUID().uuidString.prefix(6))")
        let sshConfigURL = fixtureDir.appendingPathComponent("ssh_config")
        let sshConfigText = """
        Host bastion-box
            HostName 10.0.0.1
            User ops
            Port 2222

        Host app-prod
            HostName 10.0.1.50
            User deploy
            ProxyJump bastion-box
        """
        try sshConfigText.write(to: sshConfigURL, atomically: true, encoding: .utf8)
        let beforeHash = sha256Hex(of: try Data(contentsOf: sshConfigURL))

        let importer = SSHConfigImporter()
        let parsed = try importer.importFromFile(at: sshConfigURL)
        try checkEqual(parsed.count, 2, "SSHConfigImporter host count")
        let appHost = parsed.first(where: { $0.label == "app-prod" })
        let bastionHost = parsed.first(where: { $0.label == "bastion-box" })
        try check(appHost?.jumpHostId == bastionHost?.id && bastionHost != nil, "ProxyJump jumpHostId resolution")
        try checkEqual(sha256Hex(of: try Data(contentsOf: sshConfigURL)), beforeHash, "Source ssh_config was modified")

        let termiusJSONURL = fixtureDir.appendingPathComponent("export.json")
        let termiusPayload: [String: Any] = [
            "groups": [["id": "g1", "label": "Production"]],
            "hosts": [["label": "web-01", "address": "10.20.30.40", "username": "ubuntu", "port": 22, "group": "g1"]],
            "snippets": [["label": "Tail Nginx", "script": "tail -f /var/log/nginx/error.log", "category": "Web"]]
        ]
        try JSONSerialization.data(withJSONObject: termiusPayload).write(to: termiusJSONURL)

        let scriptURL = ctx.projectRoot.appendingPathComponent("scripts/import-termius-export.py")
        let vaultOut = iso.dataDir.appendingPathComponent("vault.json")
        let res = try await runSubprocess(
            executable: "/usr/bin/python3",
            arguments: [scriptURL.path, termiusJSONURL.path, "--vault", vaultOut.path]
        )
        try checkEqual(res.exitCode, 0, "import-termius-export.py exit code")
        let importedVault = try makeVaultJSONDecoder().decode(VaultSnapshot.self, from: try Data(contentsOf: vaultOut))
        try check(importedVault.hosts.contains(where: { $0.label == "web-01" }), "Imported host web-01 missing")
        try check(importedVault.snippets.contains(where: { $0.label == "Tail Nginx" }), "Imported snippet missing")

        let detailed = importer.parseDetailed(configText: sshConfigText)
        let targetDetailed = detailed.first(where: { $0.host.label == "app-prod" })
        try check(targetDetailed != nil, "parseDetailed missing app-prod")
        let depAnalysis = await MainActor.run {
            SSHConfigImportSheet.analyzeJumpDependencies(importedItems: detailed, selectedIds: [targetDetailed!.id], existingHosts: [])
        }
        try checkEqual(depAnalysis.missingJumpItems.count, 1, "Expected 1 missing ProxyJump dependency when bastion unselected")

        let darkPal = AppChromePalette(theme: ThemeCatalog.theme(id: "termflow-midnight"))
        let lightPal = AppChromePalette(theme: ThemeCatalog.theme(id: "clean-light"))
        try await MainActor.run {
            let v = VaultStore(dataDirectory: iso.dataDir, secrets: LocalEncryptedSecretStore(directory: iso.dataDir), seedSampleDataIfEmpty: false)
            let vm = AppWorkspaceViewModel(vault: v, services: makeIsolatedServices(ephemeralRoot: iso.ephemeralRoot, knownHostsURL: iso.knownHostsURL))
            for (palName, pal) in [("dark", darkPal), ("light", lightPal)] {
                try assertHostedViewFits(SSHConfigImportSheet(workspace: vm, palette: pal), width: 540, height: 480, label: "SSHConfigImportSheet-\(palName)-540")
            }
            vm.shutdownAllSessions()
        }
        return "SSHConfigImporter ProxyJump + SSHConfigImportSheet + import-termius-export.py verified"
    })

    // MARK: - F-E: Port Forwarding (5 Tests)

    results.append(await runTestCase("T1-FE-01", group: "F-E", features: ["#16", "#27"]) {
        let iso = try ctx.makeIsolatedEnv(name: "t1fe01")
        let token = "t1-fe-01-token-\(UUID().uuidString.prefix(6))"
        let httpFixture = try await MockResponderProcess(
            scriptURL: ctx.mockRespondersPath,
            arguments: ["http-echo", "--token", token],
            readyFile: iso.dataDir.appendingPathComponent("http.ready.json")
        )
        defer { httpFixture.stop() }

        let fwdPort = try findFreeLocalPort()
        let host = ctx.makePrimaryHost(label: "Tunnel-FE01")
        let config = ctx.makePrimaryResolvedConfig(host: host, knownHostsPath: iso.knownHostsURL.path)
        let rule = PortForwardRule(label: "LocalHTTP", hostId: host.id, direction: .local, bindAddress: "127.0.0.1", localPort: fwdPort, remoteHost: "127.0.0.1", remotePort: httpFixture.port)

        let mgr = PortForwardManager(launchBuilder: SSHLaunchBuilder(ephemeralRootDirectory: iso.ephemeralRoot))
        try await withPortForwardCleanup(mgr) {
            let status = try await mgr.start(rule: rule, config: config)
            guard case .running(let pid) = status else {
                throw E2EFailure("Expected .running(pid), got \(status)")
            }

            let resp = try await httpGetString(url: URL(string: "http://127.0.0.1:\(fwdPort)/")!)
            try checkEqual(resp.statusCode, 200, "HTTP status through -L tunnel")
            try checkEqual(resp.body, token, "HTTP body through -L tunnel")

            await mgr.stop(ruleId: rule.id)
            try checkEqual(await mgr.status(for: rule.id), .stopped, "Tunnel status after stop")
            try check(!isProcessAlive(pid), "Tunnel PID \(pid) still alive after stop")
        }

        // Verify VaultsShellView(.portForwarding) / PortForwardingView layout (seeded + empty, dark & light)
        let darkPal = AppChromePalette(theme: ThemeCatalog.theme(id: "termflow-midnight"))
        let lightPal = AppChromePalette(theme: ThemeCatalog.theme(id: "clean-light"))
        try await MainActor.run {
            let vault = VaultStore(dataDirectory: iso.dataDir, secrets: LocalEncryptedSecretStore(directory: iso.dataDir), seedSampleDataIfEmpty: false)
            vault.upsertHost(host)
            vault.upsertPortForward(rule)
            vault.upsertPortForward(PortForwardRule(label: "RemoteR", hostId: host.id, direction: .remote, localPort: 3000, remotePort: 8080))
            vault.upsertPortForward(PortForwardRule(label: "DynamicD", hostId: host.id, direction: .dynamic, localPort: 1080, remoteHost: "", remotePort: 0))
            let vm = AppWorkspaceViewModel(vault: vault, services: makeIsolatedServices(ephemeralRoot: iso.ephemeralRoot, knownHostsURL: iso.knownHostsURL))
            vm.destination = .vaults
            vm.selectedVaultSection = .portForwarding
            for (palName, pal) in [("dark", darkPal), ("light", lightPal)] {
                try assertHostedViewFits(VaultsShellView(workspace: vm, palette: pal), width: 920, height: 640, label: "PortForwardingView-\(palName)-920")
                try assertHostedViewFits(VaultsShellView(workspace: vm, palette: pal), width: 1280, height: 820, label: "PortForwardingView-\(palName)-1280")
            }
            let emptyVault = VaultStore(dataDirectory: iso.dataDir.appendingPathComponent("empty-pf"), secrets: LocalEncryptedSecretStore(directory: iso.dataDir), seedSampleDataIfEmpty: false)
            let emptyVM = AppWorkspaceViewModel(vault: emptyVault, services: makeIsolatedServices(ephemeralRoot: iso.ephemeralRoot, knownHostsURL: iso.knownHostsURL))
            emptyVM.selectedVaultSection = .portForwarding
            try assertHostedViewFits(VaultsShellView(workspace: emptyVM, palette: darkPal), width: 920, height: 640, label: "PortForwardingView-empty-920")
            emptyVM.shutdownAllSessions()
            vm.shutdownAllSessions()
        }
        return "-L HTTP forward + stop cleanup + PortForwardingView layout verified"
    })

    results.append(await runTestCase("T1-FE-02", group: "F-E", features: ["#16", "#27"]) {
        let iso = try ctx.makeIsolatedEnv(name: "t1fe02")
        let tcpFixture = try await MockResponderProcess(
            scriptURL: ctx.mockRespondersPath,
            arguments: ["tcp-echo"],
            readyFile: iso.dataDir.appendingPathComponent("tcp.ready.json")
        )
        defer { tcpFixture.stop() }

        let remoteBindPort = try findFreeLocalPort()
        let host = ctx.makePrimaryHost(label: "Tunnel-FE02")
        let config = ctx.makePrimaryResolvedConfig(host: host, knownHostsPath: iso.knownHostsURL.path)
        let rule = PortForwardRule(label: "ReverseTCP", hostId: host.id, direction: .remote, bindAddress: "127.0.0.1", localPort: tcpFixture.port, remoteHost: "127.0.0.1", remotePort: remoteBindPort)

        let mgr = PortForwardManager(launchBuilder: SSHLaunchBuilder(ephemeralRootDirectory: iso.ephemeralRoot))
        try await withPortForwardCleanup(mgr) {
            let status = try await mgr.start(rule: rule, config: config)
            guard case .running(let pid) = status else {
                throw E2EFailure("Expected .running(pid) for -R tunnel, got \(status)")
            }

            let payload = "PING_REVERSE_TUNNEL_42\n"
            let echoed = try await tcpEchoRoundtrip(host: "127.0.0.1", port: remoteBindPort, payload: payload)
            try checkEqual(echoed, payload, "TCP echo through -R tunnel")

            await mgr.stop(ruleId: rule.id)
            try check(!isProcessAlive(pid), "Reverse tunnel PID \(pid) still alive after stop")
        }
        return "-R reverse TCP echo + stop verified"
    })

    results.append(await runTestCase("T1-FE-03", group: "F-E", features: ["#16", "#27"]) {
        let iso = try ctx.makeIsolatedEnv(name: "t1fe03")
        let token = "t1-fe-03-socks-\(UUID().uuidString.prefix(6))"
        let httpFixture = try await MockResponderProcess(
            scriptURL: ctx.mockRespondersPath,
            arguments: ["http-echo", "--token", token],
            readyFile: iso.dataDir.appendingPathComponent("http3.ready.json")
        )
        defer { httpFixture.stop() }

        let socksPort = try findFreeLocalPort()
        let host = ctx.makePrimaryHost(label: "Tunnel-FE03")
        let config = ctx.makePrimaryResolvedConfig(host: host, knownHostsPath: iso.knownHostsURL.path)
        let rule = PortForwardRule(label: "DynamicSOCKS5", hostId: host.id, direction: .dynamic, bindAddress: "127.0.0.1", localPort: socksPort, remoteHost: "", remotePort: 0)

        let mgr = PortForwardManager(launchBuilder: SSHLaunchBuilder(ephemeralRootDirectory: iso.ephemeralRoot))
        try await withPortForwardCleanup(mgr) {
            let status = try await mgr.start(rule: rule, config: config)
            guard case .running(_) = status else {
                throw E2EFailure("Expected .running(pid) for -D tunnel, got \(status)")
            }

            let probe = try await runSubprocess(
                executable: "/usr/bin/python3",
                arguments: [ctx.mockRespondersPath.path, "socks5-probe", "--socks-port", "\(socksPort)", "--target-port", "\(httpFixture.port)", "--expected", token]
            )
            try checkEqual(probe.exitCode, 0, "SOCKS5 probe failed: \(probe.stderr)")
            try checkEqual(probe.stdout, token, "SOCKS5 response body mismatch")
            await mgr.stop(ruleId: rule.id)
        }
        return "-D SOCKS5 dynamic proxy HTTP fetch verified"
    })

    results.append(await runTestCase("T1-FE-04", group: "F-E", features: ["#16"]) {
        let iso = try ctx.makeIsolatedEnv(name: "t1fe04")
        let p1 = try findFreeLocalPort()
        let p2 = try findFreeLocalPort()
        let remotePort = p1 < 65535 ? p1 + 1 : p1 - 1
        let host = ctx.makePrimaryHost(label: "Tunnel-FE04")
        let config = ctx.makePrimaryResolvedConfig(host: host, knownHostsPath: iso.knownHostsURL.path)
        let r1 = PortForwardRule(label: "L1", hostId: host.id, direction: .local, bindAddress: "127.0.0.1", localPort: p1, remoteHost: "127.0.0.1", remotePort: remotePort)
        let r2 = PortForwardRule(label: "D2", hostId: host.id, direction: .dynamic, bindAddress: "127.0.0.1", localPort: p2, remoteHost: "", remotePort: 0)

        let mgr = PortForwardManager(launchBuilder: SSHLaunchBuilder(ephemeralRootDirectory: iso.ephemeralRoot))
        try await withPortForwardCleanup(mgr) {
            let s1 = try await mgr.start(rule: r1, config: config)
            let s2 = try await mgr.start(rule: r2, config: config)
            guard case .running(let pid1) = s1, case .running(let pid2) = s2 else {
                throw E2EFailure("Expected both tunnels running, got \(s1), \(s2)")
            }

            await mgr.stopAll()
            let all = await mgr.allStatuses()
            for (_, st) in all {
                if case .running = st {
                    throw E2EFailure("Found running tunnel after stopAll()")
                }
            }
            try check(!isProcessAlive(pid1) && !isProcessAlive(pid2), "Surviving tunnel PIDs after stopAll()")
        }
        return "concurrent -L + -D stopAll() reaped all PIDs"
    })

    results.append(await runTestCase("T1-FE-05", group: "F-E", features: ["#16", "#27"]) {
        let iso = try ctx.makeIsolatedEnv(name: "t1fe05")
        let token = "t1-fe-05-v6-\(UUID().uuidString.prefix(6))"
        let httpFixture = try await MockResponderProcess(
            scriptURL: ctx.mockRespondersPath,
            arguments: ["http-echo", "--token", token],
            readyFile: iso.dataDir.appendingPathComponent("http5.ready.json")
        )
        defer { httpFixture.stop() }

        let v6Port = try findFreeLocalPort(ipv6: true)
        let host = ctx.makePrimaryHost(label: "Tunnel-FE05")
        let config = ctx.makePrimaryResolvedConfig(host: host, knownHostsPath: iso.knownHostsURL.path)
        let rule = PortForwardRule(label: "IPv6Wildcard", hostId: host.id, direction: .local, bindAddress: "::", localPort: v6Port, remoteHost: "127.0.0.1", remotePort: httpFixture.port)

        let mgr = PortForwardManager(launchBuilder: SSHLaunchBuilder(ephemeralRootDirectory: iso.ephemeralRoot))
        try await withPortForwardCleanup(mgr) {
            let status = try await mgr.start(rule: rule, config: config)
            guard case .running(_) = status else {
                throw E2EFailure("Expected .running for :: bindAddress (::1 probe), got \(status)")
            }

            let resp = try await httpGetString(url: URL(string: "http://[::1]:\(v6Port)/")!)
            try checkEqual(resp.body, token, "HTTP GET via [::1] tunnel")
            await mgr.stop(ruleId: rule.id)
        }
        return ":: -> ::1 IPv6 tunnel probe + forwarding verified"
    })

    // MARK: - F-F: SSH Keychain & Known Hosts (5 Tests)

    results.append(await runTestCase("T1-FF-01", group: "F-F", features: ["#16", "#27"]) {
        let iso = try ctx.makeIsolatedEnv(name: "t1ff01")
        let keyDir = try ctx.makeSubdir("keys-t1ff01-\(UUID().uuidString.prefix(6))")
        let keyGen = SSHKeyGenerator()
        let entry = try await keyGen.generateKeyPair(label: "e2e_ed25519", type: "ed25519", destinationDirectory: keyDir, passphrase: nil)

        try checkEqual(entry.keyType.lowercased(), "ed25519", "keyType")
        try check(entry.fingerprint.hasPrefix("SHA256:"), "Fingerprint should start with SHA256:")
        try check(!entry.publicKeyContent.isEmpty, "publicKeyContent empty")
        let attrs = try FileManager.default.attributesOfItem(atPath: entry.privateKeyPath)
        let perms = (attrs[.posixPermissions] as? NSNumber)?.intValue ?? 0
        try checkEqual(perms, 0o600, "Private key permissions must be 0600")

        try authorizeKeyOnSSHD(entry.publicKeyContent, sshdEnv: ctx.sshdEnv)
        let sftp = SFTPClient(launchBuilder: SSHLaunchBuilder(ephemeralRootDirectory: iso.ephemeralRoot))
        let cfg = ctx.makePrimaryResolvedConfig(knownHostsPath: iso.knownHostsURL.path, privateKeyPath: entry.privateKeyPath)
        _ = try await sftp.listDirectory(config: cfg, remotePath: ctx.sshdEnv.sftp_root)
        return "generated ed25519 0600 key authenticated against ephemeral sshd"
    })

    results.append(await runTestCase("T1-FF-02", group: "F-F", features: ["#16", "#27"]) {
        let keyDir = try ctx.makeSubdir("keys-t1ff02-\(UUID().uuidString.prefix(6))")
        let pass = "My$ecret!99"
        let keyGen = SSHKeyGenerator()
        let ed = try await keyGen.generateKeyPair(label: "pass_ed", type: "ed25519", destinationDirectory: keyDir, passphrase: pass)
        let rsa = try await keyGen.generateKeyPair(label: "pass_rsa", type: "rsa", destinationDirectory: keyDir, passphrase: pass)

        let edVerify = try await runSubprocess(executable: "/usr/bin/ssh-keygen", arguments: ["-y", "-P", pass, "-f", ed.privateKeyPath])
        try checkEqual(edVerify.exitCode, 0, "ssh-keygen -y on passphrase ed25519")
        let rsaVerify = try await runSubprocess(executable: "/usr/bin/ssh-keygen", arguments: ["-y", "-P", pass, "-f", rsa.privateKeyPath])
        try checkEqual(rsaVerify.exitCode, 0, "ssh-keygen -y on passphrase rsa")

        // Delete .pub and inspect without passphrase -> must fail cleanly without hanging
        try FileManager.default.removeItem(atPath: ed.privateKeyPath + ".pub")
        var didThrow = false
        do {
            _ = try await keyGen.inspectPublicKey(at: ed.privateKeyPath)
        } catch {
            didThrow = true
        }
        try check(didThrow, "inspectPublicKey without .pub on encrypted key must fail cleanly")
        return "passphrase ed25519 + rsa generation & inspectPublicKey fallback verified"
    })

    results.append(await runTestCase("T1-FF-03", group: "F-F", features: ["#27"]) {
        let iso = try ctx.makeIsolatedEnv(name: "t1ff03")
        let sampleKeyURL = iso.dataDir.appendingPathComponent("sample_id_ed25519")
        let genRes = try await runSubprocess(executable: "/usr/bin/ssh-keygen", arguments: ["-t", "ed25519", "-N", "", "-f", sampleKeyURL.path, "-q"])
        try checkEqual(genRes.exitCode, 0, "ssh-keygen failed")
        let beforeData = try Data(contentsOf: sampleKeyURL)
        let beforeHash = sha256Hex(of: beforeData)

        let insp = try await SSHKeyGenerator().inspectPublicKey(at: sampleKeyURL.path)
        let vault = await MainActor.run {
            VaultStore(dataDirectory: iso.dataDir, secrets: LocalEncryptedSecretStore(directory: iso.dataDir), seedSampleDataIfEmpty: false)
        }
        let k1 = SSHKeyEntry(label: "Sample1", privateKeyPath: sampleKeyURL.path, publicKeyContent: insp.publicKey, keyType: insp.keyType, fingerprint: insp.fingerprint)
        let k2 = SSHKeyEntry(id: k1.id, label: "Sample1", privateKeyPath: sampleKeyURL.path, publicKeyContent: insp.publicKey, keyType: insp.keyType, fingerprint: insp.fingerprint)
        await MainActor.run {
            vault.upsertKey(k1)
            vault.upsertKey(k2)
        }
        let count = await MainActor.run { vault.keys.count }
        try checkEqual(count, 1, "Key upsert should deduplicate matching ID")
        try checkEqual(sha256Hex(of: try Data(contentsOf: sampleKeyURL)), beforeHash, "Source private key file must remain untouched")

        let darkPal = AppChromePalette(theme: ThemeCatalog.theme(id: "termflow-midnight"))
        let lightPal = AppChromePalette(theme: ThemeCatalog.theme(id: "clean-light"))
        try await MainActor.run {
            let vm = AppWorkspaceViewModel(vault: vault, services: makeIsolatedServices(ephemeralRoot: iso.ephemeralRoot, knownHostsURL: iso.knownHostsURL))
            vm.destination = .vaults
            vm.selectedVaultSection = .keychain
            for (palName, pal) in [("dark", darkPal), ("light", lightPal)] {
                try assertHostedViewFits(VaultsShellView(workspace: vm, palette: pal), width: 920, height: 640, label: "KeychainView-\(palName)-920")
            }
            let emptyVault = VaultStore(dataDirectory: iso.dataDir.appendingPathComponent("empty-keys"), secrets: LocalEncryptedSecretStore(directory: iso.dataDir), seedSampleDataIfEmpty: false)
            let emptyVM = AppWorkspaceViewModel(vault: emptyVault, services: makeIsolatedServices(ephemeralRoot: iso.ephemeralRoot, knownHostsURL: iso.knownHostsURL))
            emptyVM.selectedVaultSection = .keychain
            try assertHostedViewFits(VaultsShellView(workspace: emptyVM, palette: darkPal), width: 920, height: 640, label: "KeychainView-empty-920")
            emptyVM.shutdownAllSessions()
            vm.shutdownAllSessions()
        }
        return "key import, KeychainView 920pt layout & original file immutability verified"
    })

    results.append(await runTestCase("T1-FF-04", group: "F-F", features: ["#5", "#27"]) {
        let iso = try ctx.makeIsolatedEnv(name: "t1ff04")
        let khURL = iso.knownHostsURL
        let initialContent = """
        # Top comment preserved
        10.0.0.1 ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIMockKeyOne111111111111111111111111111111
        [10.0.0.2]:2222 ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIMockKeyTwo222222222222222222222222222222
        10.0.0.3 ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIMockKeyThree3333333333333333333333333333
        """ + "\n"
        try initialContent.write(to: khURL, atomically: true, encoding: .utf8)

        let mgr = KnownHostsManager(fileURL: khURL)
        let entries = try mgr.loadEntries()
        try checkEqual(entries.count, 3, "KnownHostsManager entry count")
        try mgr.removeEntry(lineNumber: 3)
        let updated = try String(contentsOf: khURL, encoding: .utf8)
        try check(updated.contains("# Top comment preserved"), "Comment lost")
        try check(updated.contains("10.0.0.1") && updated.contains("10.0.0.3") && !updated.contains("10.0.0.2"), "Line 3 removal incorrect")

        let darkPal = AppChromePalette(theme: ThemeCatalog.theme(id: "termflow-midnight"))
        let lightPal = AppChromePalette(theme: ThemeCatalog.theme(id: "clean-light"))
        try await MainActor.run {
            let vault = VaultStore(dataDirectory: iso.dataDir, secrets: LocalEncryptedSecretStore(directory: iso.dataDir), seedSampleDataIfEmpty: false)
            let vm = AppWorkspaceViewModel(vault: vault, services: makeIsolatedServices(ephemeralRoot: iso.ephemeralRoot, knownHostsURL: khURL))
            vm.destination = .vaults
            vm.selectedVaultSection = .knownHosts
            for (palName, pal) in [("dark", darkPal), ("light", lightPal)] {
                try assertHostedViewFits(VaultsShellView(workspace: vm, palette: pal), width: 920, height: 640, label: "KnownHostsView-\(palName)-920")
            }
            let emptyKH = iso.dataDir.appendingPathComponent("empty_known_hosts")
            FileManager.default.createFile(atPath: emptyKH.path, contents: Data())
            let emptyVM = AppWorkspaceViewModel(vault: vault, services: makeIsolatedServices(ephemeralRoot: iso.ephemeralRoot, knownHostsURL: emptyKH))
            emptyVM.selectedVaultSection = .knownHosts
            try assertHostedViewFits(VaultsShellView(workspace: emptyVM, palette: darkPal), width: 920, height: 640, label: "KnownHostsView-empty-920")
            emptyVM.shutdownAllSessions()
            vm.shutdownAllSessions()
        }
        return "KnownHostsManager load, atomic removal & KnownHostsView 920pt layout verified"
    })

    results.append(await runTestCase("T1-FF-05", group: "F-F", features: ["#5", "#25"]) {
        let iso = try ctx.makeIsolatedEnv(name: "t1ff05")
        let khURL = iso.knownHostsURL
        // Seed mismatched key for real sshd [127.0.0.1]:port
        let fakePubKey = "AAAAC3NzaC1lZDI1NTE5AAAAIOMqqnkVzrm0SdG6UOoqKLsabgH5C9okWi0dh2l9GKJl"
        let hostId = "[\(ctx.sshdEnv.host)]:\(ctx.sshdEnv.port)"
        try "\(hostId) ssh-ed25519 \(fakePubKey)\n".write(to: khURL, atomically: true, encoding: .utf8)

        let markerName = "t1ff05_\(UUID().uuidString.prefix(6)).txt"
        let markerURL = URL(fileURLWithPath: ctx.sshdEnv.sftp_root).appendingPathComponent(markerName)
        try Data("ok\n".utf8).write(to: markerURL)
        defer { try? FileManager.default.removeItem(at: markerURL) }

        let sftp = SFTPClient(launchBuilder: SSHLaunchBuilder(ephemeralRootDirectory: iso.ephemeralRoot))
        let strictConfig = ctx.makePrimaryResolvedConfig(
            knownHostsPath: khURL.path,
            extraOptions: ["StrictHostKeyChecking": "yes"]
        )
        var capturedError = ""
        do {
            _ = try await sftp.listDirectory(config: strictConfig, remotePath: ctx.sshdEnv.sftp_root)
            throw E2EFailure("Expected SFTP to fail on mismatched host key")
        } catch {
            capturedError = error.localizedDescription
        }
        guard let mismatch = SSHHostKeyMismatchParser.parse(from: capturedError, defaultKnownHostsPath: khURL.path) else {
            throw E2EFailure("SSHHostKeyMismatchParser failed to parse error: \(capturedError)")
        }
        try checkEqual(mismatch.offendingLineNumber, 1, "Offending line number")

        let darkPal = AppChromePalette(theme: ThemeCatalog.theme(id: "termflow-midnight"))
        let lightPal = AppChromePalette(theme: ThemeCatalog.theme(id: "clean-light"))
        try await MainActor.run {
            for (palName, pal) in [("dark", darkPal), ("light", lightPal)] {
                try assertHostedViewFits(
                    SSHHostKeyMismatchSheet(mismatch: mismatch, errorText: capturedError, palette: pal, onCancel: {}, onConfirmReplace: {}),
                    width: 480,
                    height: 360,
                    label: "SSHHostKeyMismatchSheet-\(palName)-480"
                )
            }
        }

        let khMgr = KnownHostsManager(fileURL: khURL)
        let removed = try khMgr.removeConflictingEntries(for: mismatch, fallbackHostIdentifier: hostId)
        try check(removed >= 1, "removeConflictingEntries should remove >=1 entry")

        let acceptNewConfig = ctx.makePrimaryResolvedConfig(knownHostsPath: khURL.path)
        let entries = try await sftp.listDirectory(config: acceptNewConfig, remotePath: ctx.sshdEnv.sftp_root)
        try check(entries.contains(where: { $0.name == markerName }), "Reconnect SFTP listing missing marker \(markerName)")
        return "host-key mismatch detection -> SSHHostKeyMismatchSheet -> prune -> reconnect SFTP ok"
    })

    // MARK: - F-G: Vault, Encrypted Secrets & Backup/Export/Import (5 Tests)

    results.append(await runTestCase("T1-FG-01", group: "F-G", features: ["#1", "#27"]) {
        let iso = try ctx.makeIsolatedEnv(name: "t1fg01")
        let vault = await MainActor.run {
            VaultStore(dataDirectory: iso.dataDir, secrets: LocalEncryptedSecretStore(directory: iso.dataDir), seedSampleDataIfEmpty: false)
        }
        let g1 = HostGroup(name: "Alpha", sortOrder: 0)
        let g2 = HostGroup(name: "Beta", sortOrder: 1)
        let h1 = Host(label: "Node1", hostname: "10.0.0.1", username: "ops", groupId: g1.id, isFavorite: true)
        await MainActor.run {
            vault.upsertGroup(g1)
            vault.upsertGroup(g2)
            vault.upsertHost(h1)
            vault.deleteGroup(id: g1.id)
            try? vault.saveNow()
        }
        let reloaded = await MainActor.run {
            VaultStore(dataDirectory: iso.dataDir, secrets: LocalEncryptedSecretStore(directory: iso.dataDir), seedSampleDataIfEmpty: false)
        }
        let hostReloaded = await MainActor.run { reloaded.hosts.first(where: { $0.id == h1.id }) }
        try check(hostReloaded != nil && hostReloaded?.groupId == nil && hostReloaded?.isFavorite == true, "Group deletion must detach host.groupId cleanly")

        // Verify BatchSelectionReducer + BatchSelectionActionBar / PillMenu / Checkbox UI fit
        let id1 = UUID(), id2 = UUID(), id3 = UUID(), id4 = UUID()
        let visible = [id1, id2, id3]
        var selected = Set<UUID>()
        var anchor: UUID? = nil
        await MainActor.run {
            BatchSelectionReducer.applyClick(id: id1, in: visible, selectedIds: &selected, anchorId: &anchor, shiftPressed: false)
            BatchSelectionReducer.applyClick(id: id3, in: visible, selectedIds: &selected, anchorId: &anchor, shiftPressed: true)
        }
        try checkEqual(selected, Set([id1, id2, id3]), "Shift-range selection mismatch")
        await MainActor.run {
            BatchSelectionReducer.toggleSelectAll(visibleIds: visible, selectedIds: &selected, anchorId: &anchor)
        }
        try check(selected.isEmpty, "toggleSelectAll from full must clear")
        selected = [id1, id4]
        await MainActor.run {
            BatchSelectionReducer.reconcile(visibleIds: visible, selectedIds: &selected, anchorId: &anchor)
        }
        try checkEqual(selected, Set([id1]), "reconcile must drop invisible IDs")

        let darkPal = AppChromePalette(theme: ThemeCatalog.theme(id: "termflow-midnight"))
        let lightPal = AppChromePalette(theme: ThemeCatalog.theme(id: "clean-light"))
        try await MainActor.run {
            for (palName, pal) in [("dark", darkPal), ("light", lightPal)] {
                let bar = HStack(spacing: 8) {
                    TermFlowSelectionCheckbox(isSelected: true, palette: pal)
                    BatchSelectionActionBar(selectedCount: 2, totalCount: 3, isAllSelected: false, palette: pal, onToggleSelectAll: {}, onDelete: {}, onDone: {}) {
                        BatchSelectionPillMenu(title: "移动分组", icon: "folder", isDisabled: false, palette: pal) {
                            Button("Prod") {}
                        }
                    }
                }
                try assertHostedViewFits(bar, width: 640, height: 80, label: "BatchSelectionSupport-\(palName)-640")
            }
        }
        return "HostGroup/Host CRUD, FK detach & BatchSelectionSupport verified"
    })

    results.append(await runTestCase("T1-FG-02", group: "F-G", features: ["#2"]) {
        let iso = try ctx.makeIsolatedEnv(name: "t1fg02")
        let store1 = LocalEncryptedSecretStore(directory: iso.dataDir)
        let host = Host(label: "SecHost", hostname: "10.0.0.5", username: "u", authMethod: .password, passwordSecretId: "pw-1")
        try store1.saveSecret("super-secret-pw", forKey: "pw-1")
        try store1.saveSecret("super-secret-pass", forKey: "kp-1")

        let keyPath = iso.dataDir.appendingPathComponent("secrets.key").path
        let encPath = iso.dataDir.appendingPathComponent("secrets.enc").path
        try check(FileManager.default.fileExists(atPath: keyPath) && FileManager.default.fileExists(atPath: encPath), "secrets.key / secrets.enc missing")
        let perms = ((try FileManager.default.attributesOfItem(atPath: keyPath))[.posixPermissions] as? NSNumber)?.intValue ?? 0
        try checkEqual(perms, 0o600, "secrets.key permissions must be 0600")

        let store2 = LocalEncryptedSecretStore(directory: iso.dataDir)
        try checkEqual(try store2.loadSecret(forKey: "pw-1"), "super-secret-pw", "Reloaded password secret")
        try checkEqual(try store2.loadSecret(forKey: "kp-1"), "super-secret-pass", "Reloaded passphrase secret")

        // Deferred orphan cleanup via VaultStore host deletion + saveNow
        let vault = await MainActor.run {
            VaultStore(dataDirectory: iso.dataDir, secrets: store2, seedSampleDataIfEmpty: false)
        }
        await MainActor.run {
            vault.upsertHost(host)
            try? vault.saveNow()
            vault.deleteHost(id: host.id)
            try? vault.saveNow()
        }
        try checkEqual(try store2.loadSecret(forKey: "pw-1"), nil, "Orphan secret pw-1 must be cleaned up on host delete + save")
        return "AES-256-GCM secrets.enc + 0600 secrets.key + orphan cleanup verified"
    })

    results.append(await runTestCase("T1-FG-03", group: "F-G", features: ["#3"]) {
        let iso = try ctx.makeIsolatedEnv(name: "t1fg03")
        let secretVal = "TOP_SECRET_PASSWORD_9999"
        let secrets = LocalEncryptedSecretStore(directory: iso.dataDir)
        try secrets.saveSecret(secretVal, forKey: "pw-fg03")
        let vault = await MainActor.run {
            VaultStore(dataDirectory: iso.dataDir, secrets: secrets, seedSampleDataIfEmpty: false)
        }
        let host = Host(label: "ExportHost", hostname: "10.0.0.9", username: "admin", authMethod: .password, passwordSecretId: "pw-fg03")
        await MainActor.run {
            vault.upsertHost(host)
            vault.upsertSnippet(Snippet(label: "Who", command: "whoami"))
        }
        let exported = try await MainActor.run { try vault.exportSnapshotData() }
        let jsonStr = String(data: exported, encoding: .utf8) ?? ""
        try check(!jsonStr.contains(secretVal), "Exported JSON must NEVER contain plaintext secret")
        try check(jsonStr.contains("ExportHost") && jsonStr.contains("whoami"), "Exported JSON missing metadata")
        return "exportSnapshotData contains metadata and zero plaintext secrets"
    })

    results.append(await runTestCase("T1-FG-04", group: "F-G", features: ["#3"]) {
        let iso1 = try ctx.makeIsolatedEnv(name: "t1fg04a")
        let iso2 = try ctx.makeIsolatedEnv(name: "t1fg04b")
        let secrets1 = LocalEncryptedSecretStore(directory: iso1.dataDir)
        try secrets1.saveSecret("secretA", forKey: "pw-fg04")
        let vault1 = await MainActor.run {
            VaultStore(dataDirectory: iso1.dataDir, secrets: secrets1, seedSampleDataIfEmpty: false)
        }
        let missingKeyEntry = SSHKeyEntry(label: "Gone", privateKeyPath: "/nonexistent/e2e_missing_key_99", publicKeyContent: "", keyType: "ed25519", fingerprint: "")
        let host = Host(label: "H-FG04", hostname: "10.0.0.44", port: 22, username: "ops", authMethod: .password, passwordSecretId: "pw-fg04")
        await MainActor.run {
            vault1.upsertKey(missingKeyEntry)
            vault1.upsertHost(host)
        }
        let data = try await MainActor.run { try vault1.exportSnapshotData() }

        let secrets2 = LocalEncryptedSecretStore(directory: iso2.dataDir)
        let vault2 = await MainActor.run {
            VaultStore(dataDirectory: iso2.dataDir, secrets: secrets2, seedSampleDataIfEmpty: false)
        }
        let report1 = try await MainActor.run { try vault2.importSnapshotWithReport(data, merge: false) }
        try checkEqual(report1.missingSecretsCount, 1, "missingSecretsCount")
        try checkEqual(report1.missingKeyFilesCount, 1, "missingKeyFilesCount")
        let strippedSecretId = await MainActor.run { vault2.hosts.first?.passwordSecretId }
        try checkEqual(strippedSecretId, nil, "Missing secret reference must be stripped")

        // Now bind a local secret matching the same host endpoint & secretId, then re-import with merge: true
        let boundSecretId = host.passwordSecretId ?? "pw-fg04"
        try secrets2.saveSecret("retained-pw", forKey: boundSecretId)
        await MainActor.run {
            var updated = vault2.hosts[0]
            updated.passwordSecretId = boundSecretId
            vault2.upsertHost(updated)
        }
        let report2 = try await MainActor.run { try vault2.importSnapshotWithReport(data, merge: true) }
        _ = report2
        let retainedId = await MainActor.run { vault2.hosts.first(where: { $0.hostname == "10.0.0.44" })?.passwordSecretId }
        try checkEqual(retainedId, boundSecretId, "Endpoint-bound secret should be retained on merge import")
        return "importSnapshotWithReport diagnostics + endpoint secret retention ok"
    })

    results.append(await runTestCase("T1-FG-05", group: "F-G", features: ["#4"]) {
        let iso = try ctx.makeIsolatedEnv(name: "t1fg05")
        let sample = SampleDataFactory.defaultSnapshot()
        let sampleJumpHost = sample.hosts[2] // Jump Bastion sample host
        let userHost = Host(label: "UserProd", hostname: "10.99.0.5", username: "deploy", jumpHostId: sampleJumpHost.id)
        let vault = await MainActor.run {
            VaultStore(dataDirectory: iso.dataDir, secrets: LocalEncryptedSecretStore(directory: iso.dataDir), seedSampleDataIfEmpty: true)
        }
        await MainActor.run {
            vault.upsertHost(userHost)
            try? vault.saveNow()
        }

        let termiusPath = iso.dataDir.appendingPathComponent("termius_fg05.json")
        let payload: [String: Any] = [
            "groups": [["id": "g_new", "label": "ImportedGroup"]],
            "hosts": [["label": "ImportedNode", "address": "10.88.0.1", "username": "root", "group": "g_new"]],
            "snippets": [["label": "ImportedSnip", "script": "df -h", "category": "Disk"]]
        ]
        try JSONSerialization.data(withJSONObject: payload).write(to: termiusPath)

        let vaultFile = iso.dataDir.appendingPathComponent("vault.json")
        let scriptURL = ctx.projectRoot.appendingPathComponent("scripts/import-termius-export.py")
        let res = try await runSubprocess(
            executable: "/usr/bin/python3",
            arguments: [scriptURL.path, termiusPath.path, "--vault", vaultFile.path, "--replace-samples"]
        )
        try checkEqual(res.exitCode, 0, "import-termius-export.py --replace-samples failed: \(res.stderr)")

        let updated = try makeVaultJSONDecoder().decode(VaultSnapshot.self, from: try Data(contentsOf: vaultFile))
        try check(updated.hosts.contains(where: { $0.id == sampleJumpHost.id }), "Sample host referenced by user jumpHostId must be protected")
        try check(updated.hosts.contains(where: { $0.label == "ImportedNode" }), "New imported host missing")
        let backups = try FileManager.default.contentsOfDirectory(atPath: iso.dataDir.path).filter { $0.hasPrefix("vault.backup-") }
        try check(!backups.isEmpty, "Atomic vault.backup-*.json was not created")
        return "--replace-samples protected referenced jumpHost + created backup"
    })

    // MARK: - F-H: Settings, Themes, Command Palette, Titlebar, Auto-Updater (4 in Swift; T1-FH-03 & T1-FH-06 in tier1_features.sh)

    results.append(await runTestCase("T1-FH-01", group: "F-H", features: ["#11", "#27"]) {
        let iso = try ctx.makeIsolatedEnv(name: "t1fh01")
        try checkEqual(ThemeCatalog.all.count, 7, "ThemeCatalog count must be 7")
        for theme in ThemeCatalog.all {
            try checkEqual(theme.ansiPaletteHex.count, 16, "ANSI palette length for \(theme.name)")
            for hex in theme.ansiPaletteHex + [theme.backgroundHex, theme.foregroundHex, theme.cursorHex, theme.selectionHex, theme.accentHex] {
                try check(hex.hasPrefix("#") && hex.count == 7, "Invalid hex color \(hex) in \(theme.name)")
            }
        }
        let light = ThemeCatalog.theme(id: "clean-light")
        try checkEqual(light.isDark, false, "Clean Light isDark must be false")

        let vault = await MainActor.run {
            VaultStore(dataDirectory: iso.dataDir, secrets: LocalEncryptedSecretStore(directory: iso.dataDir), seedSampleDataIfEmpty: false)
        }
        await MainActor.run {
            vault.settings.themeId = "tokyo-night"
            vault.settings.fontSize = 15.0
            vault.settings.lineHeight = 1.4
            vault.settings.cursorStyle = .bar
            vault.settings.snippetEnterBehavior = .insertOnly
            try? vault.saveNow()
        }
        let reloaded = await MainActor.run {
            VaultStore(dataDirectory: iso.dataDir, secrets: LocalEncryptedSecretStore(directory: iso.dataDir), seedSampleDataIfEmpty: false)
        }
        let s = await MainActor.run { reloaded.settings }
        try check(s.themeId == "tokyo-night" && s.fontSize == 15.0 && s.lineHeight == 1.4 && s.cursorStyle == .bar && s.snippetEnterBehavior == .insertOnly, "Settings did not persist")
        return "all 7 themes valid + settings persisted in TERMFLOW_DATA_DIR"
    })

    results.append(await runTestCase("T1-FH-02", group: "F-H", features: ["#24"]) {
        let iso = try ctx.makeIsolatedEnv(name: "t1fh02")
        let vault = await MainActor.run {
            VaultStore(dataDirectory: iso.dataDir, secrets: LocalEncryptedSecretStore(directory: iso.dataDir), seedSampleDataIfEmpty: false)
        }
        let host = Host(label: "Demo-Cluster", hostname: "10.0.10.1", username: "ops")
        let snip = Snippet(label: "Deploy Demo", command: "kubectl apply -f demo.yaml")
        let rule = PortForwardRule(label: "Demo Tunnel", hostId: host.id, direction: .local, localPort: 8080, remotePort: 80)
        await MainActor.run {
            vault.upsertHost(host)
            vault.upsertSnippet(snip)
            vault.upsertPortForward(rule)
        }
        let vm = await MainActor.run {
            AppWorkspaceViewModel(vault: vault, services: makeIsolatedServices(ephemeralRoot: iso.ephemeralRoot, knownHostsURL: iso.knownHostsURL))
        }
        let items = await MainActor.run { vm.searchCommandPalette(query: "demo") }
        try check(items.contains(where: { if case .connectHost = $0.kind { return true }; return false }), "Host missing in palette")
        try check(items.contains(where: { if case .openSFTP = $0.kind { return true }; return false }), "SFTP missing in palette")
        try check(items.contains(where: { if case .runSnippet = $0.kind { return true }; return false }), "Snippet missing in palette")
        let sftpItems = await MainActor.run { vm.searchCommandPalette(query: "sftp") }
        try check(!sftpItems.isEmpty, "Expected SFTP results in palette")
        try await MainActor.run {
            vm.isCommandPalettePresented = true
            try assertHostedViewFits(
                TermFlowRootView(workspace: vm),
                width: 1000,
                height: 700,
                label: "CommandPaletteRoot"
            )
            vm.shutdownAllSessions()
        }
        return "CommandPalette fuzzy search & accessibility/layout across hosts/SFTP/snippets/tunnels ok"
    })

    results.append(await runTestCase("T1-FH-04", group: "F-H", features: ["#23"]) {
        let iso = try ctx.makeIsolatedEnv(name: "t1fh04")
        try check(WindowChromeMetrics.dragRegionMinWidth >= 112, "dragRegionMinWidth must be >= 112pt")
        try check(WindowChromeMetrics.minWindowWidth == 920, "minWindowWidth must be 920pt")

        let (sizeMin, minFitting, sizeDef) = await MainActor.run { () -> (CGSize, CGSize, CGSize) in
            let vault = VaultStore(dataDirectory: iso.dataDir, secrets: LocalEncryptedSecretStore(directory: iso.dataDir), seedSampleDataIfEmpty: false)
            let vm = AppWorkspaceViewModel(vault: vault, services: makeIsolatedServices(ephemeralRoot: iso.ephemeralRoot, knownHostsURL: iso.knownHostsURL))
            _ = vm.openLocalShell(title: "Tab1")
            _ = vm.openLocalShell(title: "Tab2")
            _ = vm.openLocalShell(title: "Tab3")

            let (wMin, hMin) = hostSwiftUIViewInWindow(TopTabBarView(workspace: vm, palette: vm.palette), width: WindowChromeMetrics.minWindowWidth, height: WindowChromeMetrics.titlebarHeight)
            hMin.sizingOptions = [.minSize, .intrinsicContentSize]
            wMin.layoutIfNeeded()
            hMin.layoutSubtreeIfNeeded()
            let sMin = hMin.frame.size
            let fMin = hMin.fittingSize
            wMin.close()

            let (wDef, hDef) = hostSwiftUIViewInWindow(TopTabBarView(workspace: vm, palette: vm.palette), width: WindowChromeMetrics.defaultWindowWidth, height: WindowChromeMetrics.titlebarHeight)
            hDef.sizingOptions = [.minSize, .intrinsicContentSize]
            wDef.layoutIfNeeded()
            hDef.layoutSubtreeIfNeeded()
            let sDef = hDef.frame.size
            wDef.close()

            vm.shutdownAllSessions()
            return (sMin, fMin, sDef)
        }
        try check(
            sizeMin.width >= 920 && sizeMin.width <= 920.5 && minFitting.width > 0,
            "TopTabBarView 3-tab overflowed 920pt minWindowWidth: frame.width=\(sizeMin.width), fittingSize=\(minFitting)"
        )
        try check(
            sizeDef.width >= 1280 && sizeDef.width <= 1280.5,
            "TopTabBarView 3-tab at 1280pt failed: frame.width=\(sizeDef.width)"
        )
        try check(
            abs(WindowChromeMetrics.trafficLightCenterY - WindowChromeMetrics.titlebarHeight / 2.0) <= 1.0,
            "Traffic light vertical centering off: centerY=\(WindowChromeMetrics.trafficLightCenterY), height=\(WindowChromeMetrics.titlebarHeight)"
        )
        return "TopTabBarView 920pt/1280pt fit, traffic-light centering & >=112pt drag metric verified"
    })

    results.append(await runTestCase("T1-FH-05", group: "F-H", features: ["#17"]) {
        let iso = try ctx.makeIsolatedEnv(name: "t1fh05")
        let fakeAppDir = try ctx.makeSubdir("fake-update-\(UUID().uuidString.prefix(6))")
        let fakeApp = fakeAppDir.appendingPathComponent("TermFlow.app")
        try FileManager.default.createDirectory(at: fakeApp.appendingPathComponent("Contents/MacOS"), withIntermediateDirectories: true)
        let badPlist: [String: Any] = [
            "CFBundleIdentifier": "com.evil.wrongid",
            "CFBundleExecutable": "TermFlow",
            "CFBundleShortVersionString": "9.9.9"
        ]
        let plistData = try PropertyListSerialization.data(fromPropertyList: badPlist, format: .xml, options: 0)
        try plistData.write(to: fakeApp.appendingPathComponent("Contents/Info.plist"))
        try Data("#!/bin/sh\nexit 0\n".utf8).write(to: fakeApp.appendingPathComponent("Contents/MacOS/TermFlow"))

        let zipURL = fakeAppDir.appendingPathComponent("TermFlow-v9.9.9.zip")
        let dittoRes = try await runSubprocess(executable: "/usr/bin/ditto", arguments: ["-c", "-k", "--keepParent", fakeApp.path, zipURL.path])
        try checkEqual(dittoRes.exitCode, 0, "ditto zip creation failed")

        let mockGH = try await MockResponderProcess(
            scriptURL: ctx.mockRespondersPath,
            arguments: ["mock-github-releases", "--tag", "v9.9.9", "--zip-path", zipURL.path],
            readyFile: iso.dataDir.appendingPathComponent("gh.ready.json")
        )
        defer { mockGH.stop() }

        let apiURL = URL(string: "http://127.0.0.1:\(mockGH.port)/repos/shenxianmq/TermFlow/releases/latest")!
        let svc = AppUpdateService(latestReleaseAPIURL: apiURL, currentVersionString: "1.2.0")
        let rel = try await svc.fetchLatestRelease()
        try check(rel.version > svc.currentVersion, "Expected 9.9.9 > 1.2.0")

        var rejectedWrongBundle = false
        do {
            _ = try await svc.downloadAndPrepareUpdate(from: rel, progress: nil)
        } catch let err as AppUpdateError {
            if case .bundleIdentifierMismatch = err {
                rejectedWrongBundle = true
            }
        }
        try check(rejectedWrongBundle, "AppUpdateService must reject archive with wrong CFBundleIdentifier")
        let darkPal = AppChromePalette(theme: ThemeCatalog.theme(id: "termflow-midnight"))
        let lightPal = AppChromePalette(theme: ThemeCatalog.theme(id: "clean-light"))
        try await MainActor.run {
            let v = VaultStore(dataDirectory: iso.dataDir, secrets: LocalEncryptedSecretStore(directory: iso.dataDir), seedSampleDataIfEmpty: false)
            let updater = AppUpdateController(vault: v, service: svc)
            for (palName, pal) in [("dark", darkPal), ("light", lightPal)] {
                try assertHostedViewFits(UpdateSheetView(updater: updater, palette: pal), width: 540, height: 420, label: "UpdateSheetView-\(palName)-540")
            }
        }
        return "SemVer 9.9.9 > 1.2.0 parsed, wrong bundleIdentifier rejected & UpdateSheetView layout ok"
    })

    return results
}
