import XCTest
@testable import TermFlowCore

final class StorageAndImportersTests: XCTestCase {
    private func makeTempDirectory(name: String = UUID().uuidString) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("TermFlowCoreTests-\(name)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    func testSSHConfigImporterParsesMultiHostProxyJumpAndWildcards() throws {
        let configText = """
        # Global defaults
        Host *
            ServerAliveInterval 45
            Compression yes

        Host bastion
            HostName bastion.example.com
            User ops
            Port 2222
            IdentityFile ~/.ssh/id_ed25519

        Host prod-api prod-worker
            HostName 10.0.1.50
            User=deploy
            ProxyJump bastion
            ServerAliveInterval 15

        Host *.internal !ignored
            HostName 10.0.2.1
        """

        let importer = SSHConfigImporter()
        let hosts = importer.parse(configText: configText)

        XCTAssertEqual(hosts.count, 3)
        let bastion = try XCTUnwrap(hosts.first(where: { $0.label == "bastion" }))
        let prodApi = try XCTUnwrap(hosts.first(where: { $0.label == "prod-api" }))
        let prodWorker = try XCTUnwrap(hosts.first(where: { $0.label == "prod-worker" }))

        XCTAssertEqual(bastion.hostname, "bastion.example.com")
        XCTAssertEqual(bastion.username, "ops")
        XCTAssertEqual(bastion.port, 2222)
        XCTAssertEqual(bastion.authMethod, .privateKey)
        XCTAssertEqual(bastion.keepAliveSeconds, 45)
        XCTAssertTrue(bastion.compression)
        XCTAssertTrue(bastion.notes.contains("IdentityFile:"))
        XCTAssertFalse(bastion.notes.contains("~"))

        XCTAssertEqual(prodApi.hostname, "10.0.1.50")
        XCTAssertEqual(prodApi.username, "deploy")
        XCTAssertEqual(prodApi.jumpHostId, bastion.id)
        XCTAssertEqual(prodApi.keepAliveSeconds, 15)
        XCTAssertEqual(prodWorker.jumpHostId, bastion.id)

        // Verify read-only importFromFile
        let tempDir = try makeTempDirectory(name: "sshconfig")
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let fileURL = tempDir.appendingPathComponent("config")
        try configText.write(to: fileURL, atomically: true, encoding: .utf8)

        let fromFile = try importer.importFromFile(at: fileURL)
        XCTAssertEqual(fromFile.count, 3)
    }

    func testKnownHostsManagerLoadAndRemoveOnTempCopyOnly() throws {
        let tempDir = try makeTempDirectory(name: "knownhosts")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let knownHostsURL = tempDir.appendingPathComponent("known_hosts")
        let sampleContent = """
        # Comment line
        192.0.2.10 ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIExampleKeyData1234567890ABCDEF
        [127.0.0.1]:2222 ssh-rsa AAAAB3NzaC1yc2EAAAADAQABAAABgQCShortKey
        @cert-authority *.example.com ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAICertAuthorityKey99999999
        """
        try sampleContent.write(to: knownHostsURL, atomically: true, encoding: .utf8)

        let manager = KnownHostsManager(fileURL: knownHostsURL)
        let entries = try manager.loadEntries()

        XCTAssertEqual(entries.count, 3)
        XCTAssertEqual(entries[0].hostPattern, "192.0.2.10")
        XCTAssertEqual(entries[0].keyType, "ssh-ed25519")
        XCTAssertEqual(entries[0].lineNumber, 2)
        XCTAssertTrue(entries[0].keyPreview.contains("…"))

        XCTAssertEqual(entries[2].hostPattern, "*.example.com")
        XCTAssertEqual(entries[2].lineNumber, 4)

        try manager.removeEntry(lineNumber: 3)
        let afterRemoval = try manager.loadEntries()
        XCTAssertEqual(afterRemoval.count, 2)
        XCTAssertEqual(afterRemoval.map(\.hostPattern), ["192.0.2.10", "*.example.com"])
    }

    @MainActor
    func testVaultStoreAtomicSaveReloadExportImportAndSecrets() throws {
        let tempDir = try makeTempDirectory(name: "vault")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let secrets = InMemorySecretStore()
        let store = VaultStore(dataDirectory: tempDir, secrets: secrets, seedSampleDataIfEmpty: true)

        XCTAssertGreaterThanOrEqual(store.snippets.count, 30)
        XCTAssertGreaterThanOrEqual(store.hosts.count, 4)

        let customHost = Host(
            label: "Staging Box",
            hostname: "10.10.0.5",
            port: 2200,
            username: "admin",
            authMethod: .password,
            passwordSecretId: "host-staging-pw"
        )
        try secrets.saveSecret("s3cr3t", forKey: "host-staging-pw")
        store.upsertHost(customHost)
        store.markHostConnected(id: customHost.id)

        let firstSnippetId = try XCTUnwrap(store.snippets.first?.id)
        let initialUsage = store.snippets[0].usageCount
        store.recordSnippetUsage(id: firstSnippetId)
        XCTAssertEqual(store.snippets[0].usageCount, initialUsage + 1)

        try store.saveNow()

        // Reload in a fresh VaultStore instance pointing at same tempDir
        let reloaded = VaultStore(dataDirectory: tempDir, secrets: secrets, seedSampleDataIfEmpty: false)
        let loadedHost = try XCTUnwrap(reloaded.hosts.first(where: { $0.id == customHost.id }))
        XCTAssertEqual(loadedHost.label, "Staging Box")
        XCTAssertNotNil(loadedHost.lastConnectedAt)

        // Export & import (merge vs replace)
        let exportedData = try reloaded.exportSnapshotData()
        let emptyDir = try makeTempDirectory(name: "vault-import")
        defer { try? FileManager.default.removeItem(at: emptyDir) }

        let targetStore = VaultStore(dataDirectory: emptyDir, secrets: InMemorySecretStore(), seedSampleDataIfEmpty: false)
        XCTAssertTrue(targetStore.hosts.isEmpty)

        let localOnlyHost = Host(label: "Keep On Merge", hostname: "198.51.100.2")
        targetStore.upsertHost(localOnlyHost)

        try targetStore.importSnapshotData(exportedData, merge: true)
        XCTAssertTrue(targetStore.hosts.contains(where: { $0.id == localOnlyHost.id }))
        XCTAssertTrue(targetStore.hosts.contains(where: { $0.id == customHost.id }))

        try targetStore.importSnapshotData(exportedData, merge: false)
        XCTAssertFalse(targetStore.hosts.contains(where: { $0.id == localOnlyHost.id }))
        XCTAssertTrue(targetStore.hosts.contains(where: { $0.id == customHost.id }))

        // Delete host cleans up associated secret once vault.json persists
        reloaded.deleteHost(id: customHost.id)
        reloaded.flushPendingSaveSynchronously()
        XCTAssertNil(try secrets.loadSecret(forKey: "host-staging-pw"))
    }

    @MainActor
    func testVaultStoreBacksUpCorruptJSONWithoutSilentOverwrite() throws {
        let tempDir = try makeTempDirectory(name: "vault-corrupt")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let vaultURL = tempDir.appendingPathComponent("vault.json")
        let corruptContent = "{ not valid json !!! user data"
        try corruptContent.write(to: vaultURL, atomically: true, encoding: .utf8)

        let store = VaultStore(dataDirectory: tempDir, secrets: InMemorySecretStore(), seedSampleDataIfEmpty: true)
        XCTAssertNotNil(store.lastLoadError)
        XCTAssertTrue(store.hosts.isEmpty)

        // Original corrupt vault.json must NOT be silently overwritten
        let currentVaultText = try String(contentsOf: vaultURL, encoding: .utf8)
        XCTAssertEqual(currentVaultText, corruptContent)

        // A timestamped backup file must exist with exact original bytes
        let files = try FileManager.default.contentsOfDirectory(atPath: tempDir.path)
        let backupFiles = files.filter { $0.hasPrefix("vault.corrupt-") && $0.hasSuffix(".json") }
        XCTAssertEqual(backupFiles.count, 1)
        let backupContent = try String(
            contentsOf: tempDir.appendingPathComponent(backupFiles[0]),
            encoding: .utf8
        )
        XCTAssertEqual(backupContent, corruptContent)
    }

    func testSSHConfigImporterMatchBlocksSpacesAroundEqualsAndProxyJumpPort() throws {
        let configText = """
        Host bastion
            HostName = bastion.internal
            User = ops
            Port = 2222

        Match host *.internal exec "true"
            User leaked-user
            Port 9999

        Host app-box
            HostName 10.0.9.10
            User = deploy
            ProxyJump ops@bastion:2222
        """

        let importer = SSHConfigImporter()
        let hosts = importer.parse(configText: configText)
        XCTAssertEqual(hosts.count, 2)

        let bastion = try XCTUnwrap(hosts.first(where: { $0.label == "bastion" }))
        let appBox = try XCTUnwrap(hosts.first(where: { $0.label == "app-box" }))

        XCTAssertEqual(bastion.hostname, "bastion.internal")
        XCTAssertEqual(bastion.username, "ops")
        XCTAssertEqual(bastion.port, 2222)
        XCTAssertEqual(appBox.username, "deploy")
        XCTAssertEqual(appBox.jumpHostId, bastion.id)
    }

    func testThemeCatalogCompleteness() {
        XCTAssertGreaterThanOrEqual(ThemeCatalog.all.count, 7)
        for theme in ThemeCatalog.all {
            XCTAssertEqual(theme.ansiPaletteHex.count, 16, "Theme \(theme.id) must have 16 ANSI colors")
        }
        XCTAssertEqual(ThemeCatalog.theme(id: "nonexistent").id, "termflow-midnight")
        XCTAssertFalse(ThemeCatalog.theme(id: "clean-light").isDark)
    }

    func testLocalEncryptedSecretStoreRoundTripAndPermissions() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("termflow-secrets-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let store1 = LocalEncryptedSecretStore(directory: tempDir)
        try store1.saveSecret("super-secret-value-42", forKey: "host-password-1")
        XCTAssertEqual(try store1.loadSecret(forKey: "host-password-1"), "super-secret-value-42")

        let storeFile = tempDir.appendingPathComponent("secrets.enc")
        let keyFile = tempDir.appendingPathComponent("secrets.key")
        let rawCipher = try Data(contentsOf: storeFile)
        XCTAssertNil(String(data: rawCipher, encoding: .utf8)?.range(of: "super-secret-value-42"))

        let storePerms = (try FileManager.default.attributesOfItem(atPath: storeFile.path)[.posixPermissions] as? NSNumber)?.intValue
        let keyPerms = (try FileManager.default.attributesOfItem(atPath: keyFile.path)[.posixPermissions] as? NSNumber)?.intValue
        XCTAssertEqual(storePerms, 0o600)
        XCTAssertEqual(keyPerms, 0o600)

        let store2 = LocalEncryptedSecretStore(directory: tempDir)
        XCTAssertEqual(try store2.loadSecret(forKey: "host-password-1"), "super-secret-value-42")
        try store2.deleteSecret(forKey: "host-password-1")
        XCTAssertNil(try store2.loadSecret(forKey: "host-password-1"))
    }

