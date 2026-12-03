import XCTest
@testable import TermFlowCore

final class SnippetScopeTests: XCTestCase {
    func testGlobalAndReverseExclusionRules() {
        let groupA = UUID()
        let groupB = UUID()
        let hostA1 = UUID()
        let hostA2 = UUID()
        let hostB1 = UUID()

        // Pure global applies everywhere and is never marked dedicated
        var scope = SnippetScope.all
        XCTAssertTrue(scope.isApplicable(to: .local))
        XCTAssertTrue(scope.isApplicable(to: .host(id: hostA1, groupId: groupA)))
        XCTAssertFalse(scope.isDedicated(to: .local))
        XCTAssertFalse(scope.isDedicated(to: .host(id: hostA1, groupId: groupA)))
        XCTAssertFalse(scope.hasRestrictions)

        // Reverse-exclude local terminal and a specific host
        scope.setLocalEnabled(false)
        scope.setEnabled(false, forHostId: hostB1, groupId: groupB)
        XCTAssertFalse(scope.isApplicable(to: .local))
        XCTAssertFalse(scope.isApplicable(to: .host(id: hostB1, groupId: groupB)))
        XCTAssertTrue(scope.isApplicable(to: .host(id: hostA1, groupId: groupA)))
        XCTAssertEqual(scope.hostBindingKind(hostId: hostB1, groupId: groupB), .excluded)
        XCTAssertTrue(scope.hasRestrictions)

        // Reverse-exclude an entire group, then re-include one member host
        scope.setGroupEnabled(false, groupId: groupA, memberHostIds: [hostA1, hostA2])
        XCTAssertFalse(scope.isApplicable(to: .host(id: hostA1, groupId: groupA)))
        XCTAssertFalse(scope.isApplicable(to: .host(id: hostA2, groupId: groupA)))
        XCTAssertEqual(scope.groupSelectionState(groupId: groupA, memberHostIds: [hostA1, hostA2]), .none)

        scope.setEnabled(true, forHostId: hostA1, groupId: groupA)
        XCTAssertTrue(scope.isApplicable(to: .host(id: hostA1, groupId: groupA)))
        XCTAssertFalse(scope.isApplicable(to: .host(id: hostA2, groupId: groupA)))
        XCTAssertEqual(scope.groupSelectionState(groupId: groupA, memberHostIds: [hostA1, hostA2]), .partial)
        XCTAssertEqual(scope.hostBindingKind(hostId: hostA1, groupId: groupA), .dedicated)
    }

    func testSelectedGroupHostLocalAndGroupExclusion() {
        let prodGroup = UUID()
        let devGroup = UUID()
        let prod1 = UUID()
        let prod2 = UUID()
        let prod3Future = UUID()
        let dev1 = UUID()

        // Include entire prod group + local terminal
        var scope = SnippetScope.selected(groupIds: [prodGroup], includeLocal: true)
        XCTAssertTrue(scope.isApplicable(to: .local))
        XCTAssertTrue(scope.isDedicated(to: .local))
        XCTAssertTrue(scope.isApplicable(to: .host(id: prod1, groupId: prodGroup)))
        XCTAssertTrue(scope.isDedicated(to: .host(id: prod1, groupId: prodGroup)))
        // New host added to prodGroup automatically inherits group snippet
        XCTAssertTrue(scope.isApplicable(to: .host(id: prod3Future, groupId: prodGroup)))
        XCTAssertEqual(scope.hostBindingKind(hostId: prod3Future, groupId: prodGroup), .inheritedFromGroup)
        XCTAssertFalse(scope.isApplicable(to: .host(id: dev1, groupId: devGroup)))
        XCTAssertEqual(scope.hostBindingKind(hostId: dev1, groupId: devGroup), .notApplicable)

        // Reverse-exclude one host inside selected group -> tri-state becomes partial
        scope.setEnabled(false, forHostId: prod2, groupId: prodGroup)
        XCTAssertTrue(scope.isApplicable(to: .host(id: prod1, groupId: prodGroup)))
        XCTAssertFalse(scope.isApplicable(to: .host(id: prod2, groupId: prodGroup)))
        XCTAssertEqual(scope.hostBindingKind(hostId: prod2, groupId: prodGroup), .excluded)
        XCTAssertEqual(scope.groupSelectionState(groupId: prodGroup, memberHostIds: [prod1, prod2]), .partial)

        // Also explicitly pick a host from another group (many-to-many)
        scope.setEnabled(true, forHostId: dev1, groupId: devGroup)
        XCTAssertTrue(scope.isApplicable(to: .host(id: dev1, groupId: devGroup)))
        XCTAssertEqual(scope.hostBindingKind(hostId: dev1, groupId: devGroup), .dedicated)
    }

