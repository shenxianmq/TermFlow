import XCTest
@testable import TermFlowCore

final class SnippetMatcherTests: XCTestCase {
    private let matcher = SnippetMatcher()

    func testQueryPuSurfacesAllFiveScreenshotCommandsWithExactUTF16Ranges() {
        let snapshot = SampleDataFactory.defaultSnapshot()
        let matches = matcher.match(query: "pu", in: snapshot.snippets, limit: 8)

        let expectedCommands = [
            "vi ~/.ssh/id_rsa.pub",
            "docker pull python:3.12-slim",
            "git pull origin main",
            "git pull upstream develop",
            "docker push ghcr.io/example/app:latest"
        ]

        let matchedCommands = Set(matches.map { $0.snippet.command })
        for cmd in expectedCommands {
            XCTAssertTrue(matchedCommands.contains(cmd), "Expected '\(cmd)' to appear in top 8 matches for 'pu'")
        }

        // Verify exact UTF-16 match ranges slice back to "pu" case-insensitively
        for match in matches where expectedCommands.contains(match.snippet.command) {
            XCTAssertFalse(match.commandMatchRanges.isEmpty, "Expected command match ranges for '\(match.snippet.command)'")
            let nsCmd = match.snippet.command as NSString
            let extracted = match.commandMatchRanges.map {
                nsCmd.substring(with: NSRange(location: $0.start, length: $0.length))
            }.joined()
            XCTAssertEqual(extracted.lowercased(), "pu", "UTF-16 range mismatch for '\(match.snippet.command)'")
        }
    }

    func testRankingPrefersPrefixThenBoundaryThenSubstringThenFuzzy() {
        let snippets = [
            Snippet(label: "Fuzzy", command: "d_o_c_k_e_r ps"),
            Snippet(label: "Substring", command: "mydocker ps"),
            Snippet(label: "Boundary", command: "sudo docker ps"),
            Snippet(label: "Prefix", command: "docker ps")
        ]

        let matches = matcher.match(query: "dock", in: snippets, limit: 4)
        XCTAssertEqual(matches.map { $0.snippet.label }, ["Prefix", "Boundary", "Substring", "Fuzzy"])
    }

    func testUsageAndRecencyBoostBreaksTies() {
        let now = Date()
        let lowUsage = Snippet(label: "Low", command: "git pull origin main", usageCount: 1, lastUsedAt: now.addingTimeInterval(-86_400 * 60))
        let highUsage = Snippet(label: "High", command: "git pull origin dev", usageCount: 40, lastUsedAt: now.addingTimeInterval(-60))

        let matches = matcher.match(query: "git pull", in: [lowUsage, highUsage], limit: 2)
        XCTAssertEqual(matches.first?.snippet.label, "High")
    }

    func testCJKAndEmojiUTF16MatchRangeSafety() {
        let emojiSnippet = Snippet(
            label: "🚀 部署容器",
            command: "echo '🚀 部署' && docker pull nginx:alpine"
        )

        // ASCII query inside string containing emoji (UTF-16 length 2) + CJK (UTF-16 length 1 each)
        let asciiMatches = matcher.match(query: "pu", in: [emojiSnippet], limit: 5)
        XCTAssertEqual(asciiMatches.count, 1)
        let nsCmd = emojiSnippet.command as NSString
        let asciiSliced = asciiMatches[0].commandMatchRanges.map {
            nsCmd.substring(with: NSRange(location: $0.start, length: $0.length))
        }.joined()
        XCTAssertEqual(asciiSliced, "pu")

        // CJK query
        let cjkMatches = matcher.match(query: "部署", in: [emojiSnippet], limit: 5)
        XCTAssertEqual(cjkMatches.count, 1)
        let cjkSliced = cjkMatches[0].commandMatchRanges.map {
            nsCmd.substring(with: NSRange(location: $0.start, length: $0.length))
        }.joined()
        XCTAssertEqual(cjkSliced, "部署")

        let nsLabel = emojiSnippet.label as NSString
        let labelSliced = cjkMatches[0].labelMatchRanges.map {
            nsLabel.substring(with: NSRange(location: $0.start, length: $0.length))
        }.joined()
        XCTAssertEqual(labelSliced, "部署")

        // Emoji query (surrogate pair = UTF-16 length 2)
        let emojiMatches = matcher.match(query: "🚀", in: [emojiSnippet], limit: 5)
        XCTAssertEqual(emojiMatches.count, 1)
        XCTAssertEqual(emojiMatches[0].labelMatchRanges, [MatchRange(start: 0, length: 2)])
    }

