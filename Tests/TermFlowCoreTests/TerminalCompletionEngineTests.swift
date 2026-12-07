import XCTest
@testable import TermFlowCore

final class TerminalCompletionEngineTests: XCTestCase {
    private let engine = TerminalCompletionEngine()

    func testPromptAndOSC7WorkingDirectoryExtraction() {
        let tracker = TerminalInputTracker(minQueryLength: 2)

        tracker.observeTerminalOutput("root@demo-host:~# ")
        XCTAssertEqual(tracker.state.currentWorkingDirectory, "~")

        tracker.observeTerminalOutput("root@demo-host:/srv/deploy# ")
        XCTAssertEqual(tracker.state.currentWorkingDirectory, "/srv/deploy")

        tracker.observeTerminalOutput("(venv) [ops@prod /var/log/nginx]$ ")
        XCTAssertEqual(tracker.state.currentWorkingDirectory, "/var/log/nginx")

        tracker.updateWorkingDirectory("file://macbook.local/Users/demo/My%20Projects/")
        XCTAssertEqual(tracker.state.currentWorkingDirectory, "/Users/demo/My Projects")

        // Optimistic cd transitions & directory mutation detection
        let cdEffect = tracker.applySubmittedCommand("cd /srv/deploy && mkdir temp-dir")
        XCTAssertTrue(cdEffect.directoryChanged)
        XCTAssertTrue(cdEffect.mayMutateDirectory)
        XCTAssertEqual(tracker.state.currentWorkingDirectory, "/srv/deploy")

        let relEffect = tracker.applySubmittedCommand("cd Service-arm")
        XCTAssertTrue(relEffect.directoryChanged)
        XCTAssertFalse(relEffect.mayMutateDirectory)
        XCTAssertEqual(tracker.state.currentWorkingDirectory, "/srv/deploy/Service-arm")

        _ = tracker.applySubmittedCommand("cd ..")
        XCTAssertEqual(tracker.state.currentWorkingDirectory, "/srv/deploy")
    }

    func testPathContextExtractionCases() {
        let rootCtx = TerminalPathContext.extract(from: "cd /", currentDirectory: "~")
        XCTAssertEqual(rootCtx?.lookupDirectory, "/")
        XCTAssertEqual(rootCtx?.namePrefix, "")
        XCTAssertEqual(rootCtx?.typedTokenLength, 0)
        XCTAssertEqual(rootCtx?.directoriesOnly, true)

        let relCtx = TerminalPathContext.extract(from: "cd Se", currentDirectory: "/srv/deploy")
        XCTAssertEqual(relCtx?.lookupDirectory, "/srv/deploy")
        XCTAssertEqual(relCtx?.namePrefix, "Se")
        XCTAssertEqual(relCtx?.typedTokenLength, 2)
        XCTAssertEqual(relCtx?.directoriesOnly, true)

        let chainedCtx = TerminalPathContext.extract(
            from: "source env/bin/activate && cd /srv/de",
            currentDirectory: "~"
        )
        XCTAssertEqual(chainedCtx?.lookupDirectory, "/srv")
        XCTAssertEqual(chainedCtx?.namePrefix, "de")
        XCTAssertEqual(chainedCtx?.typedTokenLength, 2)
        XCTAssertEqual(chainedCtx?.directoriesOnly, true)

        let fileCtx = TerminalPathContext.extract(from: "bash push", currentDirectory: "/srv/deploy")
        XCTAssertEqual(fileCtx?.lookupDirectory, "/srv/deploy")
        XCTAssertEqual(fileCtx?.namePrefix, "push")
        XCTAssertEqual(fileCtx?.directoriesOnly, false)

        // Trailing space after path commands immediately lists current working directory (matching Termius)
        let cdSpace = TerminalPathContext.extract(from: "cd ", currentDirectory: "/mnt")
        XCTAssertEqual(cdSpace?.lookupDirectory, "/mnt")
        XCTAssertEqual(cdSpace?.namePrefix, "")
        XCTAssertEqual(cdSpace?.typedTokenLength, 0)
        XCTAssertEqual(cdSpace?.directoriesOnly, true)

        let lsFlagsSpace = TerminalPathContext.extract(from: "ls -la ", currentDirectory: "/mnt")
        XCTAssertEqual(lsFlagsSpace?.lookupDirectory, "/mnt")
        XCTAssertEqual(lsFlagsSpace?.namePrefix, "")
        XCTAssertEqual(lsFlagsSpace?.directoriesOnly, false)

        // Single-directory command with an existing path arg + trailing space must NOT re-list CWD
        XCTAssertNil(TerminalPathContext.extract(from: "cd /mnt ", currentDirectory: "/srv/deploy"))

        // Flags, bare tilde/dot, and non-path git args should not trigger path context
        XCTAssertNil(TerminalPathContext.extract(from: "ls -la", currentDirectory: "/srv/deploy"))
        XCTAssertNil(TerminalPathContext.extract(from: "cd ~", currentDirectory: "/srv/deploy"))
        XCTAssertNil(TerminalPathContext.extract(from: "cd ..", currentDirectory: "/srv/deploy"))
        XCTAssertNil(TerminalPathContext.extract(from: "git pull", currentDirectory: "/srv/deploy"))

        let tildeSlash = TerminalPathContext.extract(from: "cd ~/", currentDirectory: "/srv/deploy")
        XCTAssertEqual(tildeSlash?.lookupDirectory, "~")
        XCTAssertEqual(tildeSlash?.namePrefix, "")

        let escapedSpace = TerminalPathContext.extract(from: "cd My\\ Fo", currentDirectory: "/tmp")
        XCTAssertEqual(escapedSpace?.namePrefix, "My Fo")
        XCTAssertEqual(escapedSpace?.typedTokenLength, 6)
    }

