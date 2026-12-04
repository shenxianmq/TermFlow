import AppKit
import Foundation
import SwiftUI
import TermFlowCore
import TermFlowEngine
import TermFlowUI

public func runTier4Workloads(ctx: E2EContext) async -> [TestCaseResult] {
    var results: [TestCaseResult] = []

    // T4-WL-01: Zero-to-Prod Service Bootstrap & Deploy
    results.append(await runTestCase("T4-WL-01", group: "Workload", features: ["#1", "#2", "#4", "#6", "#7", "#8", "#12", "#14", "#16", "#19", "#25"]) {
        guard let bastionEnv = ctx.bastionEnv else { throw E2EFailure("Bastion env required") }
        let iso = try ctx.makeIsolatedEnv(name: "t4wl01")
        let workDir = try ctx.makeSubdir("wl01-\(UUID().uuidString.prefix(6))")
        let keyDir = workDir.appendingPathComponent("keys")

        // 1. Import ssh_config with Bastion + App Host (ProxyJump)
        let cfgURL = workDir.appendingPathComponent("ssh_config")
        let cfgText = """
        Host wl01-bastion
          HostName \(bastionEnv.host)
          Port \(bastionEnv.port)
          User \(bastionEnv.user)

        Host wl01-app
          HostName \(ctx.sshdEnv.host)
          Port \(ctx.sshdEnv.port)
          User \(ctx.sshdEnv.user)
          ProxyJump wl01-bastion
        """
        try cfgText.write(to: cfgURL, atomically: true, encoding: .utf8)
        let imported = try SSHConfigImporter().importFromFile(at: cfgURL)
        try checkEqual(imported.count, 2, "Imported hosts count")
        guard let bastion = imported.first(where: { $0.label == "wl01-bastion" }),
              var appHost = imported.first(where: { $0.label == "wl01-app" }) else {
            throw E2EFailure("Missing bastion/app host after import")
        }

        // 2. Generate Ed25519 key with passphrase and authorize on sshd
        let pass = "wl01-deploy-pass"
        let keyGen = SSHKeyGenerator()
        var keyEntry = try await keyGen.generateKeyPair(label: "wl01_deploy", type: "ed25519", destinationDirectory: keyDir, passphrase: pass)
        keyEntry.passphraseSecretId = "kp-wl01"
        try authorizeKeyOnSSHD(keyEntry.publicKeyContent, sshdEnv: ctx.sshdEnv)
        let secrets = LocalEncryptedSecretStore(directory: iso.dataDir)
        try secrets.saveSecret(pass, forKey: "kp-wl01")
        appHost.authMethod = .privateKey
        appHost.keyId = keyEntry.id

        let vault = await MainActor.run {
            VaultStore(dataDirectory: iso.dataDir, secrets: secrets, seedSampleDataIfEmpty: false)
        }
        await MainActor.run {
            vault.upsertHost(bastion)
            vault.upsertHost(appHost)
            vault.upsertKey(keyEntry)
            try? vault.saveNow()
        }

        // 3. Connect to App Host via Bastion -> verify sentinel & prompt
        let config = SSHResolvedConfig(
            host: appHost,
            jump: SSHJumpConfig(host: bastion, privateKeyPath: bastionEnv.client_key_path),
            privateKeyPath: keyEntry.privateKeyPath,
            passphrase: try secrets.loadSecret(forKey: "kp-wl01"),
            extraSSHOptions: ["UserKnownHostsFile": iso.knownHostsURL.path]
        )
        let builder = SSHLaunchBuilder(ephemeralRootDirectory: iso.ephemeralRoot)
        let spec = try builder.buildInteractiveSSHLaunch(config: config, requiresAuthSentinel: true)
        defer { builder.cleanup(spec) }

        let driver = PTYDriver()
        try driver.start(spec: spec)
        defer { driver.terminate() }
        if let sentinel = spec.authSentinelPath {
            let deadline = Date().addingTimeInterval(8.0)
            while !FileManager.default.fileExists(atPath: sentinel) && Date() < deadline {
                try await Task.sleep(nanoseconds: 25_000_000)
            }
            try check(FileManager.default.fileExists(atPath: sentinel), "ProxyJump auth sentinel missing")
        }

        // 4. mkdir -p deploy/v1 && cd deploy/v1
        let deployDir = URL(fileURLWithPath: ctx.sshdEnv.sftp_root).appendingPathComponent("wl01_deploy_\(UUID().uuidString.prefix(6))/v1")
        defer { try? FileManager.default.removeItem(at: deployDir.deletingLastPathComponent()) }
        let history = CommandHistoryStore(dataDirectory: iso.dataDir)
        let cmdMkdir = "mkdir -p \"\(deployDir.path)\" && cd \"\(deployDir.path)\" && printf '__WL01_DIR__:%s\\n' \"$(pwd)\""
        driver.write(cmdMkdir + "\r")
        _ = try await driver.waitForSubstring("__WL01_DIR__:\(deployDir.path)", timeout: 6.0)
        history.record(rawCommand: cmdMkdir, hostId: appHost.id)

        // 5. Variable snippet Tab edit then execute
        let snip = Snippet(label: "Docker Pull", command: "printf 'DP_%s\\n' '{{image:python:3.12-slim}}'")
        let pane = await MainActor.run { TerminalPaneController(title: appHost.label, host: appHost, resolvedConfig: config) }
        await MainActor.run {
            pane.sessionStatus = .connected
            pane.sendTextToTerminal = { driver.write($0) }
            pane.triggerExternalSnippet(snip, execute: true, onSnippetUsed: { _ in })
            pane.updateVariablePromptValue(for: "image", value: "nginx:alpine")
            pane.submitVariablePrompt(onSnippetUsed: { _ in })
        }
        _ = try await driver.waitForSubstring("DP_nginx:alpine", timeout: 5.0)
        driver.write("exit\r")
        _ = await driver.waitForExit(timeout: 3.0)

        // 6. SFTP upload app.env -> inline edit port -> chmod 600
        let localEnv = workDir.appendingPathComponent("app.env")
        try Data("PORT=8080\nENV=prod\n".utf8).write(to: localEnv)
        let sftp = SFTPClient(launchBuilder: builder)
        let remoteEnv = deployDir.appendingPathComponent("app.env").path
        try await sftp.upload(config: config, localURL: localEnv, remotePath: remoteEnv, progress: nil)
        let readEnv = try await sftp.readTextFile(config: config, remotePath: remoteEnv, maxBytes: 64_000)
        try await sftp.writeTextFile(config: config, remotePath: remoteEnv, content: readEnv.replacingOccurrences(of: "PORT=8080", with: "PORT=9090"))
        try await sftp.chmod(config: config, remotePath: remoteEnv, octalPermissions: "600")
        let entries = try await sftp.listDirectory(config: config, remotePath: deployDir.path)
        let envEntry = entries.first(where: { $0.name == "app.env" })
        try check(envEntry?.permissions.hasPrefix("-rw-------") == true, "app.env must have 0600 permissions")

        // 7. -L tunnel health check HTTP 200
        let httpFixture = try await MockResponderProcess(scriptURL: ctx.mockRespondersPath, arguments: ["http-echo", "--token", "wl01-health-200"], readyFile: iso.dataDir.appendingPathComponent("http.ready.json"))
        defer { httpFixture.stop() }
        let fwdPort = try findFreeLocalPort()
        let rule = PortForwardRule(label: "Health", hostId: appHost.id, direction: .local, localPort: fwdPort, remotePort: httpFixture.port)
        let mgr = PortForwardManager(launchBuilder: builder)
        _ = try await mgr.start(rule: rule, config: config)
        let resp = try await httpGetString(url: URL(string: "http://127.0.0.1:\(fwdPort)/")!)
        try check(resp.statusCode == 200 && resp.body == "wl01-health-200", "-L health check failed")
        await mgr.stopAll()
        history.flushForTesting()
        try check(!history.commands(for: appHost.id).isEmpty, "command-history.json must record host commands")
        return "T4-WL-01 zero-to-prod 7-step bootstrap completed"
    })

    // T4-WL-02: Production Incident Triage & Log Investigation
    results.append(await runTestCase("T4-WL-02", group: "Workload", features: ["#3", "#7", "#13", "#14", "#19", "#20", "#22"]) {
        let iso = try ctx.makeIsolatedEnv(name: "t4wl02")
        let remoteDir = URL(fileURLWithPath: ctx.sshdEnv.sftp_root).appendingPathComponent("wl02_\(UUID().uuidString.prefix(6))")
        try FileManager.default.createDirectory(at: remoteDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: remoteDir) }

        let vault = await MainActor.run {
            VaultStore(dataDirectory: iso.dataDir, secrets: LocalEncryptedSecretStore(directory: iso.dataDir), seedSampleDataIfEmpty: false)
        }
        let host = ctx.makePrimaryHost(label: "WL02-Incident", authMethod: .password, passwordSecretId: "pw-wl02")
        let secrets = LocalEncryptedSecretStore(directory: iso.dataDir)
        try secrets.saveSecret("wl02-top-secret", forKey: "pw-wl02")
        await MainActor.run { vault.upsertHost(host) }

        let vm = await MainActor.run {
            AppWorkspaceViewModel(vault: vault, services: makeIsolatedServices(ephemeralRoot: iso.ephemeralRoot, knownHostsURL: iso.knownHostsURL))
        }
        let splitOk = await MainActor.run { () -> Bool in
            _ = vm.openLocalShell(title: "LocalTriage")
            return vm.splitActivePane(axis: .horizontal) != nil
        }
        try check(splitOk, "Failed to split pane")
        await MainActor.run { vm.shutdownAllSessions() }

        // SSH PTY 30,000-line log stream with FATAL_ERR + alt-screen suppression & recovery
        let config = ctx.makePrimaryResolvedConfig(host: host, knownHostsPath: iso.knownHostsURL.path)
        let builder = SSHLaunchBuilder(ephemeralRootDirectory: iso.ephemeralRoot)
        let spec = try builder.buildInteractiveSSHLaunch(config: config, requiresAuthSentinel: false)
        defer { builder.cleanup(spec) }

        let driver = PTYDriver()
        try driver.start(spec: spec)
        defer { driver.terminate() }
        let logFile = remoteDir.appendingPathComponent("app.log").path
        driver.write("python3 -c 'f=open(\"\(logFile)\",\"w\"); [f.write((\"FATAL_ERR\\n\" if i==15000 else f\"INFO line {i}\\n\")) for i in range(30000)]; f.close(); print(open(\"\(logFile)\").read())' && printf '__WL02_LOG_%s__\\n' 'DONE'\r")
        let out = try await driver.waitForSubstring("__WL02_LOG_DONE__", timeout: 10.0)
        try check(out.contains("FATAL_ERR"), "30k-line log stream missing FATAL_ERR")
        driver.write("exit\r")
        _ = await driver.waitForExit(timeout: 3.0)

        let pane = await MainActor.run { TerminalPaneController(title: "WL02", minQueryLength: 2) }
        let snippets = [Snippet(label: "Docker Pull", command: "docker pull python:3.12-slim")]
        await MainActor.run {
            pane.toggleSearchBar()
            pane.searchQuery = "FATAL_ERR"
            pane.closeSearchBar()
            // Alt-screen suppress
            pane.observeTerminalOutput("\u{1b}[?1049h", snippets: snippets, settings: vault.settings)
            _ = pane.handleKeyEvent(.printable("p"), snippets: snippets, settings: vault.settings, onSnippetUsed: { _ in })
            _ = pane.handleKeyEvent(.printable("u"), snippets: snippets, settings: vault.settings, onSnippetUsed: { _ in })
        }
        let suppressed = await MainActor.run { !pane.isPopoverVisible }
        try check(suppressed, "Alt-screen must suppress popup")
        await MainActor.run {
            pane.observeTerminalOutput("\u{1b}[?1049luser@host:~$ ", snippets: snippets, settings: vault.settings)
            _ = pane.handleKeyEvent(.printable("p"), snippets: snippets, settings: vault.settings, onSnippetUsed: { _ in })
            _ = pane.handleKeyEvent(.printable("u"), snippets: snippets, settings: vault.settings, onSnippetUsed: { _ in })
        }
        let recovered = await MainActor.run { pane.isPopoverVisible }
        try check(recovered, "Exiting alt-screen must recover popup")

        // SFTP download SHA-256 parity
        let dlLog = iso.dataDir.appendingPathComponent("downloaded_app.log")
        let sftp = SFTPClient(launchBuilder: builder)
        try await sftp.download(config: config, remotePath: logFile, localURL: dlLog, progress: nil)
        let origHash = sha256Hex(of: try Data(contentsOf: URL(fileURLWithPath: logFile)))
        let dlHash = sha256Hex(of: try Data(contentsOf: dlLog))
        try checkEqual(dlHash, origHash, "SFTP downloaded log SHA-256 parity")

        let exported = try await MainActor.run { try vault.exportSnapshotData() }
        try check(!(String(data: exported, encoding: .utf8) ?? "").contains("wl02-top-secret"), "Exported backup leaked secret")
        return "T4-WL-02 30k-line triage, alt-screen, SFTP SHA-256 parity & backup ok"
    })

    // T4-WL-03: Multi-Environment DevOps Snippet Workflow
    results.append(await runTestCase("T4-WL-03", group: "Workload", features: ["#1", "#4", "#6", "#7", "#22", "#26"]) {
        let iso = try ctx.makeIsolatedEnv(name: "t4wl03")
        let termiusFile = iso.dataDir.appendingPathComponent("termius_wl03.json")
        var snipList: [[String: Any]] = []
        for i in 1...10 {
            snipList.append(["label": "Snip \(i)", "script": "echo env={{env:staging}} item=\(i)", "category": i <= 5 ? "Docker" : "Git"])
        }
        let payload: [String: Any] = [
            "groups": [["id": "g-prod", "label": "Prod"], ["id": "g-stg", "label": "Staging"]],
            "hosts": [
                ["label": "ProdNode", "address": "10.10.0.1", "username": "ops", "group": "g-prod"],
                ["label": "StagingNode", "address": "10.10.0.2", "username": "ops", "group": "g-stg"]
            ],
            "snippets": snipList
        ]
        try JSONSerialization.data(withJSONObject: payload).write(to: termiusFile)

        let vaultFile = iso.dataDir.appendingPathComponent("vault.json")
        let res = try await runSubprocess(
            executable: "/usr/bin/python3",
            arguments: [ctx.projectRoot.appendingPathComponent("scripts/import-termius-export.py").path, termiusFile.path, "--vault", vaultFile.path]
        )
        try checkEqual(res.exitCode, 0, "import-termius-export.py failed")

        let vault = await MainActor.run {
            VaultStore(dataDirectory: iso.dataDir, secrets: LocalEncryptedSecretStore(directory: iso.dataDir), seedSampleDataIfEmpty: false)
        }
        let prodGroup = await MainActor.run { vault.groups.first(where: { $0.name == "Prod" }) }
        let stgHost = await MainActor.run { vault.hosts.first(where: { $0.label == "StagingNode" }) }
        let prodHost = await MainActor.run { vault.hosts.first(where: { $0.label == "ProdNode" }) }
        guard let pg = prodGroup, let sh = stgHost, let ph = prodHost else {
            throw E2EFailure("Imported Prod/Staging entities missing")
        }

        // Organize 1-level subfolders & scopes + test repeated variable expansion & MRU usage
        var prodSnip = await MainActor.run { vault.snippets[0] }
        prodSnip.subCategory = "Compose"
        prodSnip.scope = .selected(groupIds: [pg.id], includeLocal: false)
        prodSnip.command = "deploy --env {{env:staging}} --confirm {{env}}"
        let localSnip = Snippet(label: "LocalOnly", command: "ls -la", scope: .dedicated(to: .local))

        await MainActor.run {
            vault.upsertSnippet(prodSnip)
            vault.upsertSnippet(localSnip)
            vault.recordSnippetUsage(id: prodSnip.id)
            try? vault.saveNow()
        }

        let stgCtx = SnippetTargetContext.host(id: sh.id, groupId: sh.groupId)
        let prodCtx = SnippetTargetContext.host(id: ph.id, groupId: ph.groupId)
        try check(!prodSnip.scope.isApplicable(to: stgCtx) && prodSnip.scope.isApplicable(to: prodCtx), "Prod scope leaked into Staging")
        try check(!localSnip.scope.isApplicable(to: stgCtx) && !localSnip.scope.isApplicable(to: prodCtx), "localOnly leaked into remote hosts")
        try checkEqual(SnippetMatcher.expandVariables(in: prodSnip.command, values: ["env": "prod"]), "deploy --env prod --confirm prod", "Repeated var expansion")

        let reloaded = await MainActor.run {
            VaultStore(dataDirectory: iso.dataDir, secrets: LocalEncryptedSecretStore(directory: iso.dataDir), seedSampleDataIfEmpty: false)
        }
        let usageCount = await MainActor.run { reloaded.snippets.first(where: { $0.id == prodSnip.id })?.usageCount ?? 0 }
        try checkEqual(usageCount, 1, "Usage count persistence")
        return "T4-WL-03 Termius import, subfolders, scope isolation & MRU persistence ok"
    })

    // T4-WL-04: Key Rotation & Host-Key Mismatch Recovery
    results.append(await runTestCase("T4-WL-04", group: "Workload", features: ["#5", "#12", "#14", "#16", "#25", "#27"]) {
        let iso = try ctx.makeIsolatedEnv(name: "t4wl04")
        let sshdDir = try ctx.makeSubdir("wl04-sshd-\(UUID().uuidString.prefix(6))")
        let khURL = iso.knownHostsURL

        // Start dedicated rotatable sshd instance
        let startOut = try await runSubprocess(
            executable: ctx.projectRoot.appendingPathComponent("scripts/ephemeral-sshd-fixture.sh").path,
            arguments: ["start", sshdDir.path]
        )
        try checkEqual(startOut.exitCode, 0, "Failed to start rotatable sshd: \(startOut.stderr)")
        let envData = try Data(contentsOf: URL(fileURLWithPath: startOut.stdout.trimmingCharacters(in: .whitespacesAndNewlines)))
        let rotEnv = try JSONDecoder().decode(SSHDEnv.self, from: envData)
        defer {
            let pidFile = sshdDir.appendingPathComponent("sshd.pid")
            if let pidStr = try? String(contentsOf: pidFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines),
               let rotPid = Int32(pidStr), rotPid > 0 {
                kill(rotPid, SIGTERM)
            }
            let p = Process()
            let stopSem = DispatchSemaphore(value: 0)
            p.executableURL = ctx.projectRoot.appendingPathComponent("scripts/ephemeral-sshd-fixture.sh")
            p.arguments = ["stop", sshdDir.path]
            p.standardInput = FileHandle.nullDevice
            p.standardOutput = FileHandle.nullDevice
            p.standardError = FileHandle.nullDevice
            p.terminationHandler = { _ in stopSem.signal() }
            if (try? p.run()) != nil {
                _ = waitForProcessTermination(p, timeout: 4.5, semaphore: stopSem)
            }
        }

        let rotHost = Host(label: "Rotatable", hostname: rotEnv.host, port: rotEnv.port, username: rotEnv.user, authMethod: .privateKey)
        let sftp = SFTPClient(launchBuilder: SSHLaunchBuilder(ephemeralRootDirectory: iso.ephemeralRoot))

        // 1. Initial connect records host key in isolated known_hosts
        let cfgAcceptNew = SSHResolvedConfig(host: rotHost, privateKeyPath: rotEnv.client_key_path, extraSSHOptions: ["UserKnownHostsFile": khURL.path, "StrictHostKeyChecking": "accept-new"])
        _ = try await sftp.listDirectory(config: cfgAcceptNew, remotePath: rotEnv.sftp_root)
        let khMgr = KnownHostsManager(fileURL: khURL)
        try checkEqual(try khMgr.loadEntries().count, 1, "Initial known_hosts must have 1 entry")

        // 2. Rotate sshd host key on SAME port: kill old pid, regenerate ssh_host_ed25519_key, relaunch sshd
        kill(rotEnv.pid, SIGTERM)
        for _ in 0..<30 {
            if !isProcessAlive(rotEnv.pid) { break }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        let hostKeyPath = sshdDir.appendingPathComponent("ssh_host_ed25519_key").path
        try? FileManager.default.removeItem(atPath: hostKeyPath)
        try? FileManager.default.removeItem(atPath: hostKeyPath + ".pub")
        _ = try await runSubprocess(executable: "/usr/bin/ssh-keygen", arguments: ["-t", "ed25519", "-N", "", "-f", hostKeyPath, "-q"])
        let relaunch = Process()
        let relaunchSem = DispatchSemaphore(value: 0)
        relaunch.executableURL = URL(fileURLWithPath: "/usr/sbin/sshd")
        relaunch.arguments = ["-f", sshdDir.appendingPathComponent("sshd_config").path, "-E", sshdDir.appendingPathComponent("sshd.log").path]
        relaunch.standardInput = FileHandle.nullDevice
        relaunch.standardOutput = FileHandle.nullDevice
        relaunch.standardError = FileHandle.nullDevice
        relaunch.terminationHandler = { _ in relaunchSem.signal() }
        try relaunch.run()
        _ = waitForProcessTermination(relaunch, timeout: 4.0, semaphore: relaunchSem)
        try await Task.sleep(nanoseconds: 250_000_000)

        // 3. Attempt SFTP -> must detect host-key mismatch cleanly
        var mismatchErr = ""
        do {
            _ = try await sftp.listDirectory(config: cfgAcceptNew, remotePath: rotEnv.sftp_root)
            throw E2EFailure("Rotated host key should trigger mismatch error")
        } catch {
            mismatchErr = error.localizedDescription
        }
        guard let mm = SSHHostKeyMismatchParser.parse(from: mismatchErr, defaultKnownHostsPath: khURL.path) else {
            throw E2EFailure("Mismatch parser failed on rotated host key error: \(mismatchErr)")
        }

        // 4. Prune stale entry
        _ = try khMgr.removeConflictingEntries(for: mm, fallbackHostIdentifier: "[\(rotEnv.host)]:\(rotEnv.port)")

        // 5. Reconnect SFTP + start -D SOCKS5 tunnel + HTTP fetch
        _ = try await sftp.listDirectory(config: cfgAcceptNew, remotePath: rotEnv.sftp_root)
        let httpFixture = try await MockResponderProcess(scriptURL: ctx.mockRespondersPath, arguments: ["http-echo", "--token", "wl04-rotated-ok"], readyFile: iso.dataDir.appendingPathComponent("http.ready.json"))
        defer { httpFixture.stop() }
        let socksPort = try findFreeLocalPort()
        let rule = PortForwardRule(label: "WL04-D", hostId: rotHost.id, direction: .dynamic, localPort: socksPort, remotePort: 0)
        let mgr = PortForwardManager(launchBuilder: SSHLaunchBuilder(ephemeralRootDirectory: iso.ephemeralRoot))
        _ = try await mgr.start(rule: rule, config: cfgAcceptNew)
        let probe = try await runSubprocess(executable: "/usr/bin/python3", arguments: [ctx.mockRespondersPath.path, "socks5-probe", "--socks-port", "\(socksPort)", "--target-port", "\(httpFixture.port)", "--expected", "wl04-rotated-ok"])
        try checkEqual(probe.exitCode, 0, "SOCKS5 probe after host-key recovery failed")
        await mgr.stopAll()
        return "T4-WL-04 real sshd key rotation -> mismatch -> prune -> SFTP + -D SOCKS5 ok"
    })

    return results
}