    @MainActor
    func testVaultStoreCorruptWriteLockBlocksOverwriteAndResetUnlocks() throws {
        let tempDir = try makeTempDirectory(name: "vault-corrupt-lock")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let vaultURL = tempDir.appendingPathComponent("vault.json")
        let corruptContent = "{ corrupt-user-vault-do-not-clobber"
        try corruptContent.write(to: vaultURL, atomically: true, encoding: .utf8)

        let store = VaultStore(dataDirectory: tempDir, secrets: InMemorySecretStore(), seedSampleDataIfEmpty: true)
        XCTAssertTrue(store.isCorruptVaultLocked)
        XCTAssertNotNil(store.lastLoadError)

        // Attempting mutations, debounced saves, sync flush, or direct saveNow must NOT overwrite vault.json.
        let blockedHost = Host(label: "Should Not Clobber", hostname: "10.0.0.99")
        store.upsertHost(blockedHost)
        store.scheduleSave(delayMilliseconds: 10)
        store.flushPendingSaveSynchronously()
        XCTAssertThrowsError(try store.saveNow())
        XCTAssertNotNil(store.lastSaveError)

        XCTAssertEqual(try String(contentsOf: vaultURL, encoding: .utf8), corruptContent)

        // Explicit reset unlocks and persists clean empty vault.
        store.acknowledgeCorruptVaultAndReset()
        XCTAssertFalse(store.isCorruptVaultLocked)
        XCTAssertNil(store.lastLoadError)
        XCTAssertNil(store.lastSaveError)
        XCTAssertTrue(store.hosts.isEmpty)

        // Batch upsertHosts + keys persists in a single debounced flush.
        let key = SSHKeyEntry(label: "Batch Key", privateKeyPath: "/tmp/id_ed25519", publicKeyContent: "ssh-ed25519 AAAA", keyType: "ed25519", fingerprint: "SHA256:test")
        let h1 = Host(label: "Batch 1", hostname: "10.0.1.1", keyId: key.id)
        let h2 = Host(label: "Batch 2", hostname: "10.0.1.2", keyId: key.id)
        store.upsertHosts([h1, h2], keys: [key])
        store.flushPendingSaveSynchronously()

        let reloaded = VaultStore(dataDirectory: tempDir, secrets: InMemorySecretStore(), seedSampleDataIfEmpty: false)
        XCTAssertFalse(reloaded.isCorruptVaultLocked)
        XCTAssertEqual(reloaded.hosts.count, 2)
        XCTAssertEqual(reloaded.keys.count, 1)
    }

    @MainActor
    func testVaultStoreImportUnlocksCorruptVault() throws {
        let srcDir = try makeTempDirectory(name: "vault-import-src")
        let dstDir = try makeTempDirectory(name: "vault-import-dst")
        defer {
            try? FileManager.default.removeItem(at: srcDir)
            try? FileManager.default.removeItem(at: dstDir)
        }

        let srcStore = VaultStore(dataDirectory: srcDir, secrets: InMemorySecretStore(), seedSampleDataIfEmpty: false)
        let host = Host(label: "Recovered Host", hostname: "10.20.30.40")
        srcStore.upsertHost(host)
        let exported = try srcStore.exportSnapshotData()

        let dstVaultURL = dstDir.appendingPathComponent("vault.json")
        try "<<<broken>>>".write(to: dstVaultURL, atomically: true, encoding: .utf8)

        let lockedStore = VaultStore(dataDirectory: dstDir, secrets: InMemorySecretStore(), seedSampleDataIfEmpty: false)
        XCTAssertTrue(lockedStore.isCorruptVaultLocked)

        try lockedStore.importSnapshotData(exported, merge: false)
        XCTAssertFalse(lockedStore.isCorruptVaultLocked)
        XCTAssertNil(lockedStore.lastLoadError)
        XCTAssertEqual(lockedStore.hosts.map(\.label), ["Recovered Host"])
    }

    func testLocalEncryptedSecretStoreCorruptKeyFailsFastWithoutDestroyingSecrets() throws {
        let tempDir = try makeTempDirectory(name: "secrets-corrupt-key")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let store = LocalEncryptedSecretStore(directory: tempDir)
        try store.saveSecret("top-secret", forKey: "k1")

        let keyURL = tempDir.appendingPathComponent("secrets.key")
        let encURL = tempDir.appendingPathComponent("secrets.enc")
        let originalEncData = try Data(contentsOf: encURL)

        // Corrupt secrets.key with wrong byte length
        let corruptKeyBytes = Data("short".utf8)
        try corruptKeyBytes.write(to: keyURL, options: .atomic)

        XCTAssertThrowsError(try store.loadSecret(forKey: "k1")) { error in
            guard case SecretStoreError.corruptKeyFile = error else {
                XCTFail("Expected SecretStoreError.corruptKeyFile, got \(error)")
                return
            }
        }
        XCTAssertThrowsError(try store.saveSecret("other", forKey: "k2"))

        // Original corrupt key must NOT be silently replaced, and secrets.enc must be untouched.
        XCTAssertEqual(try Data(contentsOf: keyURL), corruptKeyBytes)
        XCTAssertEqual(try Data(contentsOf: encURL), originalEncData)

        let files = try FileManager.default.contentsOfDirectory(atPath: tempDir.path)
        XCTAssertTrue(files.contains(where: { $0.hasPrefix("secrets.key.corrupt-") }))
    }

    func testKnownHostsManagerRemoveEntryVerifiesDriftCRLFAndPermissions() throws {
        let tempDir = try makeTempDirectory(name: "knownhosts-crlf-drift")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let knownHostsURL = tempDir.appendingPathComponent("known_hosts")
        let crlfContent =
            "# Header\r\n" +
            "alpha.example.com ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIAlphaKeyData1234567890123456\r\n" +
            "beta.example.com ssh-rsa AAAAB3NzaC1yc2EAAAADAQABAAABgQCBetaKeyData1234567890123456\r\n" +
            "gamma.example.com ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIGammaKeyData1234567890123456\r\n"
        try crlfContent.write(to: knownHostsURL, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: knownHostsURL.path)

        let manager = KnownHostsManager(fileURL: knownHostsURL)
        let entries = try manager.loadEntries()
        XCTAssertEqual(entries.count, 3)
        XCTAssertEqual(entries.map(\.lineNumber), [2, 3, 4])

        // Exact removal of beta succeeds and preserves 0o600 permissions.
        try manager.removeEntry(entries[1])
        let perms = (try FileManager.default.attributesOfItem(atPath: knownHostsURL.path)[.posixPermissions] as? NSNumber)?.intValue
        XCTAssertEqual(perms, 0o600)

        let afterFirstRemove = try manager.loadEntries()
        XCTAssertEqual(afterFirstRemove.map(\.hostPattern), ["alpha.example.com", "gamma.example.com"])

        // Simulate external drift: gamma's old lineNumber (4) no longer matches!
        let staleGamma = entries[2]
        XCTAssertThrowsError(try manager.removeEntry(staleGamma)) { error in
            guard case KnownHostsError.entryMismatch = error else {
                XCTFail("Expected KnownHostsError.entryMismatch, got \(error)")
                return
            }
        }
        // Nothing extra was deleted on drift error.
        XCTAssertEqual(try manager.loadEntries().map(\.hostPattern), ["alpha.example.com", "gamma.example.com"])
    }

    func testSSHConfigImporterParseDetailedExtractsIdentityFileWithCleanNotes() throws {
        let configText = """
        Host web-prod
            HostName 10.1.2.3
            User deploy
            IdentityFile ~/.ssh/prod_ed25519
        """
        let importer = SSHConfigImporter()
        let detailed = importer.parseDetailed(configText: configText)
        XCTAssertEqual(detailed.count, 1)
        let item = try XCTUnwrap(detailed.first)
        XCTAssertEqual(item.host.label, "web-prod")
        XCTAssertEqual(item.host.notes, "Imported from SSH config")
        XCTAssertFalse(item.host.notes.contains("IdentityFile:"))
        let keyPath = try XCTUnwrap(item.identityFilePath)
        XCTAssertTrue(keyPath.hasSuffix("/.ssh/prod_ed25519"))
        XCTAssertFalse(keyPath.contains("~"))

        let tempDir = try makeTempDirectory(name: "sshconfig-detailed")
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let fileURL = tempDir.appendingPathComponent("config")
        try configText.write(to: fileURL, atomically: true, encoding: .utf8)
        let fromFile = try importer.importDetailedFromFile(at: fileURL)
        XCTAssertEqual(fromFile.count, 1)
        XCTAssertEqual(fromFile[0].identityFilePath, keyPath)
    }

    @MainActor
    func testVaultStoreMoveHostPersistsSortOrderAndAppendsNewHost() throws {
        let tempDir = try makeTempDirectory(name: "vault-move-host")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let store = VaultStore(dataDirectory: tempDir, secrets: InMemorySecretStore(), seedSampleDataIfEmpty: false)
        let alpha = Host(label: "Alpha", hostname: "10.0.0.1")
        let beta = Host(label: "Beta", hostname: "10.0.0.2")
        let gamma = Host(label: "Gamma", hostname: "10.0.0.3")
        store.upsertHost(alpha)
        store.upsertHost(beta)
        store.upsertHost(gamma)

        XCTAssertEqual(store.hosts.sorted(by: Host.displaySort).map(\.label), ["Alpha", "Beta", "Gamma"])

        // No-op when dragging onto self or missing ID
        store.moveHost(draggedId: alpha.id, toTargetId: alpha.id)
        store.moveHost(draggedId: UUID(), toTargetId: alpha.id)
        XCTAssertTrue(store.hosts.allSatisfy { $0.sortOrder == nil })

        // Move Gamma to Alpha's position -> [Gamma, Alpha, Beta]
        store.moveHost(draggedId: gamma.id, toTargetId: alpha.id)
        XCTAssertEqual(store.hosts.sorted(by: Host.displaySort).map(\.label), ["Gamma", "Alpha", "Beta"])
        XCTAssertEqual(store.hosts.sorted(by: Host.displaySort).map(\.sortOrder), [0, 1, 2])
        try store.saveNow()

        // Reload in a fresh VaultStore instance and verify order persists
        let reloaded = VaultStore(dataDirectory: tempDir, secrets: InMemorySecretStore(), seedSampleDataIfEmpty: false)
        XCTAssertEqual(reloaded.hosts.sorted(by: Host.displaySort).map(\.label), ["Gamma", "Alpha", "Beta"])
        XCTAssertEqual(reloaded.hosts.sorted(by: Host.displaySort).map(\.sortOrder), [0, 1, 2])

        // Adding a new host (even if marked favorite) appends to the end without disrupting manual order
        let delta = Host(label: "Delta", hostname: "10.0.0.4", isFavorite: true)
        reloaded.upsertHost(delta)
        let afterAppend = reloaded.hosts.sorted(by: Host.displaySort)
        XCTAssertEqual(afterAppend.map(\.label), ["Gamma", "Alpha", "Beta", "Delta"])
        XCTAssertEqual(afterAppend.last?.sortOrder, 3)
    }