    func testExactDirectoryMatchSuppressesNoiseAndRejectsScatteredFuzzySnippets() {
        let entries = [
            SFTPEntry(name: "Service-Backend", fullPath: "/srv/deploy/Service-Backend", isDirectory: true, size: 4096, permissions: "drwxr-xr-x"),
            SFTPEntry(name: "Service-Push", fullPath: "/srv/deploy/Service-Push", isDirectory: true, size: 4096, permissions: "drwxr-xr-x"),
            SFTPEntry(name: "Service-arm", fullPath: "/srv/deploy/Service-arm", isDirectory: true, size: 4096, permissions: "drwxr-xr-x"),
            SFTPEntry(name: "release-bundle-1001.zip", fullPath: "/srv/deploy/release-bundle-1001.zip", isDirectory: false, size: 1024, permissions: "-rw-r--r--")
        ]

        let noisySnippets = [
            Snippet(label: "Service Backend", command: "cd /srv/deploy/Service-Backend && git pull && bash deploy.sh"),
            Snippet(label: "Screen Deploy", command: "screen -dmS deploy_service_$(date +%s) bash -lc 'cd /srv/deploy/Service-Backend && bash deploy.sh'"),
            Snippet(label: "Control Plane", command: "cd /srv/deploy/ControlPlane && git pull && bash deploy.sh"),
            Snippet(label: "Media Gateway", command: "cd /srv/deploy/MediaGateway && git pull && bash deploy.sh"),
            Snippet(label: "App Worker", command: "cd /srv/deploy/AppWorker && git pull && bash deploy.sh")
        ]

        // Typing "cd Service-arm" matches the exact folder with no longer extension and matches ZERO unrelated snippets
        let ctx = TerminalPathContext.extract(from: "cd Service-arm", currentDirectory: "/srv/deploy")
        let items = engine.complete(
            currentLine: "cd Service-arm",
            activeQuery: "cd Service-arm",
            pathContext: ctx,
            directoryEntries: entries,
            commandHistory: ["cd Service-arm", "cd Service-Backend/"],
            snippets: noisySnippets,
            limit: 8
        )
        XCTAssertTrue(items.isEmpty, "Expected zero noisy candidates when exact directory is already typed, got: \(items.map(\.displayText))")

        // When a longer sibling exists (e.g. app + app-prod), typing "cd app" still offers "app-prod"
        let siblingEntries = [
            SFTPEntry(name: "app", fullPath: "/srv/app", isDirectory: true, size: 4096, permissions: "drwxr-xr-x"),
            SFTPEntry(name: "app-prod", fullPath: "/srv/app-prod", isDirectory: true, size: 4096, permissions: "drwxr-xr-x")
        ]
        let siblingCtx = TerminalPathContext.extract(from: "cd app", currentDirectory: "/srv")!
        let siblingItems = engine.matchPathEntries(siblingEntries, context: siblingCtx)
        XCTAssertEqual(siblingItems.map(\.displayText), ["app-prod"])

        // Typing "cd " in /mnt immediately shows CWD folders only (matching Termius)
        // and NEVER falsely matches unrelated snippets starting with "cdn..."
        let mntEntries = [
            SFTPEntry(name: "Wiki", fullPath: "/mnt/Wiki", isDirectory: true, size: 4096, permissions: "drwxr-xr-x"),
            SFTPEntry(name: "appdata", fullPath: "/mnt/appdata", isDirectory: true, size: 4096, permissions: "drwxr-xr-x"),
            SFTPEntry(name: "docker", fullPath: "/mnt/docker", isDirectory: true, size: 4096, permissions: "drwxr-xr-x"),
            SFTPEntry(name: "readme.txt", fullPath: "/mnt/readme.txt", isDirectory: false, size: 64, permissions: "-rw-r--r--")
        ]
        let cdSpaceCtx = TerminalPathContext.extract(from: "cd ", currentDirectory: "/mnt")
        let cdSpaceItems = engine.complete(
            currentLine: "cd ",
            activeQuery: "cd ",
            pathContext: cdSpaceCtx,
            directoryEntries: mntEntries,
            commandHistory: ["cd ..", "cd /mnt"],
            snippets: [Snippet(label: "cdn", command: "cdn1.example.com,cdn2.example.com")],
            limit: 8
        )
        XCTAssertEqual(cdSpaceItems.map(\.displayText), ["appdata", "docker", "Wiki"])
        XCTAssertTrue(cdSpaceItems.allSatisfy(\.isDirectoryItem))

        // Even without path entries, trailing-space "cd " must NOT match "cdn1..." or "abcd /tmp"
        let cdSpaceSnippets = engine.matchSnippetsInline(
            query: "cd",
            snippets: [
                Snippet(label: "cdn", command: "cdn1.example.com"),
                Snippet(label: "abcd", command: "echo abcd /tmp"),
                Snippet(label: "docker dir", command: "cd /srv/docker")
            ],
            limit: 8,
            requireTrailingWordEnd: true
        )
        XCTAssertEqual(cdSpaceSnippets.map(\.displayText), ["docker dir"])
        XCTAssertNil(cdSpaceSnippets.first?.secondaryText)
        XCTAssertEqual(cdSpaceSnippets.first?.snippet?.command, "cd /srv/docker")
    }