    func testLegacySnippetDecodingDefaultsToGlobalAll() throws {
        let id = UUID()
        let legacyJSON = """
        {
          "id": "\(id.uuidString)",
          "label": "Disk Usage",
          "command": "df -h",
          "category": "System",
          "tags": ["disk"],
          "autoExecute": true,
          "usageCount": 5
        }
        """
        let decoded = try JSONDecoder().decode(Snippet.self, from: Data(legacyJSON.utf8))
        XCTAssertEqual(decoded.id, id)
        XCTAssertEqual(decoded.scope, .all)
        XCTAssertTrue(decoded.scope.isApplicable(to: .local))
        XCTAssertTrue(decoded.scope.isApplicable(to: .host(id: UUID(), groupId: nil)))
    }

    @MainActor
    func testVaultStorePrunesDeletedHostsAndGroupsWithoutLeakingToGlobal() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("TermFlowScopePrune-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let vault = VaultStore(dataDirectory: tempDir, secrets: InMemorySecretStore())
        let group = HostGroup(name: "Prod")
        let host = Host(label: "hk-vps", hostname: "203.0.113.10", groupId: group.id)
        let otherHost = Host(label: "us-vps", hostname: "203.0.113.20")
        vault.upsertGroup(group)
        vault.upsertHost(host)
        vault.upsertHost(otherHost)

        let hostOnlySnippet = Snippet(
            label: "HK Deploy",
            command: "./deploy-hk.sh",
            scope: .selected(hostIds: [host.id])
        )
        let groupOnlySnippet = Snippet(
            label: "Prod Restart",
            command: "systemctl restart app",
            scope: .selected(groupIds: [group.id])
        )
        vault.upsertSnippet(hostOnlySnippet)
        vault.upsertSnippet(groupOnlySnippet)

        // Delete the only bound host: snippet must stay `.selected` (unbound), NOT leak into global
        vault.deleteHost(id: host.id)
        let updatedHostSnippet = try XCTUnwrap(vault.snippets.first(where: { $0.id == hostOnlySnippet.id }))
        XCTAssertEqual(updatedHostSnippet.scope.mode, .selected)
        XCTAssertTrue(updatedHostSnippet.scope.isUnboundSelected)
        XCTAssertFalse(updatedHostSnippet.scope.isApplicable(to: .host(id: otherHost.id, groupId: nil)))
        XCTAssertFalse(updatedHostSnippet.scope.isApplicable(to: .local))

        // Delete the only bound group: snippet must stay `.selected` (unbound)
        vault.deleteGroup(id: group.id)
        let updatedGroupSnippet = try XCTUnwrap(vault.snippets.first(where: { $0.id == groupOnlySnippet.id }))
        XCTAssertEqual(updatedGroupSnippet.scope.mode, .selected)
        XCTAssertTrue(updatedGroupSnippet.scope.isUnboundSelected)
        XCTAssertFalse(updatedGroupSnippet.scope.isApplicable(to: .host(id: otherHost.id, groupId: nil)))
    }