    @MainActor
    func testVaultStoreMoveLocalTerminalPersistsAndAvoidsSortOrderCollisions() throws {
        let tempDir = try makeTempDirectory(name: "vault-move-local-terminal")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let store = VaultStore(dataDirectory: tempDir, secrets: InMemorySecretStore(), seedSampleDataIfEmpty: false)
        let alpha = Host(label: "Alpha", hostname: "10.0.0.1")
        let beta = Host(label: "Beta", hostname: "10.0.0.2")
        let gamma = Host(label: "Gamma", hostname: "10.0.0.3")
        store.upsertHost(alpha)
        store.upsertHost(beta)
        store.upsertHost(gamma)

        // Default: localTerminalSortOrder is nil and .localTerminal appears first
        XCTAssertNil(store.settings.localTerminalSortOrder)
        XCTAssertEqual(
            store.orderedVaultEntries(includeLocalTerminal: true).map(\.id),
            [.localTerminal, .host(alpha.id), .host(beta.id), .host(gamma.id)]
        )
        XCTAssertEqual(
            store.orderedVaultEntries(includeLocalTerminal: false).map(\.id),
            [.host(alpha.id), .host(beta.id), .host(gamma.id)]
        )
        XCTAssertEqual(VaultDisplayItemID(dragPayload: VaultDisplayItemID.localTerminal.dragPayload), .localTerminal)
        XCTAssertEqual(VaultDisplayItemID(dragPayload: VaultDisplayItemID.host(alpha.id).dragPayload), .host(alpha.id))

        // Move .localTerminal between Beta and Gamma -> [Alpha, Beta, .localTerminal, Gamma]
        store.moveVaultEntry(.localTerminal, toTargetId: .host(beta.id))
        XCTAssertEqual(
            store.orderedVaultEntries(includeLocalTerminal: true).map(\.id),
            [.host(alpha.id), .host(beta.id), .localTerminal, .host(gamma.id)]
        )
        XCTAssertEqual(store.settings.localTerminalSortOrder, 2)
        try store.saveNow()

        // Reload and verify persisted order
        let reloaded = VaultStore(dataDirectory: tempDir, secrets: InMemorySecretStore(), seedSampleDataIfEmpty: false)
        XCTAssertEqual(reloaded.settings.localTerminalSortOrder, 2)
        XCTAssertEqual(
            reloaded.orderedVaultEntries(includeLocalTerminal: true).map(\.id),
            [.host(alpha.id), .host(beta.id), .localTerminal, .host(gamma.id)]
        )

        // Move Gamma before .localTerminal -> [Alpha, Beta, Gamma, .localTerminal]
        reloaded.moveVaultEntry(.host(gamma.id), toTargetId: .localTerminal)
        XCTAssertEqual(
            reloaded.orderedVaultEntries(includeLocalTerminal: true).map(\.id),
            [.host(alpha.id), .host(beta.id), .host(gamma.id), .localTerminal]
        )
        XCTAssertEqual(reloaded.settings.localTerminalSortOrder, 3)
        try reloaded.saveNow()

        let reloadedAgain = VaultStore(dataDirectory: tempDir, secrets: InMemorySecretStore(), seedSampleDataIfEmpty: false)
        XCTAssertEqual(reloadedAgain.settings.localTerminalSortOrder, 3)
        XCTAssertEqual(
            reloadedAgain.orderedVaultEntries(includeLocalTerminal: true).map(\.id),
            [.host(alpha.id), .host(beta.id), .host(gamma.id), .localTerminal]
        )

        // Subsequent moveHost when localTerminalSortOrder != nil keeps unique sequential sortOrders without collision
        reloadedAgain.moveHost(draggedId: gamma.id, toTargetId: alpha.id)
        XCTAssertEqual(
            reloadedAgain.orderedVaultEntries(includeLocalTerminal: true).map(\.id),
            [.host(gamma.id), .host(alpha.id), .host(beta.id), .localTerminal]
        )
        let hostOrders = reloadedAgain.hosts.compactMap(\.sortOrder)
        let localOrder = try XCTUnwrap(reloadedAgain.settings.localTerminalSortOrder)
        let allOrders = hostOrders + [localOrder]
        XCTAssertEqual(Set(allOrders).count, allOrders.count)
        XCTAssertEqual(allOrders.sorted(), [0, 1, 2, 3])
        XCTAssertEqual(localOrder, 3)

        // Appending a new host when local terminal is last places it after localTerminalSortOrder
        let delta = Host(label: "Delta", hostname: "10.0.0.4", isFavorite: true)
        reloadedAgain.upsertHost(delta)
        let loadedDelta = try XCTUnwrap(reloadedAgain.hosts.first(where: { $0.id == delta.id }))
        XCTAssertEqual(loadedDelta.sortOrder, 4)
        XCTAssertEqual(
            reloadedAgain.orderedVaultEntries(includeLocalTerminal: true).map(\.id),
            [.host(gamma.id), .host(alpha.id), .host(beta.id), .localTerminal, .host(delta.id)]
        )
    }

    @MainActor
    func testLegacyVaultJSONForwardCompatibilityDefaults() throws {
        let tempDir = try makeTempDirectory(name: "vault-legacy-compat")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let legacyHostId = UUID()
        let legacyJSON = """
        {
          "schemaVersion": 1,
          "groups": [],
          "hosts": [
            {
              "id": "\(legacyHostId.uuidString)",
              "label": "Legacy Server",
              "hostname": "198.51.100.20",
              "port": 22,
              "username": "ops",
              "authMethod": "sshAgent",
              "tags": [],
              "keepAliveSeconds": 30,
              "compression": false,
              "isFavorite": false,
              "notes": "",
              "createdAt": "2026-01-01T00:00:00Z",
              "updatedAt": "2026-01-01T00:00:00Z"
            }
          ],
          "keys": [],
          "snippets": [],
          "portForwards": [],
          "settings": {
            "themeId": "termflow-midnight",
            "appearanceMode": "dark",
            "fontFamily": "SF Mono",
            "fontSize": 13.5,
            "lineHeight": 1.25,
            "cursorStyle": "bar",
            "inlineSnippetsEnabled": true,
            "inlineSnippetMinChars": 2,
            "inlineSnippetMaxResults": 8,
            "snippetEnterBehavior": "insertAndRun",
            "defaultShell": "/bin/zsh"
          }
        }
        """

        let vaultURL = tempDir.appendingPathComponent("vault.json")
        try legacyJSON.write(to: vaultURL, atomically: true, encoding: .utf8)

        let store = VaultStore(dataDirectory: tempDir, secrets: InMemorySecretStore(), seedSampleDataIfEmpty: false)
        XCTAssertNil(store.lastLoadError)
        XCTAssertFalse(store.isCorruptVaultLocked)
        XCTAssertFalse(store.settings.showHostAddress)
        XCTAssertTrue(store.settings.showLocalTerminalCard)
        XCTAssertNil(store.settings.localTerminalSortOrder)
        XCTAssertEqual(store.orderedVaultEntries(includeLocalTerminal: true).first, .localTerminal)
        XCTAssertEqual(store.hosts.count, 1)
        XCTAssertEqual(store.hosts[0].id, legacyHostId)
        XCTAssertNil(store.hosts[0].sortOrder)
    }

    @MainActor
    func testVaultStoreUpsertHostAuthSwitchCleansUpUnreferencedSecretAndReportsDeleteError() throws {
        let tempDir = try makeTempDirectory(name: "vault-secret-lifecycle")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let secrets = InMemorySecretStore()
        let store = VaultStore(dataDirectory: tempDir, secrets: secrets, seedSampleDataIfEmpty: false)

        let secretKey = "host-pw-\(UUID().uuidString)"
        let sharedSecretKey = "host-shared-pw-\(UUID().uuidString)"
        try secrets.saveSecret("secret-1", forKey: secretKey)
        try secrets.saveSecret("shared-secret", forKey: sharedSecretKey)

        var hostA = Host(
            label: "Host A",
            hostname: "10.0.1.10",
            username: "ops",
            authMethod: .password,
            passwordSecretId: secretKey
        )
        let hostB = Host(
            label: "Host B",
            hostname: "10.0.1.11",
            username: "ops",
            authMethod: .password,
            passwordSecretId: sharedSecretKey
        )
        var hostC = Host(
            label: "Host C",
            hostname: "10.0.1.12",
            username: "ops",
            authMethod: .password,
            passwordSecretId: sharedSecretKey
        )
        store.upsertHost(hostA)
        store.upsertHost(hostB)
        store.upsertHost(hostC)

        // Switching Host A from .password -> .sshAgent must defer secret deletion until vault.json persists
        hostA.authMethod = .sshAgent
        store.upsertHost(hostA)
        XCTAssertNil(store.hosts.first(where: { $0.id == hostA.id })?.passwordSecretId)

        // Simulate read-only directory write failure: old secret MUST remain intact in SecretStore!
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: tempDir.path)
        XCTAssertThrowsError(try store.saveNow())
        XCTAssertEqual(try secrets.loadSecret(forKey: secretKey), "secret-1", "Secret must NOT be deleted when vault.json persistence fails")