    func testInlineSnippetCompletionDisplaysLabelOnlyWithoutTrailingCommand() {
        let snippets = [
            Snippet(label: "重启核心服务", command: "docker compose -f /srv/prod/docker-compose.yml restart api"),
            Snippet(label: "docker push Service env", command: "docker buildx build --push -t registry.example.com/service:env ."),
            Snippet(label: "   ", command: "systemctl status nginx")
        ]

        // 1. Command-only match still displays the snippet name, with no secondary command text and no misapplied label ranges
        let byCommand = engine.matchSnippetsInline(query: "compose", snippets: snippets, limit: 8)
        XCTAssertEqual(byCommand.map(\.displayText), ["重启核心服务"])
        XCTAssertNil(byCommand.first?.secondaryText)
        XCTAssertEqual(byCommand.first?.matchRanges, [])

        // 2. Label-only match displays the snippet name cleanly without trailing command text
        let byLabel = engine.matchSnippetsInline(query: "重启", snippets: snippets, limit: 8)
        XCTAssertEqual(byLabel.map(\.displayText), ["重启核心服务"])
        XCTAssertNil(byLabel.first?.secondaryText)
        XCTAssertEqual(byLabel.first?.matchRanges, [MatchRange(start: 0, length: 2)])

        // 3. Matching both label and command still prioritizes showing the snippet name and highlights the label match
        let byBoth = engine.matchSnippetsInline(query: "docker", snippets: snippets, limit: 8)
        let bothItem = byBoth.first(where: { $0.snippet?.label == "docker push Service env" })
        XCTAssertEqual(bothItem?.displayText, "docker push Service env")
        XCTAssertNil(bothItem?.secondaryText)
        XCTAssertEqual(bothItem?.matchRanges, [MatchRange(start: 0, length: 6)])

        // 4. Unnamed snippet falls back to displaying command text without secondary text
        let unnamed = engine.matchSnippetsInline(query: "nginx", snippets: snippets, limit: 8)
        XCTAssertEqual(unnamed.map(\.displayText), ["systemctl status nginx"])
        XCTAssertNil(unnamed.first?.secondaryText)
        XCTAssertFalse(unnamed.first?.matchRanges.isEmpty ?? true)
    }

