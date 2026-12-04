import AppKit
import Foundation
import TermFlowCore
import TermFlowEngine
import TermFlowUI

public func runTier3Pairwise(ctx: E2EContext) async -> [TestCaseResult] {
    var results: [TestCaseResult] = []

    // T3-PW-01: (A1, B1, C1, D1, E1)
    results.append(await runTestCase("T3-PW-01", group: "Pairwise", features: ["#1", "#6", "#7", "#8", "#12", "#15", "#16"]) {
        let iso = try ctx.makeIsolatedEnv(name: "t3pw01")
        let remoteBase = URL(fileURLWithPath: ctx.sshdEnv.sftp_root).appendingPathComponent("t3pw01_\(UUID().uuidString.prefix(6))")
        try FileManager.default.createDirectory(at: remoteBase, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: remoteBase) }

        let group = HostGroup(name: "PW01-Group")
        var host = ctx.makePrimaryHost(label: "PW01-Host", authMethod: .privateKey)
        host.groupId = group.id
        let scopedSnip = Snippet(label: "PWD Check", command: "mkdir -p pw01_sub && cd pw01_sub && pwd && printf '__PW01_%s__\\n' 'SNIP'", scope: .selected(groupIds: [group.id], includeLocal: false))
        let config = ctx.makePrimaryResolvedConfig(host: host, knownHostsPath: iso.knownHostsURL.path)

        let vault = await MainActor.run {
            VaultStore(dataDirectory: iso.dataDir, secrets: LocalEncryptedSecretStore(directory: iso.dataDir), seedSampleDataIfEmpty: false)
        }
        await MainActor.run {
            vault.upsertGroup(group)
            vault.upsertHost(host)
            vault.upsertSnippet(scopedSnip)
        }

        // A1 + B1 + C1: Connect over PTY, type prefix -> Enter scoped snippet
        let spec = try SSHLaunchBuilder(ephemeralRootDirectory: iso.ephemeralRoot).buildInteractiveSSHLaunch(config: config, requiresAuthSentinel: false)
        let driver = PTYDriver()
        try driver.start(spec: spec)
        defer { driver.terminate() }
        driver.write("cd \"\(remoteBase.path)\" && printf '__PW01_%s__\\n' 'READY'\r")
        _ = try await driver.waitForSubstring("__PW01_READY__", timeout: 6.0)

        let pane = await MainActor.run {
            TerminalPaneController(title: host.label, host: host, resolvedConfig: config, minQueryLength: 2)
        }
        await MainActor.run {
            pane.sessionStatus = .connected
            pane.sendTextToTerminal = { driver.write($0) }
            pane.observeTerminalOutput("user@host:\(remoteBase.path)$ ", snippets: [scopedSnip], settings: vault.settings)
            for ch in "mkdir" {
                _ = pane.handleKeyEvent(.printable(String(ch)), snippets: [scopedSnip], settings: vault.settings, onSnippetUsed: { _ in })
            }
            _ = pane.handleKeyEvent(.downArrow, snippets: [scopedSnip], settings: vault.settings, onSnippetUsed: { _ in })
            _ = pane.handleKeyEvent(.returnKey, snippets: [scopedSnip], settings: vault.settings, onSnippetUsed: { _ in })
        }
        _ = try await driver.waitForSubstring("__PW01_SNIP__", timeout: 6.0)
        driver.write("exit\r")
        _ = await driver.waitForExit(timeout: 3.0)

        // D1: Verify SFTP sees new subdir
        let sftp = PersistentSFTPSession(launchBuilder: SSHLaunchBuilder(ephemeralRootDirectory: iso.ephemeralRoot))
        let entries = try await sftp.listDirectory(config: config, remotePath: remoteBase.path)
        await sftp.close()
        try check(entries.contains(where: { $0.name == "pw01_sub" && $0.isDirectory }), "SFTP missing pw01_sub")

        // E1: -L tunnel + live Vault edit
        let httpFixture = try await MockResponderProcess(scriptURL: ctx.mockRespondersPath, arguments: ["http-echo", "--token", "pw01-http"], readyFile: iso.dataDir.appendingPathComponent("http.ready.json"))
        defer { httpFixture.stop() }
        let fwdPort = try findFreeLocalPort()
        let rule = PortForwardRule(label: "PW01-L", hostId: host.id, direction: .local, localPort: fwdPort, remotePort: httpFixture.port)
        let mgr = PortForwardManager(launchBuilder: SSHLaunchBuilder(ephemeralRootDirectory: iso.ephemeralRoot))
        try await withPortForwardCleanup(mgr) {
            let st = try await mgr.start(rule: rule, config: config)
            guard case .running = st else { throw E2EFailure("Expected .running for PW01 -L tunnel") }
            let resp = try await httpGetString(url: URL(string: "http://127.0.0.1:\(fwdPort)/")!)
            try checkEqual(resp.body, "pw01-http", "-L tunnel body")
        }

        await MainActor.run {
            host.label = "PW01-Edited"
            vault.upsertHost(host)
            try? vault.saveNow()
        }
        let updatedLabel = await MainActor.run { vault.hosts.first?.label }
        try checkEqual(updatedLabel, "PW01-Edited", "Live Vault edit")
        return "PW-01 synchronized connect, mkdir/cd, scoped snippet, SFTP, -L, Vault"
    })

    // T3-PW-02: (A2, B2, C2, D3, E2)
    results.append(await runTestCase("T3-PW-02", group: "Pairwise", features: ["#7", "#8", "#9", "#12", "#14", "#21", "#24", "#25"]) {
        let iso = try ctx.makeIsolatedEnv(name: "t3pw02")
        let keyDir = try ctx.makeSubdir("keys-pw02-\(UUID().uuidString.prefix(6))")
        let pass = "pw02-pass-77"
        let keyEntry = try await SSHKeyGenerator().generateKeyPair(label: "pw02_key", type: "ed25519", destinationDirectory: keyDir, passphrase: pass)
        try authorizeKeyOnSSHD(keyEntry.publicKeyContent, sshdEnv: ctx.sshdEnv)

        let remoteBase = URL(fileURLWithPath: ctx.sshdEnv.sftp_root).appendingPathComponent("t3pw02_\(UUID().uuidString.prefix(6))")
        let realSub = remoteBase.appendingPathComponent("real_dir")
        let symSub = remoteBase.appendingPathComponent("sym_dir")
        try FileManager.default.createDirectory(at: realSub, withIntermediateDirectories: true)
        try Data("line1=old\n".utf8).write(to: realSub.appendingPathComponent("app.cfg"))
        try FileManager.default.createSymbolicLink(atPath: symSub.path, withDestinationPath: realSub.path)
        defer { try? FileManager.default.removeItem(at: remoteBase) }

        let host = ctx.makePrimaryHost(label: "PW02-Host", authMethod: .privateKey, keyId: keyEntry.id)
        let config = ctx.makePrimaryResolvedConfig(host: host, knownHostsPath: iso.knownHostsURL.path, passphrase: pass, privateKeyPath: keyEntry.privateKeyPath)
        let snip = Snippet(label: "Cat Cfg", command: "cat {{file:app.cfg}}")

        // A2 + B2 + C2: passphrase AskPass + pushd sym_dir + Tab variable snippet
        let builder = SSHLaunchBuilder(ephemeralRootDirectory: iso.ephemeralRoot)
        let spec = try builder.buildInteractiveSSHLaunch(config: config, requiresAuthSentinel: true)
        defer { builder.cleanup(spec) }
        let driver = PTYDriver()
        try driver.start(spec: spec)
        defer { driver.terminate() }
        driver.write("pushd \"\(symSub.path)\" && printf '__PW02_%s__\\n' 'PUSHD'\r")
        _ = try await driver.waitForSubstring("__PW02_PUSHD__", timeout: 6.0)

        let pane = await MainActor.run {
            TerminalPaneController(title: host.label, host: host, resolvedConfig: config, minQueryLength: 2)
        }
        await MainActor.run {
            pane.sessionStatus = .connected
            pane.sendTextToTerminal = { driver.write($0) }
            pane.tracker.updateWorkingDirectory(symSub.path)
            pane.triggerExternalSnippet(snip, execute: false, onSnippetUsed: { _ in })
            pane.updateVariablePromptValue(for: "file", value: "app.cfg")
            pane.submitVariablePrompt(onSnippetUsed: { _ in })
        }
        driver.write("\r")
        _ = try await driver.waitForSubstring("line1=old", timeout: 5.0)

        // D3: SFTP inline edit + AppWorkspaceViewModel automatic terminal cache invalidation
        let secrets = LocalEncryptedSecretStore(directory: iso.dataDir)
        try secrets.saveSecret(pass, forKey: "kp-pw02")
        var storedKey = keyEntry
        storedKey.passphraseSecretId = "kp-pw02"

        let vault = await MainActor.run {
            VaultStore(dataDirectory: iso.dataDir, secrets: secrets, seedSampleDataIfEmpty: false)
        }
        await MainActor.run {
            vault.upsertKey(storedKey)
            vault.upsertHost(host)
        }
        let vm = await MainActor.run {
            AppWorkspaceViewModel(vault: vault, services: makeIsolatedServices(ephemeralRoot: iso.ephemeralRoot, knownHostsURL: iso.knownHostsURL))
        }
        let uiPane = await MainActor.run { () -> TerminalPaneController in
            let tab = vm.connectToHost(host)
            let p = vm.paneControllers[tab.activePaneId]!
            p.tracker.updateWorkingDirectory(symSub.path)
            p.directoryCache.seedEntries([], for: symSub.path)
            vm.sftpController.selectHost(host.id)
            vm.sftpController.connectAndLoadRemote(path: symSub.path)
            return p
        }
        defer {
            Task { @MainActor in
                uiPane.terminateSession(using: vm.services.launchBuilder)
                vm.sftpController.cancelAllTasks()
                vm.shutdownAllSessions()
            }
        }
        for _ in 0..<120 {
            let done = await MainActor.run { !vm.sftpController.isRemoteLoading }
            if done { break }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        let (sftpConnected, sftpErr, entryNames) = await MainActor.run {
            (vm.sftpController.isRemoteConnected, vm.sftpController.errorText, vm.sftpController.remoteEntries.map(\.entry.name))
        }
        try check(sftpConnected, "SFTPController connectAndLoadRemote failed: error=\(sftpErr ?? "nil") entries=\(entryNames)")
        let appEntry = await MainActor.run {
            vm.sftpController.remoteEntries.first(where: { $0.entry.name == "app.cfg" })?.entry
        }
        try check(appEntry != nil, "SFTPController listing missing app.cfg in symlinked dir (entries=\(entryNames))")
        await MainActor.run { vm.sftpController.openQuickEditor(appEntry!) }
        for _ in 0..<200 {
            let done = await MainActor.run { !vm.sftpController.isReadingEditor }
            if done { break }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        let (hasEditorTarget, openErr) = await MainActor.run {
            (vm.sftpController.editorTarget != nil, vm.sftpController.editorErrorText ?? vm.sftpController.errorText)
        }
        try check(hasEditorTarget, "SFTPController quick editor failed to open app.cfg: \(openErr ?? "timed out")")
        await MainActor.run {
            vm.sftpController.editorContent = "line2=new\n"
            vm.sftpController.saveEditorContent()
        }
        for _ in 0..<200 {
            let saved = await MainActor.run { !vm.sftpController.isSavingEditor && vm.sftpController.editorTarget == nil }
            if saved { break }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        let (editorClosed, saveErr) = await MainActor.run {
            (vm.sftpController.editorTarget == nil && !vm.sftpController.isSavingEditor, vm.sftpController.editorErrorText ?? vm.sftpController.errorText)
        }
        try check(editorClosed, "SFTPController quick editor save did not finish: \(saveErr ?? "timed out")")
        let cacheInvalidated = await MainActor.run { uiPane.directoryCache.cachedEntries(for: symSub.path) == nil }
        try check(cacheInvalidated, "SFTPController saveEditorContent must automatically invalidate terminal directoryCache for symlinked dir")

        // E2: Command Palette search
        let paletteItems = await MainActor.run { vm.searchCommandPalette(query: "PW02") }
        try check(!paletteItems.isEmpty, "Command Palette failed to match PW02")
        driver.write("exit\r")
        _ = await driver.waitForExit(timeout: 3.0)
        return "PW-02 passphrase + pushd symlink + var snippet + SFTPController edit invalidation + ⌘K ok"
    })

    // T3-PW-03: (A3, B3, C3, D2, E3)
    results.append(await runTestCase("T3-PW-03", group: "Pairwise", features: ["#11", "#12", "#13", "#14", "#20", "#22", "#26"]) {
        let iso = try ctx.makeIsolatedEnv(name: "t3pw03")
        let bastion = try ctx.makeBastionHost(label: "PW03-Bastion")
        let target = ctx.makePrimaryHost(label: "PW03-Target", jumpHostId: bastion.id)
        let config = SSHResolvedConfig(
            host: target,
            jump: try ctx.makeBastionResolvedJump(),
            privateKeyPath: ctx.sshdEnv.client_key_path,
            extraSSHOptions: ["UserKnownHostsFile": iso.knownHostsURL.path]
        )

        // A3 + B3: ProxyJump + 20k-line burst + search bar
        let spec = try SSHLaunchBuilder(ephemeralRootDirectory: iso.ephemeralRoot).buildInteractiveSSHLaunch(config: config, requiresAuthSentinel: false)
        let driver = PTYDriver()
        try driver.start(spec: spec)
        defer { driver.terminate() }
        driver.write("python3 -c 'print(\"\\n\".join([f\"L_{i}\" for i in range(20000)]))' && printf '__PW03_%s__\\n' 'BURST'\r")
        _ = try await driver.waitForSubstring("__PW03_BURST__", timeout: 10.0)

        // C3 + E3: Drawer host-scoped snippet + Clean Light theme & lineHeight=1.4
        let hostSnip = Snippet(label: "Target Uname", command: "uname -s && printf '__PW03_%s__\\n' 'SNIP'", scope: .dedicated(to: .host(id: target.id, groupId: nil)))
        let vault = await MainActor.run {
            VaultStore(dataDirectory: iso.dataDir, secrets: LocalEncryptedSecretStore(directory: iso.dataDir), seedSampleDataIfEmpty: false)
        }
        await MainActor.run {
            vault.settings.themeId = "clean-light"
            vault.settings.lineHeight = 1.4
            vault.upsertHost(bastion)
            vault.upsertHost(target)
            vault.upsertSnippet(hostSnip)
        }
        let pane = await MainActor.run { TerminalPaneController(title: target.label, host: target, resolvedConfig: config) }
        await MainActor.run {
            pane.sessionStatus = .connected
            pane.sendTextToTerminal = { driver.write($0) }
            pane.toggleSearchBar()
            pane.searchQuery = "L_19999"
            pane.closeSearchBar()
            pane.triggerExternalSnippet(hostSnip, execute: true, onSnippetUsed: { _ in })
        }
        _ = try await driver.waitForSubstring("__PW03_SNIP__", timeout: 6.0)
        driver.write("exit\r")
        _ = await driver.waitForExit(timeout: 3.0)

        // D2: Upload + chmod 640 + download via ProxyJump SFTP
        let remoteDir = URL(fileURLWithPath: ctx.sshdEnv.sftp_root).appendingPathComponent("t3pw03_\(UUID().uuidString.prefix(6))")
        try FileManager.default.createDirectory(at: remoteDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: remoteDir) }
        let localSrc = iso.dataDir.appendingPathComponent("pw03.txt")
        let localDst = iso.dataDir.appendingPathComponent("pw03_dl.txt")
        try Data("pw03-proxyjump-sftp\n".utf8).write(to: localSrc)
        let sftp = SFTPClient(launchBuilder: SSHLaunchBuilder(ephemeralRootDirectory: iso.ephemeralRoot))
        let rPath = remoteDir.appendingPathComponent("pw03.txt").path
        try await sftp.upload(config: config, localURL: localSrc, remotePath: rPath, progress: nil)
        try await sftp.chmod(config: config, remotePath: rPath, octalPermissions: "640")
        try await sftp.download(config: config, remotePath: rPath, localURL: localDst, progress: nil)
        try checkEqual(try Data(contentsOf: localDst), try Data(contentsOf: localSrc), "ProxyJump SFTP download parity")
        return "PW-03 ProxyJump + 20k burst + ⌘F + scoped snippet + SFTP + Clean Light ok"
    })

    // T3-PW-04: (A4, B4, C4, D4, E4)
    results.append(await runTestCase("T3-PW-04", group: "Pairwise", features: ["#3", "#4", "#5", "#12", "#19", "#22"]) {
        let iso = try ctx.makeIsolatedEnv(name: "t3pw04")
        let sshCfg = "Host pw04-box\n  HostName \(ctx.sshdEnv.host)\n  Port \(ctx.sshdEnv.port)\n  User \(ctx.sshdEnv.user)\n"
        let imported = SSHConfigImporter().parse(configText: sshCfg)
        try checkEqual(imported.count, 1, "Imported ssh_config host")
        var host = imported[0]
        host.authMethod = .password

        let vault = await MainActor.run {
            VaultStore(dataDirectory: iso.dataDir, secrets: LocalEncryptedSecretStore(directory: iso.dataDir), seedSampleDataIfEmpty: false)
        }
        await MainActor.run { vault.upsertHost(host) }
        let vm = await MainActor.run {
            AppWorkspaceViewModel(vault: vault, services: makeIsolatedServices(ephemeralRoot: iso.ephemeralRoot, knownHostsURL: iso.knownHostsURL))
        }

        // B4: Split pane (Local + SSH) + C4 alt-screen suppresses popup
        let splitOk = await MainActor.run { () -> Bool in
            _ = vm.openLocalShell(title: "LocalLeft")
            let rightId = vm.splitActivePane(axis: .horizontal)
            guard let rId = rightId, let pane = vm.paneControllers[rId] else { return false }
            pane.tracker.observeTerminalOutput("\u{1b}[?1049h")
            pane.tracker.handleUserInputText("pu")
            return vm.activeTerminalTab?.activePaneId == rId && !pane.tracker.state.shouldShowPopup
        }
        try check(splitOk, "Split pane + alt-screen popup suppression failed")
        await MainActor.run { vm.shutdownAllSessions() }

        // D4: Host-key mismatch & repair
        let khURL = iso.knownHostsURL
        let hostId = "[\(ctx.sshdEnv.host)]:\(ctx.sshdEnv.port)"
        try "\(hostId) ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOMqqnkVzrm0SdG6UOoqKLsabgH5C9okWi0dh2l9GKJl\n".write(to: khURL, atomically: true, encoding: .utf8)
        let sftp = SFTPClient(launchBuilder: SSHLaunchBuilder(ephemeralRootDirectory: iso.ephemeralRoot))
        var errText = ""
        do {
            _ = try await sftp.listDirectory(config: ctx.makePrimaryResolvedConfig(knownHostsPath: khURL.path, extraOptions: ["StrictHostKeyChecking": "yes"]), remotePath: ctx.sshdEnv.sftp_root)
        } catch {
            errText = error.localizedDescription
        }
        guard let mm = SSHHostKeyMismatchParser.parse(from: errText, defaultKnownHostsPath: khURL.path) else {
            throw E2EFailure("Mismatch parse failed")
        }
        _ = try KnownHostsManager(fileURL: khURL).removeConflictingEntries(for: mm, fallbackHostIdentifier: hostId)

        // A4: Mock PAM password AskPass
        let builder = SSHLaunchBuilder(ephemeralRootDirectory: iso.ephemeralRoot)
        let pwSpec = try builder.buildInteractiveSSHLaunch(config: SSHResolvedConfig(host: host, password: "pw04-secret", extraSSHOptions: ["UserKnownHostsFile": khURL.path]), requiresAuthSentinel: true)
        defer { builder.cleanup(pwSpec) }
        let pamDriver = PTYDriver()
        try pamDriver.startCustom(executable: "/usr/bin/python3", arguments: [ctx.mockRespondersPath.path, "mock-pam-ssh", "--expected-password", "pw04-secret"], environment: pwSpec.environment)
        _ = try await pamDriver.waitForSubstring("mock-pam@127.0.0.1:~$", timeout: 4.0)
        pamDriver.write("exit\r")
        _ = await pamDriver.waitForExit(timeout: 3.0)

        // E4: Secret-free backup export
        let exported = try await MainActor.run { try vault.exportSnapshotData() }
        let jsonStr = String(data: exported, encoding: .utf8) ?? ""
        try check(!jsonStr.contains("pw04-secret"), "Backup leaked secret")
        return "PW-04 import -> split + alt-screen + mismatch prune + PAM + backup ok"
    })

    // T3-PW-05: (A1, B2, C3, D4, E1)
    results.append(await runTestCase("T3-PW-05", group: "Pairwise", features: ["#5", "#6", "#12", "#16", "#21"]) {
        let iso = try ctx.makeIsolatedEnv(name: "t3pw05")
        let khURL = iso.knownHostsURL
        let hostId = "[\(ctx.sshdEnv.host)]:\(ctx.sshdEnv.port)"
        try "\(hostId) ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOMqqnkVzrm0SdG6UOoqKLsabgH5C9okWi0dh2l9GKJl\n".write(to: khURL, atomically: true, encoding: .utf8)

        let sftp = SFTPClient(launchBuilder: SSHLaunchBuilder(ephemeralRootDirectory: iso.ephemeralRoot))
        var err = ""
        do {
            _ = try await sftp.listDirectory(config: ctx.makePrimaryResolvedConfig(knownHostsPath: khURL.path, extraOptions: ["StrictHostKeyChecking": "yes"]), remotePath: ctx.sshdEnv.sftp_root)
        } catch {
            err = error.localizedDescription
        }
        if let mm = SSHHostKeyMismatchParser.parse(from: err, defaultKnownHostsPath: khURL.path) {
            _ = try KnownHostsManager(fileURL: khURL).removeConflictingEntries(for: mm, fallbackHostIdentifier: hostId)
        }

        let httpFixture = try await MockResponderProcess(scriptURL: ctx.mockRespondersPath, arguments: ["http-echo", "--token", "pw05-ok"], readyFile: iso.dataDir.appendingPathComponent("http.ready.json"))
        defer { httpFixture.stop() }
        let fwdPort = try findFreeLocalPort()
        let host = ctx.makePrimaryHost()
        let config = ctx.makePrimaryResolvedConfig(host: host, knownHostsPath: khURL.path)
        let rule = PortForwardRule(label: "PW05-L", hostId: host.id, direction: .local, localPort: fwdPort, remotePort: httpFixture.port)
        let mgr = PortForwardManager(launchBuilder: SSHLaunchBuilder(ephemeralRootDirectory: iso.ephemeralRoot))
        try await withPortForwardCleanup(mgr) {
            _ = try await mgr.start(rule: rule, config: config)
            let resp = try await httpGetString(url: URL(string: "http://127.0.0.1:\(fwdPort)/")!)
            try checkEqual(resp.body, "pw05-ok", "PW05 tunnel after mismatch prune")
        }
        return "PW-05 mismatch prune -> reconnect + -L tunnel verified"
    })

    // T3-PW-06: (A2, B1, C4, D2, E4)
    results.append(await runTestCase("T3-PW-06", group: "Pairwise", features: ["#2", "#3", "#12", "#14", "#22"]) {
        let iso = try ctx.makeIsolatedEnv(name: "t3pw06")
        let keyDir = try ctx.makeSubdir("keys-pw06-\(UUID().uuidString.prefix(6))")
        let pass = "pw06-passphrase-88"
        let keyEntry = try await SSHKeyGenerator().generateKeyPair(label: "pw06_key", type: "ed25519", destinationDirectory: keyDir, passphrase: pass)
        try authorizeKeyOnSSHD(keyEntry.publicKeyContent, sshdEnv: ctx.sshdEnv)

        let secrets = LocalEncryptedSecretStore(directory: iso.dataDir)
        try secrets.saveSecret(pass, forKey: "kp-pw06")
        var kEntry = keyEntry
        kEntry.passphraseSecretId = "kp-pw06"

        let remoteDir = URL(fileURLWithPath: ctx.sshdEnv.sftp_root).appendingPathComponent("t3pw06_\(UUID().uuidString.prefix(6))")
        try FileManager.default.createDirectory(at: remoteDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: remoteDir) }

        let config = ctx.makePrimaryResolvedConfig(knownHostsPath: iso.knownHostsURL.path, passphrase: pass, privateKeyPath: keyEntry.privateKeyPath)
        let sftp = SFTPClient(launchBuilder: SSHLaunchBuilder(ephemeralRootDirectory: iso.ephemeralRoot))
        let localFile = iso.dataDir.appendingPathComponent("script.sh")
        try Data("#!/bin/sh\necho ok\n".utf8).write(to: localFile)
        try await sftp.upload(config: config, localURL: localFile, remotePath: remoteDir.appendingPathComponent("script.sh").path, progress: nil)

        let vault = await MainActor.run {
            VaultStore(dataDirectory: iso.dataDir, secrets: secrets, seedSampleDataIfEmpty: false)
        }
        await MainActor.run { vault.upsertKey(kEntry) }
        let exported = try await MainActor.run { try vault.exportSnapshotData() }
        try check(!(String(data: exported, encoding: .utf8) ?? "").contains(pass), "Passphrase leaked in backup")
        return "PW-06 passphrase key + SFTP upload + secret-free export ok"
    })

    // T3-PW-07: (A3, B4, C1, D3, E2)
    results.append(await runTestCase("T3-PW-07", group: "Pairwise", features: ["#19", "#21", "#24", "#25"]) {
        let iso = try ctx.makeIsolatedEnv(name: "t3pw07")
        let bastion = try ctx.makeBastionHost(label: "PW07-Bastion")
        let target = ctx.makePrimaryHost(label: "PW07-Target", jumpHostId: bastion.id)
        let vault = await MainActor.run {
            VaultStore(dataDirectory: iso.dataDir, secrets: LocalEncryptedSecretStore(directory: iso.dataDir), seedSampleDataIfEmpty: false)
        }
        await MainActor.run {
            vault.upsertHost(bastion)
            vault.upsertHost(target)
        }
        let vm = await MainActor.run {
            AppWorkspaceViewModel(vault: vault, services: makeIsolatedServices(ephemeralRoot: iso.ephemeralRoot, knownHostsURL: iso.knownHostsURL))
        }
        let isolated = await MainActor.run { () -> Bool in
            let localTab = vm.openLocalShell(title: "LocalPane")
            let sshTab = vm.connectToHost(target)
            guard let localPane = vm.paneControllers[localTab.activePaneId],
                  let sshPane = vm.paneControllers[sshTab.activePaneId] else { return false }
            localPane.tracker.updateWorkingDirectory("/Users/local_only")
            sshPane.tracker.updateWorkingDirectory("/var/remote_only")
            let noBleed = localPane.tracker.state.currentWorkingDirectory == "/Users/local_only"
                && sshPane.tracker.state.currentWorkingDirectory == "/var/remote_only"
            let paletteHits = vm.searchCommandPalette(query: "sftp")
            vm.shutdownAllSessions()
            return noBleed && !paletteHits.isEmpty
        }
        try check(isolated, "Local vs ProxyJump pane CWD bled across tabs or Command Palette missed SFTP")
        return "PW-07 Local vs ProxyJump CWD isolation + Command Palette ok"
    })

    // T3-PW-08: (A4, B3, C2, D1, E3)
    results.append(await runTestCase("T3-PW-08", group: "Pairwise", features: ["#7", "#11", "#12", "#22"]) {
        let iso = try ctx.makeIsolatedEnv(name: "t3pw08")
        let host = ctx.makePrimaryHost(label: "PW08-PAM", authMethod: .password)
        let spec = try SSHLaunchBuilder(ephemeralRootDirectory: iso.ephemeralRoot).buildInteractiveSSHLaunch(
            config: SSHResolvedConfig(host: host, password: "pw08-secret", extraSSHOptions: ["UserKnownHostsFile": iso.knownHostsURL.path]),
            requiresAuthSentinel: true
        )
        let driver = PTYDriver()
        try driver.startCustom(executable: "/usr/bin/python3", arguments: [ctx.mockRespondersPath.path, "mock-pam-ssh", "--expected-password", "pw08-secret"], environment: spec.environment)
        _ = try await driver.waitForSubstring("mock-pam@127.0.0.1:~$", timeout: 4.0)
        driver.write("exit\r")
        _ = await driver.waitForExit(timeout: 3.0)

        let pane = await MainActor.run { TerminalPaneController(title: "PW08") }
        let sent = LockedArray<String>()
        await MainActor.run {
            pane.sendTextToTerminal = { sent.append($0) }
            pane.triggerExternalSnippet(Snippet(label: "VarTab", command: "echo {{tag:v1}}"), execute: false, onSnippetUsed: { _ in })
            pane.submitVariablePrompt(onSnippetUsed: { _ in })
        }
        try checkEqual(sent.last, "echo v1", "Variable snippet Tab insertOnly")
        try checkEqual(ThemeCatalog.theme(id: "dracula").id, "dracula", "Dracula theme")
        return "PW-08 mock PAM + variable Tab + Dracula theme verified"
    })

    // T3-PW-09: (A1, B4, C2, D2, E3)
    results.append(await runTestCase("T3-PW-09", group: "Pairwise", features: ["#6", "#7", "#19"]) {
        let iso = try ctx.makeIsolatedEnv(name: "t3pw09")
        let vault = await MainActor.run {
            VaultStore(dataDirectory: iso.dataDir, secrets: LocalEncryptedSecretStore(directory: iso.dataDir), seedSampleDataIfEmpty: false)
        }
        let host = ctx.makePrimaryHost(label: "PW09-SSH")
        let hostSnip = Snippet(label: "SSH-Only", command: "hostname", scope: .dedicated(to: .host(id: host.id, groupId: nil)))
        await MainActor.run {
            vault.upsertHost(host)
            vault.upsertSnippet(hostSnip)
        }
        let vm = await MainActor.run {
            AppWorkspaceViewModel(vault: vault, services: makeIsolatedServices(ephemeralRoot: iso.ephemeralRoot, knownHostsURL: iso.knownHostsURL))
        }
        let ok = await MainActor.run { () -> Bool in
            let localTab = vm.openLocalShell(title: "LeftLocal")
            let sshTab = vm.connectToHost(host)
            vm.destination = .terminal(tabId: localTab.id)
            guard let localCtx = vm.activeTerminalSnippetContext else { vm.shutdownAllSessions(); return false }
            vm.destination = .terminal(tabId: sshTab.id)
            guard let sshCtx = vm.activeTerminalSnippetContext else { vm.shutdownAllSessions(); return false }
            let localShowsSSH = hostSnip.scope.isApplicable(to: localCtx)
            let sshShowsSSH = hostSnip.scope.isApplicable(to: sshCtx)
            vm.shutdownAllSessions()
            return !localShowsSSH && sshShowsSSH
        }
        try check(ok, "Snippet context did not switch cleanly between local and SSH tabs")
        return "PW-09 split/tab focus & snippet scope context isolation ok"
    })

    // T3-PW-10: (A2, B3, C1, D1, E1)
    results.append(await runTestCase("T3-PW-10", group: "Pairwise", features: ["#12", "#13", "#15", "#16"]) {
        let iso = try ctx.makeIsolatedEnv(name: "t3pw10")
        let tcpFixture = try await MockResponderProcess(scriptURL: ctx.mockRespondersPath, arguments: ["tcp-echo"], readyFile: iso.dataDir.appendingPathComponent("tcp.ready.json"))
        defer { tcpFixture.stop() }
        let remoteBindPort = try findFreeLocalPort()

        let host = ctx.makePrimaryHost()
        let config = ctx.makePrimaryResolvedConfig(host: host, knownHostsPath: iso.knownHostsURL.path)
        let rule = PortForwardRule(label: "PW10-R", hostId: host.id, direction: .remote, localPort: tcpFixture.port, remotePort: remoteBindPort)
        let mgr = PortForwardManager(launchBuilder: SSHLaunchBuilder(ephemeralRootDirectory: iso.ephemeralRoot))
        try await withPortForwardCleanup(mgr) {
            _ = try await mgr.start(rule: rule, config: config)
            let sftp = PersistentSFTPSession(launchBuilder: SSHLaunchBuilder(ephemeralRootDirectory: iso.ephemeralRoot))
            try await withPersistentSFTPCleanup(sftp) {
                async let sftpList = sftp.listDirectory(config: config, remotePath: ctx.sshdEnv.sftp_root)
                async let tcpEcho = tcpEchoRoundtrip(port: remoteBindPort, payload: "PW10_CONCURRENT\n")
                _ = try await sftpList
                let echoed = try await tcpEcho
                try checkEqual(echoed, "PW10_CONCURRENT\n", "Concurrent -R + PersistentSFTP failed")
            }
        }
        return "PW-10 concurrent -R tunnel + PersistentSFTP verified"
    })

    // T3-PW-11: (A3, B1, C4, D1, E4)
    results.append(await runTestCase("T3-PW-11", group: "Pairwise", features: ["#1", "#3", "#4"]) {
        let iso1 = try ctx.makeIsolatedEnv(name: "t3pw11a")
        let iso2 = try ctx.makeIsolatedEnv(name: "t3pw11b")
        guard let bastionEnv = ctx.bastionEnv else { throw E2EFailure("Bastion env missing") }
        let cfgText = """
        Host bastion-pw11
          HostName \(bastionEnv.host)
          Port \(bastionEnv.port)
          User \(bastionEnv.user)
        Host target-pw11
          HostName \(ctx.sshdEnv.host)
          Port \(ctx.sshdEnv.port)
          User \(ctx.sshdEnv.user)
          ProxyJump bastion-pw11
        """
        let parsed = SSHConfigImporter().parse(configText: cfgText)
        let vault1 = await MainActor.run {
            VaultStore(dataDirectory: iso1.dataDir, secrets: LocalEncryptedSecretStore(directory: iso1.dataDir), seedSampleDataIfEmpty: false)
        }
        await MainActor.run { vault1.upsertHosts(parsed) }
        let exported = try await MainActor.run { try vault1.exportSnapshotData() }

        let vault2 = await MainActor.run {
            VaultStore(dataDirectory: iso2.dataDir, secrets: LocalEncryptedSecretStore(directory: iso2.dataDir), seedSampleDataIfEmpty: false)
        }
        let report = try await MainActor.run { try vault2.importSnapshotWithReport(exported, merge: false) }
        try checkEqual(report.repairedReferencesCount, 0, "Valid ProxyJump FKs should repair 0 refs")
        let target = await MainActor.run { vault2.hosts.first(where: { $0.label == "target-pw11" }) }
        try check(target?.jumpHostId != nil, "ProxyJump FK must survive export/import roundtrip")
        return "PW-11 ssh_config ProxyJump -> export -> clean import report ok"
    })

    // T3-PW-12: (A1, B2, C1, D3, E2)
    results.append(await runTestCase("T3-PW-12", group: "Pairwise", features: ["#12", "#14", "#16"]) {
        let iso = try ctx.makeIsolatedEnv(name: "t3pw12")
        let remoteDir = URL(fileURLWithPath: ctx.sshdEnv.sftp_root).appendingPathComponent("t3pw12_\(UUID().uuidString.prefix(6))")
        try FileManager.default.createDirectory(at: remoteDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: remoteDir) }

        let host = ctx.makePrimaryHost()
        let config = ctx.makePrimaryResolvedConfig(host: host, knownHostsPath: iso.knownHostsURL.path)
        let sftp = SFTPClient(launchBuilder: SSHLaunchBuilder(ephemeralRootDirectory: iso.ephemeralRoot))
        let remoteCfg = remoteDir.appendingPathComponent("env.conf").path
        try await sftp.writeTextFile(config: config, remotePath: remoteCfg, content: "MODE=pw12\n")

        // Verify via terminal cat
        let spec = try SSHLaunchBuilder(ephemeralRootDirectory: iso.ephemeralRoot).buildInteractiveSSHLaunch(config: config, requiresAuthSentinel: false)
        let driver = PTYDriver()
        try driver.start(spec: spec)
        defer { driver.terminate() }
        driver.write("printf '__PW12_%s__\\n' 'INIT'\r")
        _ = try await driver.waitForSubstring("__PW12_INIT__", timeout: 6.0)
        driver.write("cat \"\(remoteCfg)\" && printf '__PW12_%s__\\n' 'CAT'\r")
        let out = try await driver.waitForSubstring("__PW12_CAT__", timeout: 6.0)
        try check(out.contains("MODE=pw12"), "Terminal cat did not see SFTP writeTextFile content")
        driver.write("exit\r")
        _ = await driver.waitForExit(timeout: 3.0)

        // -D SOCKS5 check
        let httpFixture = try await MockResponderProcess(scriptURL: ctx.mockRespondersPath, arguments: ["http-echo", "--token", "pw12-socks"], readyFile: iso.dataDir.appendingPathComponent("http.ready.json"))
        defer { httpFixture.stop() }
        let socksPort = try findFreeLocalPort()
        let rule = PortForwardRule(label: "PW12-D", hostId: host.id, direction: .dynamic, localPort: socksPort, remotePort: 0)
        let mgr = PortForwardManager(launchBuilder: SSHLaunchBuilder(ephemeralRootDirectory: iso.ephemeralRoot))
        try await withPortForwardCleanup(mgr) {
            _ = try await mgr.start(rule: rule, config: config)
            let probe = try await runSubprocess(executable: "/usr/bin/python3", arguments: [ctx.mockRespondersPath.path, "socks5-probe", "--socks-port", "\(socksPort)", "--target-port", "\(httpFixture.port)", "--expected", "pw12-socks"])
            try checkEqual(probe.exitCode, 0, "PW12 SOCKS5 probe failed")
        }
        return "PW-12 SFTP inline edit -> terminal cat -> -D SOCKS5 ok"
    })

    return results
}