public func runTier4Benchmarks(ctx: E2EContext) async -> HarnessBenchmarks {
    var out = HarnessBenchmarks()

    // BM-01: Command Input -> PTY Echo Latency (50 iterations after 5 warmup)
    do {
        // Local Shell
        let localSpec = SSHLaunchBuilder(ephemeralRootDirectory: ctx.ephemeralRoot).buildLocalShellLaunch(shellPath: "/bin/zsh", workingDirectory: ctx.tmpRoot.path)
        let localDriver = PTYDriver()
        try localDriver.start(spec: localSpec)
        defer { localDriver.terminate() }
        let locInitOff = localDriver.byteCount
        localDriver.write("precmd_functions=(); chpwd_functions=(); unset RPROMPT; PS1='__BM01_'LOC_P'__ '\r")
        _ = try await localDriver.waitForSubstring("__BM01_LOC_P__", fromOffset: locInitOff, timeout: 5.0)
        for w in 0..<5 {
            let off = localDriver.byteCount
            localDriver.write("printf '__W%s__\\n' '\(w)'\r")
            _ = try await localDriver.waitForSubstring("__W\(w)__", fromOffset: off, timeout: 4.0)
            _ = try await localDriver.waitForSubstring("__BM01_LOC_P__", fromOffset: off, timeout: 2.0)
        }
        var localSamples: [Double] = []
        for i in 0..<50 {
            let marker = "__TF_LOC_\(i)__"
            let off = localDriver.byteCount
            let t0 = CFAbsoluteTimeGetCurrent()
            localDriver.write("printf '__TF_LOC_%s__\\n' '\(i)'\r")
            _ = try await localDriver.waitForSubstring(marker, fromOffset: off, timeout: 4.0)
            localSamples.append((CFAbsoluteTimeGetCurrent() - t0) * 1000.0)
            _ = try await localDriver.waitForSubstring("__BM01_LOC_P__", fromOffset: off, timeout: 2.0)
        }
        localDriver.terminate()
        localSamples.sort()
        let locP50 = percentile(localSamples, p: 0.50)
        let locP95 = percentile(localSamples, p: 0.95)

        // SSH 127.0.0.1
        let iso = try ctx.makeIsolatedEnv(name: "bm01")
        let sshSpec = try SSHLaunchBuilder(ephemeralRootDirectory: iso.ephemeralRoot).buildInteractiveSSHLaunch(config: ctx.makePrimaryResolvedConfig(knownHostsPath: iso.knownHostsURL.path), requiresAuthSentinel: false)
        let sshDriver = PTYDriver()
        try sshDriver.start(spec: sshSpec)
        defer { sshDriver.terminate() }
        sshDriver.write("printf '__SSH_BM_%s__\\n' 'READY'\r")
        _ = try await sshDriver.waitForSubstring("__SSH_BM_READY__", timeout: 6.0)
        let sshInitOff = sshDriver.byteCount
        sshDriver.write("precmd_functions=(); chpwd_functions=(); unset RPROMPT; PS1='__BM01_'SSH_P'__ '\r")
        _ = try await sshDriver.waitForSubstring("__BM01_SSH_P__", fromOffset: sshInitOff, timeout: 5.0)
        for w in 0..<5 {
            let off = sshDriver.byteCount
            sshDriver.write("printf '__SW%s__\\n' '\(w)'\r")
            _ = try await sshDriver.waitForSubstring("__SW\(w)__", fromOffset: off, timeout: 4.0)
            _ = try await sshDriver.waitForSubstring("__BM01_SSH_P__", fromOffset: off, timeout: 2.0)
        }
        var sshSamples: [Double] = []
        for i in 0..<50 {
            let marker = "__TF_SSH_\(i)__"
            let off = sshDriver.byteCount
            let t0 = CFAbsoluteTimeGetCurrent()
            sshDriver.write("printf '__TF_SSH_%s__\\n' '\(i)'\r")
            _ = try await sshDriver.waitForSubstring(marker, fromOffset: off, timeout: 4.0)
            sshSamples.append((CFAbsoluteTimeGetCurrent() - t0) * 1000.0)
            _ = try await sshDriver.waitForSubstring("__BM01_SSH_P__", fromOffset: off, timeout: 2.0)
        }
        sshDriver.terminate()
        sshSamples.sort()
        let sshP50 = percentile(sshSamples, p: 0.50)
        let sshP95 = percentile(sshSamples, p: 0.95)
        let passed = locP50 <= 10.0 && locP95 <= 25.0 && sshP50 <= 20.0 && sshP95 <= 45.0
        out.bm01 = BM01Result(local_p50: locP50, local_p95: locP95, ssh_p50: sshP50, ssh_p95: sshP95, passed: passed)
        print(String(format: "  [BM-01] local p50=%.2fms p95=%.2fms | ssh p50=%.2fms p95=%.2fms -> %@", locP50, locP95, sshP50, sshP95, passed ? "PASS" : "FAIL"))
    } catch {
        out.bm01 = BM01Result(local_p50: 999, local_p95: 999, ssh_p50: 999, ssh_p95: 999, passed: false)
        print("  [BM-01] FAIL: \(error.localizedDescription)")
    }

    // BM-02: High-Volume PTY Output Throughput & Main-Thread Rendering Stall Check (50,000 lines / ~5 MB)
    do {
        let bm02Result = try await { @MainActor () async throws -> BM02Result in
            let iso = try ctx.makeIsolatedEnv(name: "bm02")
            let config = ctx.makePrimaryResolvedConfig(knownHostsPath: iso.knownHostsURL.path)
            let vault = VaultStore(dataDirectory: iso.dataDir, secrets: LocalEncryptedSecretStore(directory: iso.dataDir), seedSampleDataIfEmpty: false)
            let vm = AppWorkspaceViewModel(vault: vault, services: makeIsolatedServices(ephemeralRoot: iso.ephemeralRoot, knownHostsURL: iso.knownHostsURL))
            let pane = TerminalPaneController(title: "BM02", hostId: nil, host: nil, resolvedConfig: config)
            let rep = TermFlowTerminalRepresentable(controller: pane, workspace: vm, theme: vm.activeTheme, isPaneVisible: true)
            let (win, hosting) = hostSwiftUIViewInWindow(rep, width: 1000, height: 600)
            defer {
                pane.terminateSession(using: vm.services.launchBuilder)
                vm.shutdownAllSessions()
                win.close()
            }
            guard let termView = findSubview(ofType: TermFlowSwiftTermView.self, in: hosting) else {
                throw E2EFailure("TermFlowSwiftTermView missing in BM-02")
            }

            // Wait briefly for SSH login shell, configure deterministic prompt in /tmp, and wait for READY + prompt observed
            try await Task.sleep(nanoseconds: 250_000_000)
            termView.send(txt: "if [ -n \"${ZSH_VERSION:-}\" ]; then precmd_functions=(); chpwd_functions=(); unset RPROMPT; fi; export PS1='bm02@host:/tmp$ '; cd /tmp && printf '__BM02_%s__\\n' 'READY'\r")
            let readyDeadline = Date().addingTimeInterval(6.0)
            var readyOk = false
            while Date() < readyDeadline {
                if pane.tracker.state.hasObservedShellPrompt,
                   let snap = termView.terminalContentSnapshot(region: .history(maximumScrollbackRows: 25), buffer: .active),
                   snap.rows.map(\.text).joined(separator: "\n").contains("__BM02_READY__"),
                   pane.tracker.state.currentWorkingDirectory == "/tmp" {
                    readyOk = true
                    break
                }
                try await Task.sleep(nanoseconds: 10_000_000)
            }
            try check(readyOk, "BM-02 shell did not become ready with prompt bm02@host:/tmp$")

            final class StallMonitor: @unchecked Sendable {
                let lock = NSLock()
                var maxStallMs: Double = 0
                var timer: DispatchSourceTimer?
                var lastTick: CFAbsoluteTime = CFAbsoluteTimeGetCurrent()
                func start() {
                    let t = DispatchSource.makeTimerSource(queue: .main)
                    lastTick = CFAbsoluteTimeGetCurrent()
                    t.schedule(deadline: .now() + .milliseconds(10), repeating: .milliseconds(10))
                    t.setEventHandler { [weak self] in
                        guard let self else { return }
                        let now = CFAbsoluteTimeGetCurrent()
                        let deltaMs = (now - self.lastTick) * 1000.0
                        let stall = max(0.0, deltaMs - 10.0)
                        self.lock.lock()
                        if stall > self.maxStallMs { self.maxStallMs = stall }
                        self.lastTick = now
                        self.lock.unlock()
                    }
                    self.timer = t
                    t.resume()
                }
                func stop() -> Double {
                    timer?.cancel()
                    timer = nil
                    lock.lock()
                    defer { lock.unlock() }
                    return maxStallMs
                }
            }
            let monitor = StallMonitor()
            monitor.start()
            defer { _ = monitor.stop() }

            let t0 = CFAbsoluteTimeGetCurrent()
            termView.send(txt: "python3 -c 'import sys; sys.stdout.write((\"A\"*99+\"\\n\")*50000)' && printf '__BM02_BYTES=%d__\\n__BM02_END__\\n' 5000000\r")
            let burstDeadline = Date().addingTimeInterval(10.0)
            var burstDone = false
            while Date() < burstDeadline {
                if let snap = termView.terminalContentSnapshot(region: .history(maximumScrollbackRows: 25), buffer: .active) {
                    let rows = snap.rows.map(\.text)
                    let text = rows.joined(separator: "\n")
                    let lastNonEmpty = rows.last(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty })?.trimmingCharacters(in: .whitespaces) ?? ""
                    if text.contains("__BM02_BYTES=5000000__") && text.contains("__BM02_END__") && lastNonEmpty.hasSuffix("bm02@host:/tmp$") {
                        burstDone = true
                        break
                    }
                }
                try await Task.sleep(nanoseconds: 10_000_000)
            }
            try check(burstDone, "BM-02 50k-line burst did not finish rendering __BM02_END__ + prompt within 10s")
            let durationS = CFAbsoluteTimeGetCurrent() - t0
            try await Task.sleep(nanoseconds: 60_000_000)
            let maxStall = monitor.stop()
            let totalMB = 5_000_000.0 / (1024.0 * 1024.0)
            let mbPerSec = totalMB / max(0.001, durationS)

            let p0 = CFAbsoluteTimeGetCurrent()
            termView.send(txt: "printf '__BM02_%s__\\n' 'PING'\r")
            let pingDeadline = Date().addingTimeInterval(3.0)
            var pingOk = false
            while Date() < pingDeadline {
                if let snap = termView.terminalContentSnapshot(region: .history(maximumScrollbackRows: 10), buffer: .active) {
                    let rows = snap.rows.map(\.text)
                    let text = rows.joined(separator: "\n")
                    let lastNonEmpty = rows.last(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty })?.trimmingCharacters(in: .whitespaces) ?? ""
                    if text.contains("__BM02_PING__") && lastNonEmpty.hasSuffix("bm02@host:/tmp$") {
                        pingOk = true
                        break
                    }
                }
                try await Task.sleep(nanoseconds: 2_000_000)
            }
            try check(pingOk, "BM-02 post-burst ping failed")
            let pingMs = (CFAbsoluteTimeGetCurrent() - p0) * 1000.0

            // Allow OutputCoalescer's 32ms scan to settle after ping, then verify 0 prompt corruption
            try await Task.sleep(nanoseconds: 50_000_000)
            let rows = termView.terminalContentSnapshot(region: .history(maximumScrollbackRows: 10), buffer: .active)?.rows.map(\.text) ?? []
            let lastNonEmptyRow = rows.last(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty })?.trimmingCharacters(in: .whitespaces) ?? ""
            let trackerState = pane.tracker.state
            let promptClean = trackerState.hasObservedShellPrompt
                && !trackerState.isPasswordPrompt
                && !trackerState.isAlternateScreen
                && trackerState.currentLine.isEmpty
                && trackerState.currentWorkingDirectory == "/tmp"
                && lastNonEmptyRow.hasSuffix("bm02@host:/tmp$")
                && !lastNonEmptyRow.contains("AAAA")

            let passed = durationS <= 2.5 && mbPerSec >= 2.0 && pingMs < 50.0 && maxStall < 50.0 && promptClean
            print(String(format: "  [BM-02] drain=%.3fs (%.2f MB/s), ping=%.2fms, max_stall=%.2fms, prompt_clean=%@ -> %@", durationS, mbPerSec, pingMs, maxStall, promptClean ? "true" : "false", passed ? "PASS" : "FAIL"))
            return BM02Result(duration_s: durationS, throughput_mb_s: mbPerSec, max_stall_ms: maxStall, post_burst_ping_ms: pingMs, passed: passed)
        }()
        out.bm02 = bm02Result
    } catch {
        out.bm02 = BM02Result(duration_s: 99, throughput_mb_s: 0, max_stall_ms: 999, post_burst_ping_ms: 999, passed: false)
        print("  [BM-02] FAIL: \(error.localizedDescription)")
    }

    // BM-03: Subdirectory Listing (500 entries) & Completion Lookup & cd CWD update
    do {
        let iso = try ctx.makeIsolatedEnv(name: "bm03")
        let benchDir = URL(fileURLWithPath: ctx.sshdEnv.sftp_root).appendingPathComponent("bm03_500_\(UUID().uuidString.prefix(6))")
        try FileManager.default.createDirectory(at: benchDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: benchDir) }
        for i in 0..<100 {
            try FileManager.default.createDirectory(at: benchDir.appendingPathComponent(String(format: "sub_%03d", i)), withIntermediateDirectories: true)
        }
        for i in 0..<400 {
            FileManager.default.createFile(atPath: benchDir.appendingPathComponent(String(format: "file_%03d.log", i)).path, contents: Data())
        }

        let config = ctx.makePrimaryResolvedConfig(knownHostsPath: iso.knownHostsURL.path)
        var entries: [SFTPEntry] = []
        var sftpSamples: [Double] = []
        for i in 0..<5 {
            let coldSession = PersistentSFTPSession(launchBuilder: SSHLaunchBuilder(ephemeralRootDirectory: iso.ephemeralRoot))
            let listed = try await withPersistentSFTPCleanup(coldSession) {
                let t0 = CFAbsoluteTimeGetCurrent()
                let res = try await coldSession.listDirectory(config: config, remotePath: benchDir.path)
                sftpSamples.append((CFAbsoluteTimeGetCurrent() - t0) * 1000.0)
                return res
            }
            if i == 0 {
                entries = listed
            }
        }
        sftpSamples.sort()
        let sftpP95 = percentile(sftpSamples, p: 0.95)

        let engine = TerminalCompletionEngine()
        let pathCtx = TerminalPathContext.extract(from: "cd sub_0", currentDirectory: benchDir.path)
        var compSamples: [Double] = []
        for _ in 0..<100 {
            let t0 = CFAbsoluteTimeGetCurrent()
            _ = engine.complete(currentLine: "cd sub_0", activeQuery: "cd sub_0", pathContext: pathCtx, directoryEntries: entries, commandHistory: [], snippets: [], limit: 8, snippetContext: .local)
            compSamples.append((CFAbsoluteTimeGetCurrent() - t0) * 1000.0)
        }
        compSamples.sort()
        let compP95 = percentile(compSamples, p: 0.95)

        let tracker = TerminalInputTracker()
        tracker.updateWorkingDirectory(benchDir.path)
        var cwdSamples: [Double] = []
        for i in 0..<100 {
            let target = i % 2 == 0 ? "cd sub_001" : "cd .."
            let t0 = CFAbsoluteTimeGetCurrent()
            tracker.applySubmittedCommand(target)
            cwdSamples.append((CFAbsoluteTimeGetCurrent() - t0) * 1000.0)
        }
        cwdSamples.sort()
        let cwdP95 = percentile(cwdSamples, p: 0.95)

        let passed = entries.count == 500 && sftpP95 <= 250.0 && compP95 <= 5.0 && cwdP95 <= 1.0
        out.bm03 = BM03Result(sftp_500_cold_p95: sftpP95, completion_warm_p95: compP95, cwd_update_p95: cwdP95, passed: passed)
        print(String(format: "  [BM-03] sftp_500 p95=%.2fms, comp p95=%.3fms, cwd p95=%.3fms -> %@", sftpP95, compP95, cwdP95, passed ? "PASS" : "FAIL"))
    } catch {
        out.bm03 = BM03Result(sftp_500_cold_p95: 999, completion_warm_p95: 999, cwd_update_p95: 999, passed: false)
        print("  [BM-03] FAIL: \(error.localizedDescription)")
    }

    // BM-04: 5,000-Snippet Matching & Variable Expansion Latency
    do {
        var snippets: [Snippet] = [
            Snippet(label: "Git Pull Main", command: "git pull origin main"),
            Snippet(label: "Docker Pull Python", command: "docker pull python:3.12-slim"),
            Snippet(label: "Edit PubKey", command: "vi ~/.ssh/id_rsa.pub"),
            Snippet(label: "Rsync Sync", command: "rsync -avz ./dist/ server:/var/www/app/")
        ]
        snippets.reserveCapacity(5000)
        for i in 4..<5000 {
            snippets.append(Snippet(label: "Op \(i)", command: "kubectl -n ns-\(i % 20) get pods --selector=app=svc-\(i)", category: "K8s"))
        }

        let matcher = SnippetMatcher()
        let queries = ["pu", "dock", "gitp", "id_rsa", "sync"]
        var samples: [Double] = []
        samples.reserveCapacity(125)
        for q in queries {
            _ = matcher.match(query: q, in: snippets, limit: 8)
            for _ in 0..<25 {
                let t0 = CFAbsoluteTimeGetCurrent()
                _ = matcher.match(query: q, in: snippets, limit: 8)
                samples.append((CFAbsoluteTimeGetCurrent() - t0) * 1000.0)
            }
        }
        samples.sort()
        let p50 = percentile(samples, p: 0.50)
        let p95 = percentile(samples, p: 0.95)
        let maxMs = samples.last ?? 0

        let templates = (0..<1000).map { "docker run --name {{svc_\($0):web}} -p {{port_\($0):8080}}:80 {{img_\($0):nginx}}" }
        var expSamples: [Double] = []
        expSamples.reserveCapacity(1000)
        for (idx, tpl) in templates.enumerated() {
            let t0 = CFAbsoluteTimeGetCurrent()
            let vars = SnippetMatcher.extractVariables(from: tpl)
            _ = SnippetMatcher.expandVariables(in: tpl, values: [vars[0].name: "api-\(idx)"])
            expSamples.append((CFAbsoluteTimeGetCurrent() - t0) * 1000.0)
        }
        expSamples.sort()
        let expP95 = percentile(expSamples, p: 0.95)

        let passed = p95 < 5.0 && maxMs < 10.0 && expP95 < 0.5
        out.bm04 = BM04Result(p50: p50, p95: p95, max: maxMs, expand_p95: expP95, passed: passed)
        print(String(format: "  [BM-04] 5k match p50=%.3fms p95=%.3fms max=%.3fms | var expand p95=%.4fms -> %@", p50, p95, maxMs, expP95, passed ? "PASS" : "FAIL"))
    }

    return out
}