    func testMultiWordSnippetMatchingMatchesMidLabelAndMidCommandWords() {
        let snippets = [
            Snippet(
                label: "docker push Service env",
                command: "cd /srv/deploy/Service-Backend && git pull && docker buildx inspect --bootstrap mybuilder"
            ),
            Snippet(
                label: "docker push Service_Arm",
                command: "screen -dmS deploy_service bash -lc 'source /srv/envs/service/bin/activate'"
            ),
            Snippet(
                label: "docker push Worker",
                command: "cd /srv/deploy/Worker-Push && docker buildx build --push ."
            ),
            Snippet(
                label: "直接推送",
                command: "docker push registry.example.com/service:arm"
            )
        ]

        // Non-cd multi-word query ("push serv") should match both mid-label and mid-command word boundaries
        let pushServ = engine.complete(
            currentLine: "push serv",
            activeQuery: "push serv",
            pathContext: nil,
            directoryEntries: nil,
            commandHistory: [],
            snippets: snippets,
            limit: 8
        )
        let matchedLabels = pushServ.compactMap { $0.snippet?.label }
        XCTAssertTrue(matchedLabels.contains("docker push Service env"))
        XCTAssertTrue(matchedLabels.contains("docker push Service_Arm"))
        XCTAssertTrue(matchedLabels.contains("直接推送"))
        XCTAssertFalse(matchedLabels.contains("docker push Worker"))

        // Trailing space after a non-prefix word ("push ") should keep showing matching snippets
        let pushSpace = engine.complete(
            currentLine: "push ",
            activeQuery: "push",
            pathContext: nil,
            directoryEntries: nil,
            commandHistory: [],
            snippets: snippets,
            limit: 8
        )
        XCTAssertEqual(pushSpace.count, 4)

        // Non-adjacent multi-token query in order ("push arm") should match "docker push Service_Arm"
        let pushArm = engine.matchSnippetsInline(
            query: "push arm",
            snippets: snippets,
            limit: 8
        )
        let armLabels = pushArm.compactMap { $0.snippet?.label }
        XCTAssertTrue(armLabels.contains("docker push Service_Arm"))
        XCTAssertTrue(armLabels.contains("直接推送"))
        XCTAssertFalse(armLabels.contains("docker push Worker"))
    }

