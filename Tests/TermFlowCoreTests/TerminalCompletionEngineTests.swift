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
        XCTAssertEqual(cdSpaceSnippets.map(\.displayText), ["cd /srv/docker"])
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
}
