import XCTest
import AppKit
import SwiftTerm
import TermFlowCore
import TermFlowEngine
@testable import TermFlowUI

@MainActor
final class TerminalClipboardAndSnippetPickerTests: XCTestCase {
    private func makeWorkspace() throws -> (AppWorkspaceViewModel, URL) {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("TermFlowClipboardPicker-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        let vault = VaultStore(dataDirectory: tempDir, secrets: InMemorySecretStore())
        let services = TermFlowServices(
            launchBuilder: SSHLaunchBuilder(),
            sftp: SFTPClient(launchBuilder: SSHLaunchBuilder()),
            portForwards: PortForwardManager(launchBuilder: SSHLaunchBuilder()),
            keyGenerator: SSHKeyGenerator(),
            knownHosts: KnownHostsManager(fileURL: tempDir.appendingPathComponent("known_hosts"))
        )
        return (AppWorkspaceViewModel(vault: vault, services: services), tempDir)
    }

    func testAppSettingsClipboardDefaultsAndLegacyDecoding() throws {
        let defaults = AppSettings()
        XCTAssertTrue(defaults.copyOnSelect)
        XCTAssertTrue(defaults.rightClickToPaste)

        let legacyJSON = """
        {
          "themeId": "termflow-midnight",
          "appearanceMode": "dark",
          "fontFamily": "SF Mono",
          "fontSize": 13.5,
          "lineHeight": 1.25,
          "cursorStyle": "block"
        }
        """
        let decodedLegacy = try JSONDecoder().decode(AppSettings.self, from: Data(legacyJSON.utf8))
        XCTAssertTrue(decodedLegacy.copyOnSelect)
        XCTAssertTrue(decodedLegacy.rightClickToPaste)

        let custom = AppSettings(copyOnSelect: false, rightClickToPaste: false)
        let encoded = try JSONEncoder().encode(custom)
        let decodedCustom = try JSONDecoder().decode(AppSettings.self, from: encoded)
        XCTAssertFalse(decodedCustom.copyOnSelect)
        XCTAssertFalse(decodedCustom.rightClickToPaste)
    }

    func testCopyOnSelectSyncsWithAppSettings() throws {
        let (workspace, tempDir) = try makeWorkspace()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let tab = workspace.openLocalShell(title: "Local")
        guard let pane = workspace.paneControllers[tab.activePaneId] else {
            return XCTFail("Expected pane controller")
        }
        let view = TermFlowSwiftTermView(
            frame: NSRect(x: 0, y: 0, width: 800, height: 500),
            controller: pane,
            workspace: workspace
        )
        defer { view.shutdownCleanly() }

        XCTAssertEqual(view.copyOnSelect, .clipboard)

        var disabledSettings = workspace.vault.settings
        disabledSettings.copyOnSelect = false
        view.applyAppearance(theme: workspace.activeTheme, settings: disabledSettings)
        XCTAssertEqual(view.copyOnSelect, .off)

        disabledSettings.copyOnSelect = true
        view.applyAppearance(theme: workspace.activeTheme, settings: disabledSettings)
        XCTAssertEqual(view.copyOnSelect, .clipboard)
    }

    func testRightClickPasteRespectsSettingsMouseModeAndPasteboard() throws {
        let (workspace, tempDir) = try makeWorkspace()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let tab = workspace.openLocalShell(title: "Local")
        guard let pane = workspace.paneControllers[tab.activePaneId] else {
            return XCTFail("Expected pane controller")
        }
        let view = TermFlowSwiftTermView(
            frame: NSRect(x: 0, y: 0, width: 800, height: 500),
            controller: pane,
            workspace: workspace
        )
        defer { view.shutdownCleanly() }

        var pastedTexts: [String] = []
        view.onDidPasteTextForTesting = { pastedTexts.append($0) }

        // Default: normal mode intercepts right click; TUI mouse mode passes through unless Shift is held
        XCTAssertTrue(view.shouldInterceptRightClickForPaste(modifierFlags: [], mouseModeOverride: .off))
        XCTAssertFalse(view.shouldInterceptRightClickForPaste(modifierFlags: [], mouseModeOverride: .vt200))
        XCTAssertFalse(view.shouldInterceptRightClickForPaste(modifierFlags: [], mouseModeOverride: .anyEvent))
        XCTAssertTrue(view.shouldInterceptRightClickForPaste(modifierFlags: [.shift], mouseModeOverride: .vt200))

        // Isolated pasteboard so tests never touch the user's real clipboard
        let testPB = NSPasteboard(name: NSPasteboard.Name("TermFlowTestPB-\(UUID().uuidString)"))
        testPB.clearContents()

        // Empty pasteboard should not paste
        XCTAssertFalse(view.performRightClickPaste(pasteboard: testPB))
        XCTAssertTrue(pastedTexts.isEmpty)

        // Populated pasteboard pastes and clears active selection highlight
        view.feed(text: "cd /mnt/data\r\n")
        view.selectAll()
        XCTAssertTrue(view.selectionActive)
        testPB.setString("cd /mnt", forType: .string)

        XCTAssertTrue(view.performRightClickPaste(pasteboard: testPB))
        XCTAssertEqual(pastedTexts, ["cd /mnt"])
        XCTAssertFalse(view.selectionActive)

        // Disabling setting prevents right-click paste interception
        var disabledSettings = workspace.vault.settings
        disabledSettings.rightClickToPaste = false
        view.applyAppearance(theme: workspace.activeTheme, settings: disabledSettings)
        XCTAssertFalse(view.shouldInterceptRightClickForPaste(modifierFlags: [], mouseModeOverride: .off))
        XCTAssertFalse(view.performRightClickPaste(pasteboard: testPB))
        XCTAssertEqual(pastedTexts, ["cd /mnt"])
    }

    func testSnippetPickerFilterGroupingAndSearch() {
        let dockerLogs = Snippet(
            label: "查看容器日志",
            command: "docker logs -f --tail 200 app",
            category: "Docker",
            tags: ["container", "tail"],
            usageCount: 12
        )
        let dockerPs = Snippet(
            label: "运行中容器",
            command: "docker ps -a",
            category: "Docker",
            tags: ["status"],
            usageCount: 3
        )
        let sysDisk = Snippet(
            label: "磁盘空间",
            command: "df -h",
            category: "System",
            tags: ["storage", "disk"],
            usageCount: 8
        )
        let ungrouped = Snippet(
            label: "快速切换目录",
            command: "cd /mnt",
            category: "   ",
            tags: ["mount"],
            usageCount: 1
        )
        let all = [dockerPs, sysDisk, dockerLogs, ungrouped]

        // Categories include "全部" + sorted distinct groups + fallback for blank category
        let categories = SnippetPickerFilter.categories(for: all)
        XCTAssertEqual(categories.map(\.name), ["全部", "Docker", "System", "未分组"])
        XCTAssertEqual(categories.map(\.count), [4, 2, 1, 1])

        // "全部" with empty query sorts by usageCount desc
        let allSorted = SnippetPickerFilter.filter(snippets: all, category: "全部", query: "")
        XCTAssertEqual(allSorted.map(\.id), [dockerLogs.id, sysDisk.id, dockerPs.id, ungrouped.id])

        // Group filter scopes results to selected group
        let dockerOnly = SnippetPickerFilter.filter(snippets: all, category: "Docker", query: "")
        XCTAssertEqual(dockerOnly.map(\.id), [dockerLogs.id, dockerPs.id])

        // Search matches command, label, tag, and category within scope
        let byCommand = SnippetPickerFilter.filter(snippets: all, category: "全部", query: "df -h")
        XCTAssertEqual(byCommand.first?.id, sysDisk.id)

        let byTag = SnippetPickerFilter.filter(snippets: all, category: "全部", query: "storage")
        XCTAssertEqual(byTag.map(\.id), [sysDisk.id])

        let byLabelInGroup = SnippetPickerFilter.filter(snippets: all, category: "Docker", query: "日志")
        XCTAssertEqual(byLabelInGroup.map(\.id), [dockerLogs.id])

        // Searching outside selected group respects group boundary
        let crossGroupMiss = SnippetPickerFilter.filter(snippets: all, category: "Docker", query: "df -h")
        XCTAssertTrue(crossGroupMiss.isEmpty)
    }

    func testSnippetPickerFilterRespectsHostScopeAndDedicatedPriority() {
        let prodGroup = UUID()
        let hostA = UUID()
        let hostB = UUID()

        let globalHighUsage = Snippet(
            label: "全局磁盘检查",
            command: "df -h",
            category: "System",
            scope: .all,
            usageCount: 99
        )
        let hostADedicated = Snippet(
            label: "A 机重启服务",
            command: "systemctl restart app-a",
            category: "System",
            scope: .selected(hostIds: [hostA]),
            usageCount: 1
        )
        let prodGroupSnippet = Snippet(
            label: "生产组日志",
            command: "journalctl -u prod -f",
            category: "System",
            scope: .selected(groupIds: [prodGroup]),
            usageCount: 2
        )
        let hostBDedicated = Snippet(
            label: "B 机备份",
            command: "backup-b.sh",
            category: "System",
            scope: .selected(hostIds: [hostB]),
            usageCount: 50
        )
        let localDedicated = Snippet(
            label: "本地清理缓存",
            command: "brew cleanup",
            category: "System",
            scope: .selected(includeLocal: true),
            usageCount: 0
        )
        let all = [globalHighUsage, hostADedicated, prodGroupSnippet, hostBDedicated, localDedicated]

        // Host A in prodGroup: dedicated (group + host) sorted ahead of global despite lower usageCount
        let ctxA = SnippetTargetContext.host(id: hostA, groupId: prodGroup)
        let forHostA = SnippetPickerFilter.filter(
            snippets: all,
            category: "全部",
            query: "",
            context: ctxA,
            includeAllScopes: false
        )
        XCTAssertEqual(forHostA.map(\.id), [prodGroupSnippet.id, hostADedicated.id, globalHighUsage.id])

        // Escape hatch includeAllScopes shows all snippets while keeping dedicated -> applicable -> other order
        let allForHostA = SnippetPickerFilter.filter(
            snippets: all,
            category: "全部",
            query: "",
            context: ctxA,
            includeAllScopes: true
        )
        XCTAssertEqual(allForHostA.count, 5)
        XCTAssertEqual(Array(allForHostA.prefix(3).map(\.id)), [prodGroupSnippet.id, hostADedicated.id, globalHighUsage.id])

        // Local terminal sees localDedicated first, then globalHighUsage
        let forLocal = SnippetPickerFilter.filter(
            snippets: all,
            category: "全部",
            query: "",
            context: .local,
            includeAllScopes: false
        )
        XCTAssertEqual(forLocal.map(\.id), [localDedicated.id, globalHighUsage.id])
    }

    func testCommandPaletteAndInlinePaneRespectActiveTerminalScope() throws {
        let (workspace, tempDir) = try makeWorkspace()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let hostA = Host(label: "VPS-A", hostname: "203.0.113.11")
        let hostB = Host(label: "VPS-B", hostname: "203.0.113.22")
        workspace.vault.upsertHost(hostA)
        workspace.vault.upsertHost(hostB)

        let snipGlobal = Snippet(label: "通用状态", command: "uptime", scope: .all, usageCount: 10)
        let snipA = Snippet(label: "A机专用", command: "uptime --pretty-a", scope: .selected(hostIds: [hostA.id]), usageCount: 1)
        let snipB = Snippet(label: "B机专用", command: "uptime --pretty-b", scope: .selected(hostIds: [hostB.id]), usageCount: 20)
        let snipLocal = Snippet(label: "本地专用", command: "uptime --local", scope: .selected(includeLocal: true), usageCount: 1)
        workspace.vault.upsertSnippet(snipGlobal)
        workspace.vault.upsertSnippet(snipA)
        workspace.vault.upsertSnippet(snipB)
        workspace.vault.upsertSnippet(snipLocal)

        // Connect to hostA: command palette & inline pane only see snipA (first) and snipGlobal
        let tabA = workspace.connectToHost(hostA)
        let paletteSnippetsA = workspace.searchCommandPalette(query: "uptime").compactMap { item -> UUID? in
            if case .runSnippet(let s) = item.kind { return s.id }
            return nil
        }
        XCTAssertEqual(paletteSnippetsA, [snipA.id, snipGlobal.id])

        let paneA = try XCTUnwrap(workspace.paneControllers[tabA.activePaneId])
        paneA.handleKeyEvent(.printable("upt"), snippets: workspace.vault.snippets, settings: workspace.vault.settings) { _ in }
        XCTAssertEqual(paneA.completions.compactMap { $0.snippet?.id }, [snipA.id, snipGlobal.id])

        // Switch to Local Shell: only snipLocal (first) and snipGlobal appear
        let localTab = workspace.openLocalShell(title: "Local")
        let paletteSnippetsLocal = workspace.searchCommandPalette(query: "uptime").compactMap { item -> UUID? in
            if case .runSnippet(let s) = item.kind { return s.id }
            return nil
        }
        XCTAssertEqual(paletteSnippetsLocal, [snipLocal.id, snipGlobal.id])

        let localPane = try XCTUnwrap(workspace.paneControllers[localTab.activePaneId])
        localPane.handleKeyEvent(.printable("upt"), snippets: workspace.vault.snippets, settings: workspace.vault.settings) { _ in }
        XCTAssertEqual(localPane.completions.compactMap { $0.snippet?.id }, [snipLocal.id, snipGlobal.id])
    }

    func testSnippetInsertOntoScreenDoesNotExecuteAndRestoresFocus() throws {
        let (workspace, tempDir) = try makeWorkspace()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let snippet = Snippet(
            label: "进入挂载目录",
            command: "cd /mnt",
            category: "System",
            autoExecute: true
        )
        workspace.vault.upsertSnippet(snippet)

        let tab = workspace.openLocalShell(title: "Local")
        guard let pane = workspace.paneControllers[tab.activePaneId] else {
            return XCTFail("Expected pane controller")
        }
        pane.sessionStatus = .connected

        var sentPayloads: [String] = []
        var focusCount = 0
        pane.sendTextToTerminal = { sentPayloads.append($0) }
        pane.focusTerminalHandler = { focusCount += 1 }

        workspace.runSnippetInActiveTerminal(snippet, execute: false)

        XCTAssertEqual(sentPayloads, ["cd /mnt"])
        XCTAssertEqual(focusCount, 1)
        XCTAssertEqual(workspace.vault.snippets.first(where: { $0.id == snippet.id })?.usageCount, 1)
    }

    func testSelectionColorsMaintainHighContrastAcrossAllThemes() throws {
        func relativeLuminance(_ color: NSColor) -> Double {
            guard let srgb = color.usingColorSpace(.sRGB) else { return 0 }
            func linearize(_ channel: CGFloat) -> Double {
                let c = Double(channel)
                return c <= 0.03928 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)
            }
            return 0.2126 * linearize(srgb.redComponent)
                + 0.7152 * linearize(srgb.greenComponent)
                + 0.0722 * linearize(srgb.blueComponent)
        }
        func contrastRatio(_ a: NSColor, _ b: NSColor) -> Double {
            let la = relativeLuminance(a)
            let lb = relativeLuminance(b)
            return (max(la, lb) + 0.05) / (min(la, lb) + 0.05)
        }

        let (workspace, tempDir) = try makeWorkspace()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let tab = workspace.openLocalShell(title: "Local")
        guard let pane = workspace.paneControllers[tab.activePaneId] else {
            return XCTFail("Expected pane controller")
        }
        let view = TermFlowSwiftTermView(
            frame: NSRect(x: 0, y: 0, width: 800, height: 500),
            controller: pane,
            workspace: workspace
        )
        defer { view.shutdownCleanly() }

        for theme in ThemeCatalog.all {
            view.applyAppearance(theme: theme, settings: workspace.vault.settings)

            let fgBgContrast = contrastRatio(view.selectedTextForegroundColor, view.selectedTextBackgroundColor)
            XCTAssertGreaterThanOrEqual(
                fgBgContrast,
                4.5,
                "Theme \(theme.id) selected text foreground/background contrast too low: \(fgBgContrast)"
            )

            let selBgSeparation = contrastRatio(view.selectedTextBackgroundColor, view.nativeBackgroundColor)
            let minSeparation = theme.isDark ? 2.2 : 1.3
            XCTAssertGreaterThanOrEqual(
                selBgSeparation,
                minSeparation,
                "Theme \(theme.id) selection background blends into terminal background: \(selBgSeparation)"
            )

            if theme.isDark {
                XCTAssertGreaterThan(
                    relativeLuminance(view.selectedTextForegroundColor),
                    0.9,
                    "Dark theme \(theme.id) must use bright selected text foreground, never black"
                )
            }
        }
    }