    func testCommandHistoryStorePersistenceAndFiltering() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("TermFlowHistoryTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let hostId = UUID()
        let store = CommandHistoryStore(dataDirectory: tempDir)

        // Leading space, comments, single-char, and secret-bearing commands are skipped
        XCTAssertFalse(store.record(rawCommand: " ls -la", hostId: hostId))
        XCTAssertFalse(store.record(rawCommand: "# comment", hostId: hostId))
        XCTAssertFalse(store.record(rawCommand: "l", hostId: hostId))
        XCTAssertFalse(store.record(rawCommand: "export DB_PASSWORD=secret", hostId: hostId))

        XCTAssertTrue(store.record(rawCommand: "cd /srv/deploy", hostId: hostId))
        XCTAssertTrue(store.record(rawCommand: "git pull", hostId: hostId))
        XCTAssertTrue(store.record(rawCommand: "cd /srv/deploy", hostId: hostId)) // MRU bump
        store.flushForTesting()

        let reloaded = CommandHistoryStore(dataDirectory: tempDir)
        XCTAssertEqual(reloaded.commands(for: hostId), ["cd /srv/deploy", "git pull"])
    }

    func testSymlinkDirectoryAppendsTrailingSlashInDirectoriesOnlyCommands() {
        let entries = [
            SFTPEntry(name: "current", fullPath: "/srv/current", isDirectory: false, isSymlink: true, size: 12, permissions: "lrwxrwxrwx"),
            SFTPEntry(name: "notes.txt", fullPath: "/srv/notes.txt", isDirectory: false, isSymlink: false, size: 42, permissions: "-rw-r--r--")
        ]

        let cdCtx = TerminalPathContext.extract(from: "cd cur", currentDirectory: "/srv")!
        let cdItems = engine.matchPathEntries(entries, context: cdCtx)
        XCTAssertEqual(cdItems.count, 1)
        if case let .directory(_, replacementToken, _) = cdItems[0].kind {
            XCTAssertEqual(replacementToken, "current/")
        } else {
            XCTFail("Expected .directory completion for symlink under cd")
        }

        let pushdCtx = TerminalPathContext.extract(from: "pushd ", currentDirectory: "/srv")!
        let pushdItems = engine.matchPathEntries(entries, context: pushdCtx)
        XCTAssertEqual(pushdItems.count, 1)
        if case let .directory(_, replacementToken, _) = pushdItems[0].kind {
            XCTAssertEqual(replacementToken, "current/")
        } else {
            XCTFail("Expected .directory completion for symlink under pushd")
        }

        let catCtx = TerminalPathContext.extract(from: "cat cur", currentDirectory: "/srv")!
        let catItems = engine.matchPathEntries(entries, context: catCtx)
        XCTAssertEqual(catItems.count, 1)
        if case let .file(_, replacementToken, _) = catItems[0].kind {
            XCTAssertEqual(replacementToken, "current")
        } else {
            XCTFail("Expected .file completion without slash for symlink under cat")
        }
    }

    func testURLAndRemoteHostColonTokensDoNotTriggerPathContext() {
        XCTAssertNil(TerminalPathContext.extract(from: "curl https://example.com/foo", currentDirectory: "~"))
        XCTAssertNil(TerminalPathContext.extract(from: "scp ops@host:app/file", currentDirectory: "~"))
        XCTAssertNil(TerminalPathContext.extract(from: "rsync ops@host:remote", currentDirectory: "~"))
    }

    func testMultilineCurrentLineUsesLastSegmentForPathContext() {
        let ctx = TerminalPathContext.extract(from: "cd /tmp\ncd /srv/", currentDirectory: "~")
        XCTAssertEqual(ctx?.lookupDirectory, "/srv")
        XCTAssertEqual(ctx?.namePrefix, "")
        XCTAssertEqual(ctx?.directoriesOnly, true)
    }