        // Restore writable directory and save successfully -> old secret is now cleaned up
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: tempDir.path)
        try store.saveNow()
        XCTAssertNil(try secrets.loadSecret(forKey: secretKey))

        // Switching Host C from .password -> .sshAgent must NOT delete sharedSecretKey still referenced by Host B
        hostC.authMethod = .sshAgent
        store.upsertHost(hostC)
        try store.saveNow()
        XCTAssertEqual(try secrets.loadSecret(forKey: sharedSecretKey), "shared-secret")

        // Deleting Host B now leaves sharedSecretKey unreferenced -> deleted once persisted
        store.deleteHost(id: hostB.id)
        store.flushPendingSaveSynchronously()
        XCTAssertNil(try secrets.loadSecret(forKey: sharedSecretKey))

        // Verify delete failure surfaces to lastSaveError and is NOT silently cleared by a subsequent normal save
        struct FailingDeleteSecretStore: SecretStore {
            enum StubError: Error, LocalizedError {
                case deleteFailed
                var errorDescription: String? { "Simulated secret deletion failure" }
            }
            func saveSecret(_ value: String, forKey key: String) throws {}
            func loadSecret(forKey key: String) throws -> String? { "pw" }
            func deleteSecret(forKey key: String) throws { throw StubError.deleteFailed }
        }

        let failingDir = try makeTempDirectory(name: "vault-secret-delete-fail")
        defer { try? FileManager.default.removeItem(at: failingDir) }
        let failingStore = VaultStore(dataDirectory: failingDir, secrets: FailingDeleteSecretStore(), seedSampleDataIfEmpty: false)
        var failHost = Host(
            label: "FailHost",
            hostname: "10.0.2.1",
            username: "ops",
            authMethod: .password,
            passwordSecretId: "pw-fail"
        )
        failingStore.upsertHost(failHost)
        try failingStore.saveNow()
        failHost.authMethod = .sshAgent
        failingStore.upsertHost(failHost)
        try failingStore.saveNow()
        XCTAssertEqual(failingStore.lastSaveError, "Simulated secret deletion failure")

        // Subsequent normal save must NOT silently wipe the unresolved secret cleanup error
        try failingStore.saveNow()
        XCTAssertEqual(failingStore.lastSaveError, "Simulated secret deletion failure")
    }

    @MainActor
    func testVaultStoreImportSnapshotWithReportRepairsReferencesAndIsAtomicOnWriteFailure() throws {
        let tempDir = try makeTempDirectory(name: "vault-import-report")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let existingKeyFile = tempDir.appendingPathComponent("real_id_ed25519")
        try Data("dummy-key".utf8).write(to: existingKeyFile)

        let secrets = InMemorySecretStore()
        try secrets.saveSecret("kept-pass", forKey: "existing-pw")
        try secrets.saveSecret("old-orphan-pass", forKey: "old-host-pw")

        let store = VaultStore(dataDirectory: tempDir, secrets: secrets, seedSampleDataIfEmpty: false)
        let oldHost = Host(
            label: "Old Host",
            hostname: "10.0.0.1",
            authMethod: .password,
            passwordSecretId: "old-host-pw"
        )
        let preservedPwHostId = UUID()
        let existingMatchingPwHost = Host(
            id: preservedPwHostId,
            label: "Valid Pw Host",
            hostname: "10.0.5.6",
            username: "deploy",
            authMethod: .password,
            passwordSecretId: "existing-pw"
        )
        store.upsertHost(oldHost)
        store.upsertHost(existingMatchingPwHost)
        try store.saveNow()

        let missingGroupId = UUID()
        let missingJumpId = UUID()
        let missingKeyId = UUID()
        let missingRuleHostId = UUID()

        let validKey = SSHKeyEntry(
            label: "Present Key",
            privateKeyPath: existingKeyFile.path,
            publicKeyContent: "ssh-ed25519 AAAA",
            keyType: "ed25519",
            fingerprint: "SHA256:present",
            passphraseSecretId: "missing-key-passphrase"
        )
        let missingFileKey = SSHKeyEntry(
            label: "Missing File Key",
            privateKeyPath: tempDir.appendingPathComponent("does-not-exist-key").path,
            publicKeyContent: "ssh-ed25519 BBBB",
            keyType: "ed25519",
            fingerprint: "SHA256:missing",
            passphraseSecretId: nil
        )
        let groupWithBadDefaultKey = HostGroup(
            name: "Broken Group",
            defaultKeyId: missingKeyId
        )
        let selfJumpId = UUID()
        let hostWithDanglingRefs = Host(
            id: selfJumpId,
            label: "Broken Host",
            hostname: "10.0.5.5",
            username: "deploy",
            authMethod: .password,
            keyId: missingKeyId,
            passwordSecretId: "missing-host-pw",
            groupId: missingGroupId,
            jumpHostId: selfJumpId
        )
        let hostWithMissingJump = Host(
            id: preservedPwHostId,
            label: "Valid Pw Host",
            hostname: "10.0.5.6",
            username: "deploy",
            authMethod: .password,
            passwordSecretId: "existing-pw",
            groupId: groupWithBadDefaultKey.id,
            jumpHostId: missingJumpId
        )
        let validRule = PortForwardRule(
            label: "Valid Rule",
            hostId: hostWithMissingJump.id,
            direction: .local,
            localPort: 8080,
            remotePort: 80
        )
        let orphanRule = PortForwardRule(
            label: "Orphan Rule",
            hostId: missingRuleHostId,
            direction: .local,
            localPort: 9090,
            remotePort: 90
        )

        let incomingSnapshot = VaultSnapshot(
            schemaVersion: 1,
            groups: [groupWithBadDefaultKey],
            hosts: [hostWithDanglingRefs, hostWithMissingJump],
            keys: [validKey, missingFileKey],
            snippets: [],
            portForwards: [validRule, orphanRule],
            settings: AppSettings()
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let snapshotData = try encoder.encode(incomingSnapshot)

        let report = try store.importSnapshotWithReport(snapshotData, merge: false)
        // Repaired refs: group.defaultKeyId (1) + host1.groupId (1) + host1.jumpHostId self (1) + host1.keyId (1) + host2.jumpHostId (1) = 5
        XCTAssertEqual(report.repairedReferencesCount, 5)
        XCTAssertEqual(report.removedOrphanRulesCount, 1)
        // Missing secrets: host1.passwordSecretId (1) + validKey.passphraseSecretId (1) = 2
        XCTAssertEqual(report.missingSecretsCount, 2)
        // Missing key files: missingFileKey (1)
        XCTAssertEqual(report.missingKeyFilesCount, 1)

        XCTAssertNil(store.groups[0].defaultKeyId)
        let repairedHost1 = try XCTUnwrap(store.hosts.first(where: { $0.id == selfJumpId }))
        XCTAssertNil(repairedHost1.groupId)
        XCTAssertNil(repairedHost1.jumpHostId)
        XCTAssertNil(repairedHost1.keyId)
        XCTAssertNil(repairedHost1.passwordSecretId)

        let repairedHost2 = try XCTUnwrap(store.hosts.first(where: { $0.id == hostWithMissingJump.id }))
        XCTAssertEqual(repairedHost2.passwordSecretId, "existing-pw")
        XCTAssertNil(repairedHost2.jumpHostId)
        XCTAssertEqual(store.portForwards.map(\.id), [validRule.id])

        // Old secret no longer referenced after replace-import must be cleaned up
        XCTAssertNil(try secrets.loadSecret(forKey: "old-host-pw"))
        XCTAssertEqual(try secrets.loadSecret(forKey: "existing-pw"), "kept-pass")

        // Disk write failure (read-only directory) must preserve existing state & isCorruptVaultLocked!
        let lockedDir = try makeTempDirectory(name: "vault-import-readonly")
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: lockedDir.path)
            try? FileManager.default.removeItem(at: lockedDir)
        }
        let corruptVaultURL = lockedDir.appendingPathComponent("vault.json")
        try "{corrupt".write(to: corruptVaultURL, atomically: true, encoding: .utf8)

        let lockedStore = VaultStore(dataDirectory: lockedDir, secrets: InMemorySecretStore(), seedSampleDataIfEmpty: false)
        XCTAssertTrue(lockedStore.isCorruptVaultLocked)
        let originalLoadError = lockedStore.lastLoadError
        XCTAssertTrue(lockedStore.hosts.isEmpty)

        // Make directory read-only so atomic write fails
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: lockedDir.path)
        XCTAssertThrowsError(try lockedStore.importSnapshotWithReport(snapshotData, merge: false))

        // In-memory state & corrupt lock MUST remain untouched after failed write!
        XCTAssertTrue(lockedStore.isCorruptVaultLocked)
        XCTAssertEqual(lockedStore.lastLoadError, originalLoadError)
        XCTAssertTrue(lockedStore.hosts.isEmpty)
        XCTAssertNotNil(lockedStore.lastSaveError)
    }

    @MainActor
    func testVaultStoreDuplicateEntityIDRejectionAndCorruptLock() throws {
        let dupGroupId = UUID()
        let g1 = HostGroup(id: dupGroupId, name: "Group A")
        let g2 = HostGroup(id: dupGroupId, name: "Group B")
        let dupSnapshot = VaultSnapshot(
            schemaVersion: 1,
            groups: [g1, g2],
            hosts: [],
            keys: [],
            snippets: [],
            portForwards: [],
            settings: AppSettings()
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let dupData = try encoder.encode(dupSnapshot)

        // 1. Importing a snapshot with duplicate HostGroup.id must throw duplicateEntityID and keep store unchanged
        let importDir = try makeTempDirectory(name: "vault-dup-import")
        defer { try? FileManager.default.removeItem(at: importDir) }
        let store = VaultStore(dataDirectory: importDir, secrets: InMemorySecretStore(), seedSampleDataIfEmpty: false)
        let existingHost = Host(label: "Safe Host", hostname: "10.0.0.5")
        store.upsertHost(existingHost)
        try store.saveNow()

        XCTAssertThrowsError(try store.importSnapshotWithReport(dupData, merge: false)) { error in
            guard case VaultStoreError.duplicateEntityID(let collection, let id) = error else {
                XCTFail("Expected VaultStoreError.duplicateEntityID, got \(error)")
                return
            }
            XCTAssertEqual(collection, "groups")
            XCTAssertEqual(id, dupGroupId)
        }
        XCTAssertEqual(store.hosts.map(\.id), [existingHost.id])
        XCTAssertTrue(store.groups.isEmpty)

        // 2. Loading on-disk vault.json with duplicate HostGroup.id must lock corrupt vault & create backup
        let diskDir = try makeTempDirectory(name: "vault-dup-disk")
        defer { try? FileManager.default.removeItem(at: diskDir) }
        let vaultURL = diskDir.appendingPathComponent("vault.json")
        try dupData.write(to: vaultURL, options: .atomic)

        let loadedStore = VaultStore(dataDirectory: diskDir, secrets: InMemorySecretStore(), seedSampleDataIfEmpty: true)
        XCTAssertTrue(loadedStore.isCorruptVaultLocked)
        XCTAssertNotNil(loadedStore.lastLoadError)
        XCTAssertTrue(loadedStore.groups.isEmpty)
        let files = try FileManager.default.contentsOfDirectory(atPath: diskDir.path)
        XCTAssertTrue(files.contains(where: { $0.hasPrefix("vault.corrupt-") && $0.hasSuffix(".json") }))
    }

    @MainActor
    func testVaultStoreImportAbortsOnSecretStoreLoadErrorWithoutWipingSecrets() throws {
        struct FailingLoadSecretStore: SecretStore {
            enum StubError: Error, LocalizedError {
                case corruptKey
                var errorDescription: String? { "Simulated corrupt secret key" }
            }
            func saveSecret(_ value: String, forKey key: String) throws {}
            func loadSecret(forKey key: String) throws -> String? { throw StubError.corruptKey }
            func deleteSecret(forKey key: String) throws {}
        }

        let tempDir = try makeTempDirectory(name: "vault-secret-load-fail")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let store = VaultStore(dataDirectory: tempDir, secrets: FailingLoadSecretStore(), seedSampleDataIfEmpty: false)
        let existingHost = Host(
            label: "Existing PW Host",
            hostname: "10.0.8.1",
            username: "ops",
            authMethod: .password,
            passwordSecretId: "keep-my-secret-id"
        )
        store.upsertHost(existingHost)
        try store.saveNow()

        let incomingHost = Host(
            label: "Incoming Host",
            hostname: "10.0.8.2",
            username: "ops",
            authMethod: .sshAgent
        )
        let incoming = VaultSnapshot(
            schemaVersion: 1,
            groups: [],
            hosts: [incomingHost],
            keys: [],
            snippets: [],
            portForwards: [],
            settings: AppSettings()
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(incoming)

        // Merge import validates existingHost.passwordSecretId -> loadSecret throws -> must abort & preserve existingHost.passwordSecretId!
        XCTAssertThrowsError(try store.importSnapshotWithReport(data, merge: true))
        XCTAssertEqual(store.hosts.count, 1)
        XCTAssertEqual(store.hosts[0].id, existingHost.id)
        XCTAssertEqual(store.hosts[0].passwordSecretId, "keep-my-secret-id")
    }

    func testSFTPEndpointIdentityAndTunnelBindingIdentity() {
        let jumpA = Host(label: "Bastion A", hostname: "Bastion.Example.COM", port: 2222, username: "ops", authMethod: .privateKey)
        let jumpB = Host(label: "Bastion B", hostname: "bastion2.example.com", port: 2222, username: "ops", authMethod: .privateKey)

        let baseHost = Host(
            label: "Prod 1",
            hostname: "Prod.Example.COM ",
            port: 22,
            username: " deploy ",
            authMethod: .privateKey,
            groupId: UUID(),
            startupSnippet: "ls -la",
            themeId: "dracula",
            keepAliveSeconds: 30,
            compression: false,
            isFavorite: false,
            sortOrder: 0,
            notes: "initial notes"
        )
        var cosmeticHost = baseHost
        cosmeticHost.label = "Prod 1 Renamed"
        cosmeticHost.notes = "updated notes"
        cosmeticHost.isFavorite = true
        cosmeticHost.sortOrder = 99
        cosmeticHost.themeId = "nord"
        cosmeticHost.startupSnippet = "whoami"
        cosmeticHost.groupId = UUID()
        cosmeticHost.lastConnectedAt = Date()
        cosmeticHost.updatedAt = Date().addingTimeInterval(60)

        let config1 = SSHResolvedConfig(
            host: baseHost,
            jump: SSHJumpConfig(host: jumpA, privateKeyPath: "~/.ssh/jump_key"),
            privateKeyPath: "~/.ssh/id_ed25519"
        )
        let configCosmetic = SSHResolvedConfig(
            host: cosmeticHost,
            jump: SSHJumpConfig(host: jumpA, privateKeyPath: "~/.ssh/jump_key"),
            privateKeyPath: "~/.ssh/id_ed25519"
        )
        XCTAssertEqual(config1.endpointIdentity, configCosmetic.endpointIdentity)

        // Changing hostname, port (including 0 vs 22), username, or jump must change endpointIdentity
        var changedHost = baseHost
        changedHost.port = 2200
        let configPortChanged = SSHResolvedConfig(host: changedHost, jump: SSHJumpConfig(host: jumpA, privateKeyPath: "~/.ssh/jump_key"), privateKeyPath: "~/.ssh/id_ed25519")
        XCTAssertNotEqual(config1.endpointIdentity, configPortChanged.endpointIdentity)

        var inheritedPortHost = baseHost
        inheritedPortHost.port = 0
        let configInheritedPort = SSHResolvedConfig(host: inheritedPortHost, jump: SSHJumpConfig(host: jumpA, privateKeyPath: "~/.ssh/jump_key"), privateKeyPath: "~/.ssh/id_ed25519")
        XCTAssertEqual(config1.endpointIdentity.port, 22)
        XCTAssertNil(configInheritedPort.endpointIdentity.port)
        XCTAssertNotEqual(config1.endpointIdentity, configInheritedPort.endpointIdentity)

        let configJumpChanged = SSHResolvedConfig(host: baseHost, jump: SSHJumpConfig(host: jumpB, privateKeyPath: "~/.ssh/jump_key"), privateKeyPath: "~/.ssh/id_ed25519")
        XCTAssertNotEqual(config1.endpointIdentity, configJumpChanged.endpointIdentity)

        // Jump port 0 (inherited from ssh_config) vs explicit 22 must be distinct in SFTPEndpointIdentity
        let jumpPort0 = Host(id: jumpA.id, label: "Bastion A", hostname: "bastion.example.com", port: 0, username: "ops", authMethod: .privateKey)
        let jumpPort22 = Host(id: jumpA.id, label: "Bastion A", hostname: "bastion.example.com", port: 22, username: "ops", authMethod: .privateKey)
        let cfgJump0 = SSHResolvedConfig(host: baseHost, jump: SSHJumpConfig(host: jumpPort0))
        let cfgJump22 = SSHResolvedConfig(host: baseHost, jump: SSHJumpConfig(host: jumpPort22))
        XCTAssertNil(cfgJump0.endpointIdentity.jumpPort)
        XCTAssertEqual(cfgJump22.endpointIdentity.jumpPort, 22)
        XCTAssertNotEqual(cfgJump0.endpointIdentity, cfgJump22.endpointIdentity)

        // TunnelBindingIdentity ignores rule label / autoStart and host cosmetic fields
        let rule1 = PortForwardRule(label: "Web", hostId: baseHost.id, direction: .local, bindAddress: "", localPort: 8080, remoteHost: "", remotePort: 80, autoStart: false)
        var ruleCosmetic = rule1
        ruleCosmetic.label = "Web Renamed"
        ruleCosmetic.bindAddress = "127.0.0.1"
        ruleCosmetic.remoteHost = "127.0.0.1"
        ruleCosmetic.autoStart = true

        XCTAssertEqual(TunnelBindingIdentity(rule: rule1, config: config1), TunnelBindingIdentity(rule: ruleCosmetic, config: configCosmetic))

        var rulePortChanged = rule1
        rulePortChanged.localPort = 8081
        XCTAssertNotEqual(TunnelBindingIdentity(rule: rule1, config: config1), TunnelBindingIdentity(rule: rulePortChanged, config: config1))

        // Dynamic rule normalizes remoteHost/remotePort
        let dyn1 = PortForwardRule(label: "SOCKS", hostId: baseHost.id, direction: .dynamic, bindAddress: "127.0.0.1", localPort: 1080, remoteHost: "10.0.0.1", remotePort: 9999)
        let dyn2 = PortForwardRule(id: dyn1.id, label: "SOCKS 2", hostId: baseHost.id, direction: .dynamic, bindAddress: "", localPort: 1080, remoteHost: "127.0.0.1", remotePort: 0)
        XCTAssertEqual(TunnelBindingIdentity(rule: dyn1, config: config1), TunnelBindingIdentity(rule: dyn2, config: configCosmetic))
    }

    @MainActor
    func testVaultStoreBackupRestorePreventsPasswordRebindToOldEndpoint() throws {
        // 1-3. Host UUID migrates 10.0.0.1 -> 10.0.0.2 and overwrites password under same secretId;
        // restoring old backup (both merge: true and merge: false) MUST clear passwordSecretId!
        for mergeMode in [true, false] {
            let dir = try makeTempDirectory(name: "vault-rebind-host-\(mergeMode)")
            defer { try? FileManager.default.removeItem(at: dir) }

            let secrets = InMemorySecretStore()
            let store = VaultStore(dataDirectory: dir, secrets: secrets, seedSampleDataIfEmpty: false)
            let sharedHostId = UUID()
            let secretId = "host-pw-\(sharedHostId.uuidString)"

            let hostA = Host(
                id: sharedHostId,
                label: "Server A",
                hostname: "10.0.0.1",
                port: 22,
                username: "ops",
                authMethod: .password,
                passwordSecretId: secretId
            )
            try secrets.saveSecret("pw-A", forKey: secretId)
            store.upsertHost(hostA)
            try store.saveNow()

            let backupA = try store.exportSnapshotData()

            // Migrate same host UUID to Server B and overwrite password in place under same secretId
            var hostB = hostA
            hostB.label = "Server B"
            hostB.hostname = "10.0.0.2"
            try secrets.saveSecret("pw-B", forKey: secretId)
            store.upsertHost(hostB)
            try store.saveNow()

            let report = try store.importSnapshotWithReport(backupA, merge: mergeMode)
            let restored = try XCTUnwrap(store.hosts.first(where: { $0.id == sharedHostId }))
            XCTAssertEqual(restored.hostname, "10.0.0.1")
            XCTAssertNil(restored.passwordSecretId, "Restoring old endpoint (merge=\(mergeMode)) must NOT keep live secretId from 10.0.0.2")
            XCTAssertEqual(report.missingSecretsCount, 1)
            // Orphan cleanup also deletes the unreferenced pw-B secret so it cannot be recovered
            XCTAssertNil(try secrets.loadSecret(forKey: secretId))
        }

        // 4. Jump route changed (same target IP, jump-a -> jump-b) then restore old backup -> must clear passwordSecretId
        do {
            let dir = try makeTempDirectory(name: "vault-rebind-jump")
            defer { try? FileManager.default.removeItem(at: dir) }

            let secrets = InMemorySecretStore()
            let store = VaultStore(dataDirectory: dir, secrets: secrets, seedSampleDataIfEmpty: false)

            let jumpA = Host(label: "Jump A", hostname: "jump-a.internal", port: 22, username: "bastion")
            let jumpB = Host(label: "Jump B", hostname: "jump-b.internal", port: 22, username: "bastion")
            let targetId = UUID()
            let secretId = "host-jump-pw-\(targetId.uuidString)"
            var target = Host(
                id: targetId,
                label: "Private Box",
                hostname: "10.20.0.5",
                port: 22,
                username: "ops",
                authMethod: .password,
                passwordSecretId: secretId,
                jumpHostId: jumpA.id
            )
            try secrets.saveSecret("pw-via-jump-a", forKey: secretId)
            store.upsertHosts([jumpA, jumpB, target])
            try store.saveNow()
            let backupViaJumpA = try store.exportSnapshotData()

            // Switch jump route to jumpB and overwrite secret
            target.jumpHostId = jumpB.id
            try secrets.saveSecret("pw-via-jump-b", forKey: secretId)
            store.upsertHost(target)
            try store.saveNow()

            let report = try store.importSnapshotWithReport(backupViaJumpA, merge: false)
            let restored = try XCTUnwrap(store.hosts.first(where: { $0.id == targetId }))
            XCTAssertEqual(restored.jumpHostId, jumpA.id)
            XCTAssertNil(restored.passwordSecretId, "Restoring backup with different jump route must clear passwordSecretId")
            XCTAssertEqual(report.missingSecretsCount, 1)
            XCTAssertNil(try secrets.loadSecret(forKey: secretId))
        }

        // 5. Same endpoint with only cosmetic changes (notes / label / sortOrder) -> preserves passwordSecretId & secret!
        for mergeMode in [true, false] {
            let dir = try makeTempDirectory(name: "vault-rebind-cosmetic-\(mergeMode)")
            defer { try? FileManager.default.removeItem(at: dir) }

            let secrets = InMemorySecretStore()
            let store = VaultStore(dataDirectory: dir, secrets: secrets, seedSampleDataIfEmpty: false)
            let hostId = UUID()
            let secretId = "host-cosmetic-pw-\(hostId.uuidString)"

            let originalHost = Host(
                id: hostId,
                label: "Original Label",
                hostname: "10.0.0.1",
                port: 22,
                username: "ops",
                authMethod: .password,
                passwordSecretId: secretId,
                sortOrder: 0,
                notes: "before"
            )
            try secrets.saveSecret("same-endpoint-pw", forKey: secretId)
            store.upsertHost(originalHost)
            try store.saveNow()
            let backup = try store.exportSnapshotData()

            var edited = originalHost
            edited.label = "Edited Label"
            edited.notes = "after"
            edited.sortOrder = 5
            store.upsertHost(edited)
            try store.saveNow()

            let report = try store.importSnapshotWithReport(backup, merge: mergeMode)
            let restored = try XCTUnwrap(store.hosts.first(where: { $0.id == hostId }))
            XCTAssertEqual(restored.passwordSecretId, secretId, "Same endpoint cosmetic restore (merge=\(mergeMode)) must preserve passwordSecretId")
            XCTAssertEqual(report.missingSecretsCount, 0)
            XCTAssertEqual(try secrets.loadSecret(forKey: secretId), "same-endpoint-pw")
        }

        // 6. port <= 0 (inherited from ~/.ssh/config) MUST NOT be treated as identical to explicit port == 22!
        for mergeMode in [true, false] {
            // 6a. Backup has explicit port=22, local migrated to port=0 (e.g. ssh_config Port 2222) -> restore clears secret
            do {
                let dir = try makeTempDirectory(name: "vault-rebind-port-22-to-0-\(mergeMode)")
                defer { try? FileManager.default.removeItem(at: dir) }

                let secrets = InMemorySecretStore()
                let store = VaultStore(dataDirectory: dir, secrets: secrets, seedSampleDataIfEmpty: false)
                let hostId = UUID()
                let secretId = "host-port22-pw-\(hostId.uuidString)"

                let hostPort22 = Host(
                    id: hostId,
                    label: "Alias Box",
                    hostname: "alias-box",
                    port: 22,
                    username: "ops",
                    authMethod: .password,
                    passwordSecretId: secretId
                )
                try secrets.saveSecret("pw-port-22", forKey: secretId)
                store.upsertHost(hostPort22)
                try store.saveNow()
                let backupPort22 = try store.exportSnapshotData()

                var hostPort0 = hostPort22
                hostPort0.port = 0
                try secrets.saveSecret("pw-ssh-config-2222", forKey: secretId)
                store.upsertHost(hostPort0)
                try store.saveNow()

                let report = try store.importSnapshotWithReport(backupPort22, merge: mergeMode)
                let restored = try XCTUnwrap(store.hosts.first(where: { $0.id == hostId }))
                XCTAssertEqual(restored.port, 22)
                XCTAssertNil(restored.passwordSecretId, "Restoring port=22 over port=0 (merge=\(mergeMode)) must clear passwordSecretId")
                XCTAssertEqual(report.missingSecretsCount, 1)
                XCTAssertNil(try secrets.loadSecret(forKey: secretId))
            }

            // 6b. Reverse direction: backup has port=0, local migrated to explicit port=22 -> restore clears secret
            do {
                let dir = try makeTempDirectory(name: "vault-rebind-port-0-to-22-\(mergeMode)")
                defer { try? FileManager.default.removeItem(at: dir) }

                let secrets = InMemorySecretStore()
                let store = VaultStore(dataDirectory: dir, secrets: secrets, seedSampleDataIfEmpty: false)
                let hostId = UUID()
                let secretId = "host-port0-pw-\(hostId.uuidString)"

                let hostPort0 = Host(
                    id: hostId,
                    label: "Alias Box",
                    hostname: "alias-box",
                    port: 0,
                    username: "ops",
                    authMethod: .password,
                    passwordSecretId: secretId
                )
                try secrets.saveSecret("pw-ssh-config-2222", forKey: secretId)
                store.upsertHost(hostPort0)
                try store.saveNow()
                let backupPort0 = try store.exportSnapshotData()

                var hostPort22 = hostPort0
                hostPort22.port = 22
                try secrets.saveSecret("pw-explicit-22", forKey: secretId)
                store.upsertHost(hostPort22)
                try store.saveNow()

                let report = try store.importSnapshotWithReport(backupPort0, merge: mergeMode)
                let restored = try XCTUnwrap(store.hosts.first(where: { $0.id == hostId }))
                XCTAssertEqual(restored.port, 0)
                XCTAssertNil(restored.passwordSecretId, "Restoring port=0 over port=22 (merge=\(mergeMode)) must clear passwordSecretId")
                XCTAssertEqual(report.missingSecretsCount, 1)
                XCTAssertNil(try secrets.loadSecret(forKey: secretId))
            }

            // 6c. Same port=0 with only notes/label changed -> preserves passwordSecretId & password!
            do {
                let dir = try makeTempDirectory(name: "vault-rebind-port-0-same-\(mergeMode)")
                defer { try? FileManager.default.removeItem(at: dir) }

                let secrets = InMemorySecretStore()
                let store = VaultStore(dataDirectory: dir, secrets: secrets, seedSampleDataIfEmpty: false)
                let hostId = UUID()
                let secretId = "host-port0-same-pw-\(hostId.uuidString)"

                let hostPort0 = Host(
                    id: hostId,
                    label: "Alias Box",
                    hostname: "alias-box",
                    port: 0,
                    username: "ops",
                    authMethod: .password,
                    passwordSecretId: secretId,
                    notes: "v1"
                )
                try secrets.saveSecret("pw-same-port0", forKey: secretId)
                store.upsertHost(hostPort0)
                try store.saveNow()
                let backupPort0 = try store.exportSnapshotData()

                var edited = hostPort0
                edited.notes = "v2"
                store.upsertHost(edited)
                try store.saveNow()

                let report = try store.importSnapshotWithReport(backupPort0, merge: mergeMode)
                let restored = try XCTUnwrap(store.hosts.first(where: { $0.id == hostId }))
                XCTAssertEqual(restored.port, 0)
                XCTAssertEqual(restored.passwordSecretId, secretId, "Same port=0 cosmetic restore (merge=\(mergeMode)) must preserve passwordSecretId")
                XCTAssertEqual(report.missingSecretsCount, 0)
                XCTAssertEqual(try secrets.loadSecret(forKey: secretId), "pw-same-port0")
            }

            // 6d. Jump host port changed between 0 <-> 22 must invalidate dependent target host's passwordSecretId
            do {
                let dir = try makeTempDirectory(name: "vault-rebind-jump-port-0-vs-22-\(mergeMode)")
                defer { try? FileManager.default.removeItem(at: dir) }

                let secrets = InMemorySecretStore()
                let store = VaultStore(dataDirectory: dir, secrets: secrets, seedSampleDataIfEmpty: false)
                let jumpId = UUID()
                let targetId = UUID()
                let targetSecretId = "target-jump-port-pw-\(targetId.uuidString)"

                let jumpPort22 = Host(id: jumpId, label: "Bastion", hostname: "bastion", port: 22, username: "ops")
                let target = Host(
                    id: targetId,
                    label: "Target",
                    hostname: "10.30.0.5",
                    port: 22,
                    username: "deploy",
                    authMethod: .password,
                    passwordSecretId: targetSecretId,
                    jumpHostId: jumpId
                )
                try secrets.saveSecret("pw-via-jump-22", forKey: targetSecretId)
                store.upsertHosts([jumpPort22, target])
                try store.saveNow()
                let backupJump22 = try store.exportSnapshotData()

                // Change jump host port from 22 -> 0 (inherits ssh_config Port 2222) and overwrite target password
                var jumpPort0 = jumpPort22
                jumpPort0.port = 0
                try secrets.saveSecret("pw-via-jump-2222", forKey: targetSecretId)
                store.upsertHost(jumpPort0)
                try store.saveNow()

                let report = try store.importSnapshotWithReport(backupJump22, merge: mergeMode)
                let restoredTarget = try XCTUnwrap(store.hosts.first(where: { $0.id == targetId }))
                let restoredJump = try XCTUnwrap(store.hosts.first(where: { $0.id == jumpId }))
                XCTAssertEqual(restoredJump.port, 22)
                XCTAssertNil(restoredTarget.passwordSecretId, "Restoring jump port=22 over jump port=0 (merge=\(mergeMode)) must clear target passwordSecretId")
                XCTAssertEqual(report.missingSecretsCount, 1)
                XCTAssertNil(try secrets.loadSecret(forKey: targetSecretId))
            }
        }
    }

    @MainActor
    func testVaultStoreDefaultsToEmptyAndLoadsSampleDataOnDemand() throws {
        let tempDir = try makeTempDirectory(name: "vault-empty-default")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let store = VaultStore(dataDirectory: tempDir, secrets: InMemorySecretStore())
        XCTAssertTrue(store.groups.isEmpty)
        XCTAssertTrue(store.hosts.isEmpty)
        XCTAssertTrue(store.keys.isEmpty)
        XCTAssertTrue(store.snippets.isEmpty)
        XCTAssertTrue(store.portForwards.isEmpty)

        // Loading sample data merges cleanly and preserves user-created records
        let userSnippet = Snippet(label: "User Custom", command: "echo custom")
        store.upsertSnippet(userSnippet)
        try store.loadSampleData(merge: true)

        XCTAssertGreaterThanOrEqual(store.snippets.count, 35)
        XCTAssertEqual(store.hosts.count, 4)
        XCTAssertTrue(store.snippets.contains(where: { $0.id == userSnippet.id }))

        // Re-loading sample data is idempotent without duplicating sample IDs
        let countAfterFirstLoad = store.snippets.count
        try store.loadSampleData(merge: true)
        XCTAssertEqual(store.snippets.count, countAfterFirstLoad)
    }

    @MainActor
    func testVaultStoreBatchDeleteHostsImpactMoveAndOrphanSecretCleanup() throws {
        let tempDir = try makeTempDirectory(name: "vault-batch-hosts")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let secrets = InMemorySecretStore()
        let store = VaultStore(dataDirectory: tempDir, secrets: secrets)

        let prodGroup = HostGroup(name: "生产", sortOrder: 0)
        let testGroup = HostGroup(name: "测试", sortOrder: 1)
        store.upsertGroup(prodGroup)
        store.upsertGroup(testGroup)

        let jumpHost = Host(
            label: "Bastion",
            hostname: "10.0.0.1",
            authMethod: .password,
            passwordSecretId: "secret-bastion",
            groupId: prodGroup.id
        )
        let deletedChild = Host(
            label: "Deleted Child",
            hostname: "10.0.0.2",
            authMethod: .password,
            passwordSecretId: "secret-child",
            groupId: prodGroup.id,
            jumpHostId: jumpHost.id
        )
        let survivingDependent = Host(
            label: "Surviving App",
            hostname: "10.0.0.3",
            groupId: prodGroup.id,
            jumpHostId: jumpHost.id
        )
        try secrets.saveSecret("pw1", forKey: "secret-bastion")
        try secrets.saveSecret("pw2", forKey: "secret-child")
        store.upsertHosts([jumpHost, deletedChild, survivingDependent])

        let ruleOnJump = PortForwardRule(
            label: "Bastion Tunnel",
            hostId: jumpHost.id,
            direction: .local,
            localPort: 18080,
            remoteHost: "127.0.0.1",
            remotePort: 8080
        )
        let ruleOnSurvivor = PortForwardRule(
            label: "Survivor Tunnel",
            hostId: survivingDependent.id,
            direction: .local,
            localPort: 18081,
            remoteHost: "127.0.0.1",
            remotePort: 8081
        )
        store.upsertPortForward(ruleOnJump)
        store.upsertPortForward(ruleOnSurvivor)

        // Batch move hosts to another group & out of group
        store.moveHosts(ids: [jumpHost.id, deletedChild.id], toGroupId: testGroup.id)
        XCTAssertEqual(store.hosts.first(where: { $0.id == jumpHost.id })?.groupId, testGroup.id)
        XCTAssertEqual(store.hosts.first(where: { $0.id == deletedChild.id })?.groupId, testGroup.id)
        XCTAssertEqual(store.hosts.first(where: { $0.id == survivingDependent.id })?.groupId, prodGroup.id)

        // Invalid group ID is ignored
        store.moveHosts(ids: [survivingDependent.id], toGroupId: UUID())
        XCTAssertEqual(store.hosts.first(where: { $0.id == survivingDependent.id })?.groupId, prodGroup.id)

        // Ungrouping with nil clears groupId
        store.moveHosts(ids: [deletedChild.id], toGroupId: nil)
        XCTAssertNil(store.hosts.first(where: { $0.id == deletedChild.id })?.groupId)

        // Impact analysis counts only surviving jump-host dependents (not deletedChild)
        let deleteIds: Set<UUID> = [jumpHost.id, deletedChild.id]
        let impact = store.hostDeletionImpact(for: deleteIds)
        XCTAssertEqual(impact.hostCount, 2)
        XCTAssertEqual(impact.affectedPortForwardCount, 1)
        XCTAssertEqual(impact.affectedJumpHostDependentCount, 1)

        // Atomic batch delete cleans hosts, port forwards, jump references, and orphan secrets on flush
        store.deleteHosts(ids: deleteIds)
        store.flushPendingSaveSynchronously()

        XCTAssertEqual(store.hosts.map(\.id), [survivingDependent.id])
        XCTAssertNil(store.hosts.first?.jumpHostId)
        XCTAssertEqual(store.portForwards.map(\.id), [ruleOnSurvivor.id])
        XCTAssertNil(try secrets.loadSecret(forKey: "secret-bastion"))
        XCTAssertNil(try secrets.loadSecret(forKey: "secret-child"))
    }

    @MainActor
    func testVaultStoreBatchSnippetDeleteAndCategoryUpdate() throws {
        let tempDir = try makeTempDirectory(name: "vault-batch-snippets")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let store = VaultStore(dataDirectory: tempDir, secrets: InMemorySecretStore())
        let s1 = Snippet(label: "Logs", command: "docker logs -f app", category: "Docker")
        let s2 = Snippet(label: "Ps", command: "docker ps", category: "Docker")
        let s3 = Snippet(label: "Top", command: "htop", category: "系统")
        store.upsertSnippet(s1)
        store.upsertSnippet(s2)
        store.upsertSnippet(s3)

        store.updateSnippetsCategory(ids: [s1.id, s2.id], category: "容器运维")
        XCTAssertEqual(store.snippets.first(where: { $0.id == s1.id })?.category, "容器运维")
        XCTAssertEqual(store.snippets.first(where: { $0.id == s2.id })?.category, "容器运维")
        XCTAssertEqual(store.snippets.first(where: { $0.id == s3.id })?.category, "系统")

        // Blank category normalizes to 未分组
        store.updateSnippetsCategory(ids: [s3.id], category: "   ")
        XCTAssertEqual(store.snippets.first(where: { $0.id == s3.id })?.category, "未分组")

        // Batch delete removes selected snippets in one operation
        store.deleteSnippets(ids: [s1.id, s3.id])
        store.flushPendingSaveSynchronously()

        let reloaded = VaultStore(dataDirectory: tempDir, secrets: InMemorySecretStore())
        XCTAssertEqual(reloaded.snippets.map(\.id), [s2.id])
        XCTAssertEqual(reloaded.snippets.first?.category, "容器运维")
    }

    @MainActor
    func testSnippetSubCategoryCodableAndVaultStoreOperations() throws {
        // Legacy JSON without subCategory decodes cleanly with nil subCategory
        let legacyJSON = """
        {
          "id": "00000000-0000-0000-0000-000000000042",
          "label": "Old Snippet",
          "command": "docker ps",
          "category": "Docker"
        }
        """
        let legacySnippet = try JSONDecoder().decode(Snippet.self, from: Data(legacyJSON.utf8))
        XCTAssertNil(legacySnippet.subCategory)
        XCTAssertEqual(legacySnippet.categoryDisplayPath, "Docker")

        // Blank subCategory normalizes to nil; non-empty trims whitespace
        let trimmedBlank = Snippet(label: "A", command: "ls", category: "Docker", subCategory: "   ")
        XCTAssertNil(trimmedBlank.subCategory)
        let withSub = Snippet(label: "B", command: "docker compose up -d", category: "Docker", subCategory: "  Compose ")
        XCTAssertEqual(withSub.subCategory, "Compose")
        XCTAssertEqual(withSub.categoryDisplayPath, "Docker / Compose")

        let tempDir = try makeTempDirectory(name: "vault-snippet-subfolders")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let store = VaultStore(dataDirectory: tempDir, secrets: InMemorySecretStore())
        let s1 = Snippet(label: "Up", command: "docker compose up -d", category: "Docker", subCategory: "Compose")
        let s2 = Snippet(label: "Logs", command: "docker compose logs -f", category: "Docker", subCategory: "Compose")
        let s3 = Snippet(label: "Prune", command: "docker system prune -f", category: "Docker", subCategory: nil)
        let s4 = Snippet(label: "K8s Compose", command: "kubectl get pods", category: "K8s", subCategory: "Compose")
        store.upsertSnippet(s1)
        store.upsertSnippet(s2)
        store.upsertSnippet(s3)
        store.upsertSnippet(s4)

        // Rename sub-folder only affects snippets inside the matching primary category
        store.renameSnippetSubCategory(inCategory: "Docker", from: "Compose", to: "编排")
        XCTAssertEqual(store.snippets.first(where: { $0.id == s1.id })?.subCategory, "编排")
        XCTAssertEqual(store.snippets.first(where: { $0.id == s2.id })?.subCategory, "编排")
        XCTAssertNil(store.snippets.first(where: { $0.id == s3.id })?.subCategory)
        XCTAssertEqual(store.snippets.first(where: { $0.id == s4.id })?.subCategory, "Compose")

        // Batch update moves snippet into sub-folder
        store.updateSnippetsCategory(ids: [s3.id], category: "Docker", subCategory: "清理")
        XCTAssertEqual(store.snippets.first(where: { $0.id == s3.id })?.subCategory, "清理")

        // Dissolve sub-folder returns snippets to parent category root without deleting them
        store.dissolveSnippetSubCategory(inCategory: "Docker", name: "编排")
        XCTAssertNil(store.snippets.first(where: { $0.id == s1.id })?.subCategory)
        XCTAssertNil(store.snippets.first(where: { $0.id == s2.id })?.subCategory)
        XCTAssertEqual(store.snippets.first(where: { $0.id == s1.id })?.category, "Docker")

        // Persistence round-trip preserves subCategory
        store.flushPendingSaveSynchronously()
        let reloaded = VaultStore(dataDirectory: tempDir, secrets: InMemorySecretStore())
        XCTAssertEqual(reloaded.snippets.first(where: { $0.id == s3.id })?.subCategory, "清理")
        XCTAssertEqual(reloaded.snippets.first(where: { $0.id == s4.id })?.subCategory, "Compose")
        XCTAssertNil(reloaded.snippets.first(where: { $0.id == s1.id })?.subCategory)
    }

    @MainActor
    func testVaultStoreFlushPendingSaveCleansOrphanSecretsAfterBackgroundSaveStarts() async throws {
        let tempDir = try makeTempDirectory(name: "vault-flush-orphan-race")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let secrets = InMemorySecretStore()
        try secrets.saveSecret("top-secret", forKey: "race-secret-1")
        let store = VaultStore(dataDirectory: tempDir, secrets: secrets)
        let host = Host(
            label: "RaceHost",
            hostname: "10.0.0.5",
            authMethod: .password,
            passwordSecretId: "race-secret-1"
        )
        store.upsertHost(host)
        store.flushPendingSaveSynchronously()

        store.deleteHosts(ids: [host.id])
        // Use a tiny debounce (10ms) so dispatchBackgroundSave starts and clears hasPendingSave
        store.scheduleSave(delayMilliseconds: 10)
        try await Task.sleep(nanoseconds: 35_000_000)

        store.flushPendingSaveSynchronously()
        XCTAssertNil(try secrets.loadSecret(forKey: "race-secret-1"))
    }

    @MainActor
    func testVaultStoreUpsertHostsAssignsSortOrderAfterManualOrdering() throws {
        let tempDir = try makeTempDirectory(name: "vault-upserthosts-sortorder")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let store = VaultStore(dataDirectory: tempDir, secrets: InMemorySecretStore())
        let h1 = Host(label: "A", hostname: "10.0.0.1")
        let h2 = Host(label: "B", hostname: "10.0.0.2")
        store.upsertHosts([h1, h2])
        store.moveVaultEntry(.host(h2.id), toTargetId: .localTerminal)

        let h3 = Host(label: "C", hostname: "10.0.0.3")
        let h4 = Host(label: "D", hostname: "10.0.0.4")
        store.upsertHosts([h3, h4])

        let sortOrders = Dictionary(uniqueKeysWithValues: store.hosts.map { ($0.label, $0.sortOrder) })
        XCTAssertNotNil(sortOrders["C"] ?? nil)
        XCTAssertNotNil(sortOrders["D"] ?? nil)
        XCTAssertGreaterThan(sortOrders["C"]!!, store.settings.localTerminalSortOrder ?? -1)
        XCTAssertGreaterThan(sortOrders["D"]!!, sortOrders["C"]!!)
    }

    @MainActor
    func testVaultStoreSnippetCategoryConsistencyAndBlankSubFolderRenameGuard() throws {
        let tempDir = try makeTempDirectory(name: "vault-snippet-blank-guard")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        XCTAssertEqual(Snippet.normalizeCategory("   "), "未分组")
        let blankSnippet = Snippet(label: "Blank", command: "uptime", category: "  ", subCategory: "Sub")
        XCTAssertEqual(blankSnippet.categoryDisplayPath, "未分组 / Sub")

        let store = VaultStore(dataDirectory: tempDir, secrets: InMemorySecretStore())
        store.upsertSnippet(blankSnippet)
        XCTAssertEqual(store.snippets.first?.category, "未分组")

        // Blank newName must NOT dissolve the subfolder
        store.renameSnippetSubCategory(inCategory: "未分组", from: "Sub", to: "   ")
        XCTAssertEqual(store.snippets.first?.subCategory, "Sub")
    }

    @MainActor
    func testVaultStoreImportBreaksJumpHostCyclesAndIgnoresDirectoryKeyPath() throws {
        let tempDir = try makeTempDirectory(name: "vault-import-cycles-dirkey")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let keyDir = tempDir.appendingPathComponent("not-a-key-dir", isDirectory: true)
        try FileManager.default.createDirectory(at: keyDir, withIntermediateDirectories: true)

        let idA = UUID()
        let idB = UUID()
        let hostA = Host(id: idA, label: "HostA", hostname: "10.0.0.1", jumpHostId: idB)
        let hostB = Host(id: idB, label: "HostB", hostname: "10.0.0.2", jumpHostId: idA)
        let dirKey = SSHKeyEntry(label: "DirKey", privateKeyPath: keyDir.path)

        let snapshot = VaultSnapshot(
            schemaVersion: 1,
            groups: [],
            hosts: [hostA, hostB],
            keys: [dirKey],
            snippets: [],
            portForwards: [],
            settings: AppSettings()
        )
        let store = VaultStore(dataDirectory: tempDir, secrets: InMemorySecretStore())
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let snapshotData = try encoder.encode(snapshot)
        let report = try store.importSnapshotWithReport(snapshotData, merge: false)
        XCTAssertEqual(report.repairedReferencesCount, 1)
        XCTAssertEqual(report.missingKeyFilesCount, 1)
        let importedA = try XCTUnwrap(store.hosts.first(where: { $0.id == idA }))
        let importedB = try XCTUnwrap(store.hosts.first(where: { $0.id == idB }))
        XCTAssertTrue(importedA.jumpHostId == nil || importedB.jumpHostId == nil)
    }

    func testSSHConfigImporterMultiHopProxyJumpIdentityFileNoneNegatedWildcardAndIncludes() throws {
        let tempDir = try makeTempDirectory(name: "ssh-importer-edge-cases")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let confDir = tempDir.appendingPathComponent("conf.d", isDirectory: true)
        try FileManager.default.createDirectory(at: confDir, withIntermediateDirectories: true)
        let mainConfig = tempDir.appendingPathComponent("config")
        let subConfig = confDir.appendingPathComponent("extra.conf")

        try """
        Host extra
            HostName 10.20.30.40
            User deploy
            Port 99999
            ServerAliveInterval -5
            IdentityFile '~/.ssh/id_one'
            IdentityFile ~/.ssh/id_two
        """.write(to: subConfig, atomically: true, encoding: .utf8)

        try """
        Include conf.d/*.conf

        Host * !excluded
            User globaluser
            IdentityFile ~/.ssh/global_key

        Host hop1
            HostName hop1.example.com

        Host hop2
            HostName hop2.example.com

        Host target-multi
            HostName 192.168.50.10
            ProxyJump hop1, hop2
            IdentityFile none

        Host excluded
            HostName 192.168.50.11
            IdentityFile none
        """.write(to: mainConfig, atomically: true, encoding: .utf8)

        let importer = SSHConfigImporter()
        let items = try importer.importDetailedFromFile(at: mainConfig)

        let extra = try XCTUnwrap(items.first(where: { $0.host.label == "extra" }))
        XCTAssertEqual(extra.host.port, 22)
        XCTAssertEqual(extra.host.keepAliveSeconds, 30)
        XCTAssertEqual(extra.identityFilePaths.count, 2)
        XCTAssertEqual(extra.host.authMethod, .privateKey)

        let multi = try XCTUnwrap(items.first(where: { $0.host.label == "target-multi" }))
        XCTAssertNil(multi.host.jumpHostId)
        XCTAssertTrue(multi.host.notes.contains("ProxyJump: hop1, hop2"))
        XCTAssertFalse(multi.warnings.isEmpty)
        XCTAssertEqual(multi.host.authMethod, .sshAgent)
        XCTAssertTrue(multi.identityFilePaths.isEmpty)

        let excluded = try XCTUnwrap(items.first(where: { $0.host.label == "excluded" }))
        XCTAssertNotEqual(excluded.host.username, "globaluser")
        XCTAssertEqual(excluded.host.authMethod, .sshAgent)
        XCTAssertTrue(excluded.identityFilePaths.isEmpty)
    }

    func testLocalEncryptedSecretStoreRepeatedCorruptKeyLoadsCreateDistinctBackupsWithoutOverwritingEnc() throws {
        let tempDir = try makeTempDirectory(name: "secret-repeated-corrupt")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let store = LocalEncryptedSecretStore(directory: tempDir)
        try store.saveSecret("super-secret", forKey: "k1")

        let keyURL = tempDir.appendingPathComponent("secrets.key")
        let encURL = tempDir.appendingPathComponent("secrets.enc")
        let encBefore = try Data(contentsOf: encURL)
        try Data("bad".utf8).write(to: keyURL)

        XCTAssertThrowsError(try store.loadSecret(forKey: "k1"))
        XCTAssertThrowsError(try store.loadSecret(forKey: "k1"))

        let backups = try FileManager.default.contentsOfDirectory(atPath: tempDir.path)
            .filter { $0.hasPrefix("secrets.key.corrupt-") }
        XCTAssertEqual(backups.count, 2)
        XCTAssertEqual(try Data(contentsOf: encURL), encBefore)
    }

    func testImportTermiusExportScriptNullSafetySubCategorySamplePruningAndPermissions() throws {
        let tempDir = try makeTempDirectory(name: "py-importer-e2e")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let scriptURL = repoRoot.appendingPathComponent("scripts/import-termius-export.py")
        XCTAssertTrue(FileManager.default.fileExists(atPath: scriptURL.path))

        let vaultURL = tempDir.appendingPathComponent("vault.json")
        let exportURL = tempDir.appendingPathComponent("export.json")

        // Seed existing vault with null fields, sample items, and a user snippet scoping a sample host ID
        let existingVaultJSON = """
        {
          "schemaVersion": 1,
          "groups": [
            {"id": "10000000-0000-0000-0000-000000000001", "name": "SampleGroup", "icon": "folder.fill", "sortOrder": 0}
          ],
          "hosts": [
            {"id": "20000000-0000-0000-0000-000000000001", "label": "SampleHost", "hostname": "10.0.0.1", "port": null, "username": null},
            {"id": "AAAAAAAA-AAAA-AAAA-AAAA-AAAAAAAAAAAA", "label": "UserHost", "hostname": "10.0.0.2", "port": null, "username": "ops"}
          ],
          "keys": null,
          "snippets": [
            {"id": "40000000-0000-0000-0000-000000000001", "label": "SampleSnip", "command": "echo sample"},
            {
              "id": "BBBBBBBB-BBBB-BBBB-BBBB-BBBBBBBBBBBB",
              "label": "UserSnip",
              "command": "echo user",
              "scope": {
                "type": "selected",
                "includedHostIds": ["20000000-0000-0000-0000-000000000001", "AAAAAAAA-AAAA-AAAA-AAAA-AAAAAAAAAAAA"],
                "includedGroupIds": ["10000000-0000-0000-0000-000000000001"]
              }
            }
          ],
          "portForwards": null,
          "settings": null
        }
        """
        try existingVaultJSON.write(to: vaultURL, atomically: true, encoding: .utf8)

        let exportJSON = """
        {
          "groups": [{"id": 0, "name": "ZeroGroup"}],
          "hosts": [{"label": "App1", "address": "192.168.1.50", "group_id": 0, "port": 2222}],
          "snippets": [{"label": "Logs", "command": "docker logs -f app", "category": "Docker", "subCategory": "Compose", "usageCount": "not-an-int"}]
        }
        """
        try exportJSON.write(to: exportURL, atomically: true, encoding: .utf8)

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        process.arguments = [scriptURL.path, exportURL.path, "--vault", vaultURL.path, "--replace-samples"]
        let stderrPipe = Pipe()
        process.standardError = stderrPipe
        process.standardOutput = Pipe()
        try process.run()
        process.waitUntilExit()
        let stderrText = String(data: stderrPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        XCTAssertEqual(process.terminationStatus, 0, "Importer failed: \(stderrText)")

        let attrs = try FileManager.default.attributesOfItem(atPath: vaultURL.path)
        let perms = (attrs[.posixPermissions] as? NSNumber)?.intValue
        XCTAssertEqual(perms, 0o600)

        let updatedData = try Data(contentsOf: vaultURL)
        let decoded = try XCTUnwrap(try JSONSerialization.jsonObject(with: updatedData) as? [String: Any])
        let hosts = try XCTUnwrap(decoded["hosts"] as? [[String: Any]])
        let app1 = try XCTUnwrap(hosts.first(where: { ($0["label"] as? String) == "App1" }))
        XCTAssertNotNil(app1["groupId"] as? String)

        let snippets = try XCTUnwrap(decoded["snippets"] as? [[String: Any]])
        let importedSnip = try XCTUnwrap(snippets.first(where: { ($0["label"] as? String) == "Logs" }))
        XCTAssertEqual(importedSnip["subCategory"] as? String, "Compose")

        let userSnip = try XCTUnwrap(snippets.first(where: { ($0["label"] as? String) == "UserSnip" }))
        let scope = try XCTUnwrap(userSnip["scope"] as? [String: Any])
        XCTAssertEqual(scope["includedHostIds"] as? [String], ["AAAAAAAA-AAAA-AAAA-AAAA-AAAAAAAAAAAA"])
        XCTAssertEqual(scope["includedGroupIds"] as? [String], [])

        // Corrupt input exits 1 cleanly without raw traceback
        let corruptExport = tempDir.appendingPathComponent("corrupt.json")
        try "{not json".write(to: corruptExport, atomically: true, encoding: .utf8)
        let badProc = Process()
        badProc.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        badProc.arguments = [scriptURL.path, corruptExport.path, "--vault", vaultURL.path]
        let badErrPipe = Pipe()
        badProc.standardError = badErrPipe
        badProc.standardOutput = Pipe()
        try badProc.run()
        badProc.waitUntilExit()
        let badErr = String(data: badErrPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        XCTAssertEqual(badProc.terminationStatus, 1)
        XCTAssertTrue(badErr.contains("Error:"))
        XCTAssertFalse(badErr.contains("Traceback"))
    }

    func testSSHConfigAndPythonImporterRejectSelfJumpCyclesAndStripQuotedHostAliases() throws {
        let sshConfig = """
        Host *
            ProxyJump bastion

        Host bastion
            HostName 1.1.1.1

        Host a
            HostName 10.0.0.1
            ProxyJump b

        Host b
            HostName 10.0.0.2
            ProxyJump a

        Host "quoted_host"
            HostName 10.0.0.99
            User "ops"
        """

        let importer = SSHConfigImporter()
        let items = importer.parseDetailed(configText: sshConfig)

        let bastion = try XCTUnwrap(items.first(where: { $0.host.label == "bastion" }))
        XCTAssertNil(bastion.host.jumpHostId)
        XCTAssertFalse(bastion.warnings.isEmpty)

        let hostA = try XCTUnwrap(items.first(where: { $0.host.label == "a" }))
        let hostB = try XCTUnwrap(items.first(where: { $0.host.label == "b" }))
        XCTAssertTrue(hostA.host.jumpHostId == nil || hostB.host.jumpHostId == nil)
        XCTAssertFalse(hostA.warnings.isEmpty && hostB.warnings.isEmpty)

        let quoted = try XCTUnwrap(items.first(where: { $0.host.label == "quoted_host" }))
        XCTAssertEqual(quoted.host.hostname, "10.0.0.99")
        XCTAssertEqual(quoted.host.username, "ops")

        // Python importer subprocess verification on the same ssh_config
        let tempDir = try makeTempDirectory(name: "py-importer-sshconfig-cycles")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let scriptURL = repoRoot.appendingPathComponent("scripts/import-termius-export.py")
        let cfgURL = tempDir.appendingPathComponent("ssh_config")
        let vaultURL = tempDir.appendingPathComponent("vault.json")
        try sshConfig.write(to: cfgURL, atomically: true, encoding: .utf8)

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        proc.arguments = [scriptURL.path, cfgURL.path, "--vault", vaultURL.path]
        let errPipe = Pipe()
        proc.standardError = errPipe
        proc.standardOutput = Pipe()
        try proc.run()
        proc.waitUntilExit()
        let errText = String(data: errPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        XCTAssertEqual(proc.terminationStatus, 0, "Python importer failed: \(errText)")

        let data = try Data(contentsOf: vaultURL)
        let decoded = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        let hosts = try XCTUnwrap(decoded["hosts"] as? [[String: Any]])

        let pyBastion = try XCTUnwrap(hosts.first(where: { ($0["label"] as? String) == "bastion" }))
        XCTAssertNil(pyBastion["jumpHostId"])

        let pyA = try XCTUnwrap(hosts.first(where: { ($0["label"] as? String) == "a" }))
        let pyB = try XCTUnwrap(hosts.first(where: { ($0["label"] as? String) == "b" }))
        XCTAssertTrue(pyA["jumpHostId"] == nil || pyB["jumpHostId"] == nil)

        let pyQuoted = try XCTUnwrap(hosts.first(where: { ($0["label"] as? String) == "quoted_host" }))
        XCTAssertEqual(pyQuoted["hostname"] as? String, "10.0.0.99")
        XCTAssertEqual(pyQuoted["username"] as? String, "ops")
    }
}