    func testSnippetPickerFilterSubCategoriesAndSearch() throws {
        let composeUp = Snippet(
            label: "启动服务",
            command: "docker compose up -d",
            category: "Docker",
            subCategory: "Compose",
            usageCount: 10
        )
        let composeLogs = Snippet(
            label: "查看编排日志",
            command: "docker compose logs -f",
            category: "Docker",
            subCategory: "Compose",
            usageCount: 4
        )
        let imageClean = Snippet(
            label: "清理悬空镜像",
            command: "docker image prune -f",
            category: "Docker",
            subCategory: "清理",
            usageCount: 2
        )
        let dockerDirect = Snippet(
            label: "容器列表",
            command: "docker ps -a",
            category: "Docker",
            subCategory: nil,
            usageCount: 8
        )
        let sysOnly = Snippet(
            label: "磁盘空间",
            command: "df -h",
            category: "System",
            subCategory: nil,
            usageCount: 6
        )
        let all = [composeUp, composeLogs, imageClean, dockerDirect, sysOnly]

        // "全部" and categories without sub-folders return no secondary options
        XCTAssertTrue(SnippetPickerFilter.subCategories(for: all, in: "全部").isEmpty)
        XCTAssertTrue(SnippetPickerFilter.subCategories(for: all, in: "System").isEmpty)

        // Category with sub-folders returns All + locale-sorted folders + Ungrouped (when direct snippets exist)
        let dockerSubs = SnippetPickerFilter.subCategories(for: all, in: "Docker")
        let expectedMiddle = ["Compose", "清理"].sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
        XCTAssertEqual(dockerSubs.first?.filter, .all)
        XCTAssertEqual(dockerSubs.first?.count, 4)
        XCTAssertEqual(dockerSubs.last?.filter, .ungrouped)
        XCTAssertEqual(dockerSubs.last?.count, 1)
        let middleOptions = Array(dockerSubs.dropFirst().dropLast())
        XCTAssertEqual(middleOptions.map(\.filter), expectedMiddle.map { .folder($0) })
        let countsByFilter = Dictionary(uniqueKeysWithValues: middleOptions.map { ($0.filter, $0.count) })
        XCTAssertEqual(countsByFilter[.folder("Compose")], 2)
        XCTAssertEqual(countsByFilter[.folder("清理")], 1)

        // Filtering by specific sub-folder isolates its snippets
        let composeOnly = SnippetPickerFilter.filter(
            snippets: all,
            category: "Docker",
            subCategory: .folder("Compose"),
            query: ""
        )
        XCTAssertEqual(composeOnly.map(\.id), [composeUp.id, composeLogs.id])

        // Filtering by .ungrouped returns only direct snippets under Docker
        let directOnly = SnippetPickerFilter.filter(
            snippets: all,
            category: "Docker",
            subCategory: .ungrouped,
            query: ""
        )
        XCTAssertEqual(directOnly.map(\.id), [dockerDirect.id])

        // Searching by sub-folder name finds matching snippets in parent and global views
        let bySubName = SnippetPickerFilter.filter(
            snippets: all,
            category: "全部",
            subCategory: .all,
            query: "清理"
        )
        XCTAssertEqual(bySubName.map(\.id), [imageClean.id])

        // Command palette shows full category path and matches sub-folder name
        let (workspace, tempDir) = try makeWorkspace()
        defer { try? FileManager.default.removeItem(at: tempDir) }
        workspace.vault.upsertSnippet(composeUp)
        workspace.vault.upsertSnippet(imageClean)

        let paletteHits = workspace.searchCommandPalette(query: "清理")
        let matchedItem = try XCTUnwrap(paletteHits.first { $0.id == "snippet.\(imageClean.id.uuidString)" })
        XCTAssertTrue(matchedItem.subtitle.contains("Docker / 清理"))
    }
}