    func testCommandHistoryStoreDeterministicScopeEvictionAfterReload() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("TermFlowHistoryLRU-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let h1 = UUID()
        let h2 = UUID()
        let h3 = UUID()
        let h4 = UUID()

        let store = CommandHistoryStore(dataDirectory: tempDir, maxEntriesPerScope: 10, maxScopes: 4)
        XCTAssertTrue(store.record(rawCommand: "echo h1", hostId: h1))
        XCTAssertTrue(store.record(rawCommand: "echo h2", hostId: h2))
        XCTAssertTrue(store.record(rawCommand: "echo h3", hostId: h3))
        XCTAssertTrue(store.record(rawCommand: "echo local", hostId: nil))
        // Touch h3 and h2 so h1 becomes the true LRU scope (order: h2, h3, local, h1)
        XCTAssertTrue(store.record(rawCommand: "ls h3", hostId: h3))
        XCTAssertTrue(store.record(rawCommand: "ls h2", hostId: h2))
        store.flushForTesting()

        let reloaded = CommandHistoryStore(dataDirectory: tempDir, maxEntriesPerScope: 10, maxScopes: 4)
        // Adding h4 must deterministically evict h1 (true LRU) and retain local/h3/h2/h4
        XCTAssertTrue(reloaded.record(rawCommand: "echo h4", hostId: h4))
        XCTAssertTrue(reloaded.commands(for: h1).isEmpty)
        XCTAssertFalse(reloaded.commands(for: nil).isEmpty)
        XCTAssertFalse(reloaded.commands(for: h2).isEmpty)
        XCTAssertFalse(reloaded.commands(for: h3).isEmpty)
        XCTAssertFalse(reloaded.commands(for: h4).isEmpty)
    }

    func testCommandHistoryStoreFiltersExtendedSensitiveTokensAndLegacySnapshot() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("TermFlowHistorySensitive-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let store = CommandHistoryStore(dataDirectory: tempDir)
        XCTAssertFalse(store.record(rawCommand: "SSHPASS=hunter2 ssh ops@prod", hostId: nil))
        XCTAssertFalse(store.record(rawCommand: "export SSHPASS=hunter2 && ssh ops@prod", hostId: nil))
        XCTAssertFalse(store.record(rawCommand: "PRIVATE_KEY_PASSPHRASE=abc ssh-add", hostId: nil))
        XCTAssertFalse(store.record(rawCommand: "AWS_SECRET_ACCESS_KEY=xyz aws s3 ls", hostId: nil))
        XCTAssertFalse(store.record(rawCommand: "GITHUB_TOKEN=ghp_12345 gh api user", hostId: nil))
        XCTAssertFalse(store.record(rawCommand: "curl -H 'Authorization: Bearer tok123' https://api.example.com", hostId: nil))
        XCTAssertTrue(store.record(rawCommand: "git status", hostId: nil))
        store.flushForTesting()

        // Write a legacy snapshot without scopeOrder and verify deterministic load + local priority
        let legacyURL = tempDir.appendingPathComponent("command-history.json")
        let legacyJSON = """
        {
          "schemaVersion": 1,
          "scopes": {
            "host-b": ["cmd-b"],
            "host-a": ["cmd-a"],
            "local": ["git status"]
          }
        }
        """
        try legacyJSON.write(to: legacyURL, atomically: true, encoding: .utf8)

        let reloaded = CommandHistoryStore(dataDirectory: tempDir, maxEntriesPerScope: 10, maxScopes: 4)
        XCTAssertEqual(reloaded.commands(forScope: "local"), ["git status"])
        XCTAssertEqual(reloaded.commands(forScope: "host-a"), ["cmd-a"])
        XCTAssertEqual(reloaded.commands(forScope: "host-b"), ["cmd-b"])
    }