    @MainActor
    func testVaultStoreReverseHostBindingUpdatesScopesAtomically() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("TermFlowReverseBind-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let vault = VaultStore(dataDirectory: tempDir, secrets: InMemorySecretStore())
        let group = HostGroup(name: "Cluster")
        let hostA = Host(label: "node-a", hostname: "10.0.0.1", groupId: group.id)
        let hostB = Host(label: "node-b", hostname: "10.0.0.2", groupId: group.id)
        vault.upsertGroup(group)
        vault.upsertHost(hostA)
        vault.upsertHost(hostB)

        let globalSnip = Snippet(label: "Global DF", command: "df -h", scope: .all)
        let groupSnip = Snippet(label: "Cluster Sync", command: "rsync -av .", scope: .selected(groupIds: [group.id]))
        let otherDedicatedSnip = Snippet(label: "Node B Only", command: "b-tool", scope: .selected(hostIds: [hostB.id]))
        vault.upsertSnippet(globalSnip)
        vault.upsertSnippet(groupSnip)
        vault.upsertSnippet(otherDedicatedSnip)

        // From hostA's editor: exclude globalSnip, exclude groupSnip, and include otherDedicatedSnip
        vault.updateSnippetsHostBinding(
            hostId: hostA.id,
            groupId: hostA.groupId,
            snippetEnabledStates: [
                globalSnip.id: false,
                groupSnip.id: false,
                otherDedicatedSnip.id: true
            ]
        )

        let g = try XCTUnwrap(vault.snippets.first(where: { $0.id == globalSnip.id }))
        let grp = try XCTUnwrap(vault.snippets.first(where: { $0.id == groupSnip.id }))
        let ded = try XCTUnwrap(vault.snippets.first(where: { $0.id == otherDedicatedSnip.id }))

        XCTAssertFalse(g.scope.isApplicable(to: .host(id: hostA.id, groupId: group.id)))
        XCTAssertTrue(g.scope.isApplicable(to: .host(id: hostB.id, groupId: group.id)))

        XCTAssertFalse(grp.scope.isApplicable(to: .host(id: hostA.id, groupId: group.id)))
        XCTAssertTrue(grp.scope.isApplicable(to: .host(id: hostB.id, groupId: group.id)))

        XCTAssertTrue(ded.scope.isApplicable(to: .host(id: hostA.id, groupId: group.id)))
        XCTAssertTrue(ded.scope.isApplicable(to: .host(id: hostB.id, groupId: group.id)))
    }

    func testTerminalCompletionEngineFiltersByContextAndPrioritizesDedicated() {
        let hostA = UUID()
        let hostB = UUID()
        let globalDeploy = Snippet(
            label: "通用部署",
            command: "deploy global",
            scope: .all,
            usageCount: 20
        )
        let hostADeploy = Snippet(
            label: "A 机专属部署",
            command: "deploy host-a",
            scope: .selected(hostIds: [hostA]),
            usageCount: 1
        )
        let hostBDeploy = Snippet(
            label: "B 机专属部署",
            command: "deploy host-b",
            scope: .selected(hostIds: [hostB]),
            usageCount: 50
        )
        let localDeploy = Snippet(
            label: "本地构建部署",
            command: "deploy local",
            scope: .selected(includeLocal: true),
            usageCount: 0
        )
        let allSnippets = [globalDeploy, hostADeploy, hostBDeploy, localDeploy]
        let engine = TerminalCompletionEngine()

        // Host A sees hostADeploy first (dedicated priority) + globalDeploy; never hostBDeploy or localDeploy
        let itemsForA = engine.complete(
            currentLine: "deploy",
            activeQuery: "deploy",
            pathContext: nil,
            directoryEntries: nil,
            commandHistory: [],
            snippets: allSnippets,
            limit: 10,
            snippetContext: .host(id: hostA, groupId: nil)
        )
        XCTAssertEqual(itemsForA.compactMap { $0.snippet?.id }, [hostADeploy.id, globalDeploy.id])

        // Local shell sees localDeploy first + globalDeploy
        let itemsForLocal = engine.complete(
            currentLine: "deploy",
            activeQuery: "deploy",
            pathContext: nil,
            directoryEntries: nil,
            commandHistory: [],
            snippets: allSnippets,
            limit: 10,
            snippetContext: .local
        )
        XCTAssertEqual(itemsForLocal.compactMap { $0.snippet?.id }, [localDeploy.id, globalDeploy.id])
    }

    func testSummaryBadgeTextForDisplay() {
        let group = HostGroup(name: "生产组")
        let host1 = Host(label: "hk-vps-1", hostname: "1.1.1.1", groupId: group.id)
        let host2 = Host(label: "jp-vps-2", hostname: "2.2.2.2", groupId: group.id)

        XCTAssertNil(SnippetScope.all.summaryBadgeText(hosts: [host1, host2], groups: [group]))
        XCTAssertEqual(
            SnippetScope(mode: .all, excludeLocal: true).summaryBadgeText(hosts: [host1, host2], groups: [group]),
            "除 本地终端"
        )
        XCTAssertEqual(
            SnippetScope.selected(includeLocal: true).summaryBadgeText(hosts: [host1, host2], groups: [group]),
            "本地终端"
        )
        XCTAssertEqual(
            SnippetScope.selected(groupIds: [group.id], excludedHostIds: [host2.id]).summaryBadgeText(hosts: [host1, host2], groups: [group]),
            "生产组 · 除 1 台"
        )
        XCTAssertEqual(
            SnippetScope.selected().summaryBadgeText(hosts: [host1, host2], groups: [group]),
            "未绑定"
        )
    }
}