    func testVariableExtractionAndExpansion() {
        let cmd = "docker buildx build -t {{image}}:{{tag:latest}} --target {{stage:prod}} {{image}}"
        let vars = SnippetMatcher.extractVariables(from: cmd)

        XCTAssertEqual(vars, [
            SnippetVariable(name: "image", defaultValue: nil),
            SnippetVariable(name: "tag", defaultValue: "latest"),
            SnippetVariable(name: "stage", defaultValue: "prod")
        ])

        let expanded = SnippetMatcher.expandVariables(
            in: cmd,
            values: ["image": "example/app", "tag": "v2.0"]
        )
        XCTAssertEqual(expanded, "docker buildx build -t example/app:v2.0 --target prod example/app")

        // Missing required variable without default preserves placeholder
        let partial = SnippetMatcher.expandVariables(in: "ssh {{user}}@{{host:127.0.0.1}}", values: [:])
        XCTAssertEqual(partial, "ssh {{user}}@127.0.0.1")
    }

    func testDockerGoTemplatesAreNotTreatedAsSnippetVariables() {
        let dockerCmd = "docker ps --format 'table {{.Names}}\\t{{.Status}}\\t{{.Ports}}'"
        XCTAssertTrue(SnippetMatcher.extractVariables(from: dockerCmd).isEmpty)
        XCTAssertEqual(SnippetMatcher.expandVariables(in: dockerCmd, values: [:]), dockerCmd)

        let mixedCmd = "docker ps --filter name={{service:web}} --format 'table {{.Names}}\\t{{.Status}}'"
        XCTAssertEqual(
            SnippetMatcher.extractVariables(from: mixedCmd),
            [SnippetVariable(name: "service", defaultValue: "web")]
        )
        XCTAssertEqual(
            SnippetMatcher.expandVariables(in: mixedCmd, values: ["service": "api"]),
            "docker ps --filter name=api --format 'table {{.Names}}\\t{{.Status}}'"
        )
    }

    func testShortQueryStrictContiguousModeRejectsFuzzySubsequences() {
        let snippets = [
            Snippet(label: "List Open Ports", command: "lsof -i"),
            Snippet(label: "List All Files", command: "ls -la"),
            Snippet(label: "Health Check", command: "curl -sS -o /dev/null https://example.com"),
            Snippet(label: "Pull Service", command: "git pull origin main"),
            Snippet(label: "Docker Live Stats", command: "docker stats --no-stream")
        ]

        // Default (fuzzy enabled) may match scattered subsequences like "curl -sS" or "Pull Service"
        let fuzzyMatches = matcher.match(query: "ls", in: snippets, limit: 8)
        XCTAssertGreaterThan(fuzzyMatches.count, 2)

        // Strict contiguous mode (allowFuzzySubsequence: false) only matches contiguous "ls"
        let strictMatches = matcher.match(query: "ls", in: snippets, limit: 8, allowFuzzySubsequence: false)
        let strictCommands = Set(strictMatches.map(\.snippet.command))
        XCTAssertEqual(strictCommands, ["lsof -i", "ls -la"])
        XCTAssertFalse(strictCommands.contains("curl -sS -o /dev/null https://example.com"))
        XCTAssertFalse(strictCommands.contains("git pull origin main"))
        XCTAssertFalse(strictCommands.contains("docker stats --no-stream"))

        // Unicode strict contiguous mode also rejects non-contiguous subsequences
        let cjkSnippets = [
            Snippet(label: "部署生产环境", command: "deploy prod"),
            Snippet(label: "部属与发布流程", command: "release flow")
        ]
        let strictCJK = matcher.match(query: "部署", in: cjkSnippets, limit: 8, allowFuzzySubsequence: false)
        XCTAssertEqual(strictCJK.map(\.snippet.label), ["部署生产环境"])
    }

    func testExpandVariablesCollectsRepeatedDefaultsAndPreservesExplicitEmptyValue() {
        let repeatedDefaultCmd = "cp {{file}} {{file:a.txt}}"
        XCTAssertEqual(
            SnippetMatcher.expandVariables(in: repeatedDefaultCmd, values: [:]),
            "cp a.txt a.txt"
        )

        let explicitEmptyCmd = "journalctl -u {{svc}} -n {{lines:200}}"
        XCTAssertEqual(
            SnippetMatcher.expandVariables(in: explicitEmptyCmd, values: ["svc": "nginx", "lines": ""]),
            "journalctl -u nginx -n "
        )

        let conflictingDefaults = "{{a}} {{a:1}} {{a:2}}"
        XCTAssertEqual(
            SnippetMatcher.expandVariables(in: conflictingDefaults, values: [:]),
            "1 1 1"
        )
        XCTAssertEqual(
            SnippetMatcher.expandVariables(in: conflictingDefaults, values: ["a": "override"]),
            "override override override"
        )
    }
}