    func testDockerImageTagsQuotedPathsAndSudoFlagsInPathContext() {
        // Docker image tags and registry refs must NOT trigger path completion
        XCTAssertNil(TerminalPathContext.extract(from: "docker pull ghcr.io/org/app:v1", currentDirectory: "/tmp"))
        XCTAssertNil(TerminalPathContext.extract(from: "docker pull org/app:v1", currentDirectory: "/tmp"))
        XCTAssertNil(TerminalPathContext.extract(from: "docker pull python:3.12-slim", currentDirectory: "/tmp"))
        // Explicit local path containing ':' still triggers completion
        let explicitColon = TerminalPathContext.extract(from: "cat ./my:dir/fi", currentDirectory: "/tmp")
        XCTAssertEqual(explicitColon?.lookupDirectory, "/tmp/my:dir")
        XCTAssertEqual(explicitColon?.namePrefix, "fi")

        // Closed quotes strip trailing quote cleanly and preserve quote context for replacement
        let closedDouble = TerminalPathContext.extract(from: "cd \"my dir/sub\"", currentDirectory: "/tmp")
        XCTAssertEqual(closedDouble?.lookupDirectory, "/tmp/my dir")
        XCTAssertEqual(closedDouble?.namePrefix, "sub")
        XCTAssertEqual(closedDouble?.typedTokenLength, 4)
        XCTAssertEqual(closedDouble?.isInsideDoubleQuotes, true)
        XCTAssertEqual(closedDouble?.isInsideSingleQuotes, false)

        let closedSingle = TerminalPathContext.extract(from: "cd 'my dir/sub'", currentDirectory: "/tmp")
        XCTAssertEqual(closedSingle?.lookupDirectory, "/tmp/my dir")
        XCTAssertEqual(closedSingle?.namePrefix, "sub")
        XCTAssertEqual(closedSingle?.typedTokenLength, 4)
        XCTAssertEqual(closedSingle?.isInsideSingleQuotes, true)

        // Opening quote after ~/ strips opening quote and tracks inDoubleQuotes
        let tildeQuoted = TerminalPathContext.extract(from: "cd ~/\"my dir", currentDirectory: "/tmp")
        XCTAssertEqual(tildeQuoted?.lookupDirectory, "~")
        XCTAssertEqual(tildeQuoted?.namePrefix, "my dir")
        XCTAssertEqual(tildeQuoted?.typedTokenLength, 6)
        XCTAssertEqual(tildeQuoted?.isInsideDoubleQuotes, true)

        let tildeQuoteStart = TerminalPathContext.extract(from: "cd ~/\"", currentDirectory: "/tmp")
        XCTAssertEqual(tildeQuoteStart?.lookupDirectory, "~")
        XCTAssertEqual(tildeQuoteStart?.namePrefix, "")
        XCTAssertEqual(tildeQuoteStart?.typedTokenLength, 0)
        XCTAssertEqual(tildeQuoteStart?.isInsideDoubleQuotes, true)

        // sudo flags unwrapping
        let sudoCd = TerminalPathContext.extract(from: "sudo -u root cd /tm", currentDirectory: "~")
        XCTAssertEqual(sudoCd?.lookupDirectory, "/")
        XCTAssertEqual(sudoCd?.namePrefix, "tm")
        XCTAssertEqual(sudoCd?.directoriesOnly, true)

        let sudoMultiFlag = TerminalPathContext.extract(from: "sudo -n --user=root -- cd /srv/de", currentDirectory: "~")
        XCTAssertEqual(sudoMultiFlag?.lookupDirectory, "/srv")
        XCTAssertEqual(sudoMultiFlag?.namePrefix, "de")
        XCTAssertEqual(sudoMultiFlag?.directoriesOnly, true)

        let sudoVim = TerminalPathContext.extract(from: "sudo -E vim /etc/hos", currentDirectory: "~")
        XCTAssertEqual(sudoVim?.lookupDirectory, "/etc")
        XCTAssertEqual(sudoVim?.namePrefix, "hos")
        XCTAssertEqual(sudoVim?.directoriesOnly, false)

        XCTAssertNil(TerminalPathContext.extract(from: "sudo -u ", currentDirectory: "~"))
        XCTAssertNil(TerminalPathContext.extract(from: "sudo -u ro", currentDirectory: "~"))
    }
}
