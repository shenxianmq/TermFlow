import XCTest
@testable import TermFlowCore

final class SSHHostKeyMismatchTests: XCTestCase {
    private func makeTempDirectory(name: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("TermFlowCoreTests-\(name)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    func testParserExtractsExactOpenSSHHostKeyMismatchDetails() throws {
        let sampleOutput = """
        @@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@
        @    WARNING: REMOTE HOST IDENTIFICATION HAS CHANGED!     @
        @@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@
        IT IS POSSIBLE THAT SOMEONE IS DOING SOMETHING NASTY!
        Someone could be eavesdropping on you right now (man-in-the-middle attack)!
        It is also possible that a host key has just been changed.
        The fingerprint for the ED25519 key sent by the remote host is
        SHA256:6YvW9s+uMW2U2ElwPgBOcF6vehO8j2FBH36EBUIp0Ss.
        Please contact your system administrator.
        Add correct host key in /Users/demo/.ssh/known_hosts to get rid of this message.
        Offending ED25519 key in /Users/demo/.ssh/known_hosts:5
        Host key for 10.10.10.1 has changed and you have requested strict checking.
        Host key verification failed.
        """

        let mismatch = try XCTUnwrap(SSHHostKeyMismatchParser.parse(from: sampleOutput))
        XCTAssertEqual(mismatch.hostIdentifier, "10.10.10.1")
        XCTAssertEqual(mismatch.keyType, "ED25519")
        XCTAssertEqual(mismatch.fingerprint, "SHA256:6YvW9s+uMW2U2ElwPgBOcF6vehO8j2FBH36EBUIp0Ss")
        XCTAssertEqual(mismatch.knownHostsPath, "/Users/demo/.ssh/known_hosts")
        XCTAssertEqual(mismatch.offendingLineNumber, 5)
    }

    func testParserHandlesSoftWrappedNarrowTerminalRowsAndCustomPort() throws {
        let rows: [(text: String, isWrapped: Bool)] = [
            ("@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@", false),
            ("@ WARNING: REMOTE HOST IDENTIFICATION HAS CHANGED! @", false),
            ("The fingerprint for the RSA key sent by the remote host is", false),
            ("SHA256:AbCdEf0123456789+/", false),
            ("xyz987654321.", true),
            ("Offending RSA key in /Users/VeryLongUserName/.ssh/cust", false),
            ("om_known_hosts:12", true),
            ("Host key for [10.10.10.1]:2222 has changed and you have requested strict checking.", false),
            ("Host key verification failed.", false)
        ]

        let unwrapped = SSHHostKeyMismatchParser.unwrapTerminalRows(rows)
        let mismatch = try XCTUnwrap(SSHHostKeyMismatchParser.parse(from: unwrapped))
        XCTAssertEqual(mismatch.hostIdentifier, "[10.10.10.1]:2222")
        XCTAssertEqual(mismatch.keyType, "RSA")
        XCTAssertEqual(mismatch.fingerprint, "SHA256:AbCdEf0123456789+/xyz987654321")
        XCTAssertEqual(mismatch.knownHostsPath, "/Users/VeryLongUserName/.ssh/custom_known_hosts")
        XCTAssertEqual(mismatch.offendingLineNumber, 12)
    }

    func testParserIgnoresUnrelatedSSHErrors() {
        XCTAssertNil(SSHHostKeyMismatchParser.parse(from: "ssh: connect to host 10.10.10.1 port 22: Connection refused"))
        XCTAssertNil(SSHHostKeyMismatchParser.parse(from: "Permission denied (publickey,password)."))
        XCTAssertNil(SSHHostKeyMismatchParser.parse(from: "Host key verification failed."))
    }

    func testKnownHostsRemoveConflictingEntriesHandlesMultipleKeysCommaListsAndHashedLines() throws {
        let tempDir = try makeTempDirectory(name: "knownhosts-mismatch-cleanup")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let knownHostsURL = tempDir.appendingPathComponent("known_hosts")
        let initial = [
            "# comment line",
            "192.168.1.10 ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOtherHostKey1111111111111111",
            "10.10.10.1,router.lan ssh-rsa AAAAB3NzaC1yc2EAAAADAQABAAABgQCRouterOldRSAKey1111",
            "|1|abcdef123456=|hashedhost== ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIHashedHostKey1",
            "10.10.10.1 ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOldEd25519Key1010101010101010",
            "10.10.10.1 ecdsa-sha2-nistp256 AAAAE2VjZHNhLXNoYTItbmlzdHAyNTYAAAAIOldECDSAKey"
        ].joined(separator: "\n") + "\n"
        try initial.write(to: knownHostsURL, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: knownHostsURL.path)

        let manager = KnownHostsManager(fileURL: knownHostsURL)
        let mismatch = SSHHostKeyMismatch(
            hostIdentifier: "10.10.10.1",
            keyType: "ED25519",
            fingerprint: "SHA256:NewFingerprint",
            knownHostsPath: knownHostsURL.path,
            offendingLineNumber: 5
        )

        let affected = try manager.removeConflictingEntries(for: mismatch)
        XCTAssertEqual(affected, 3, "Should strip 10.10.10.1 from comma row and remove both 10.10.10.1 standalone rows")

        let remaining = try manager.loadEntries()
        XCTAssertEqual(remaining.map(\.hostPattern), [
            "192.168.1.10",
            "router.lan",
            "|1|abcdef123456=|hashedhost=="
        ])

        let perms = (try FileManager.default.attributesOfItem(atPath: knownHostsURL.path)[.posixPermissions] as? NSNumber)?.intValue
        XCTAssertEqual(perms, 0o600)

        // Now verify hashed line removal by exact offending line number (now line 4 after prior edits).
        let hashedLineNumber = try XCTUnwrap(remaining.first(where: { $0.hostPattern.hasPrefix("|1|") })?.lineNumber)
        let hashedMismatch = SSHHostKeyMismatch(
            hostIdentifier: "hashed.example.com",
            keyType: "ED25519",
            fingerprint: "SHA256:HashedNew",
            knownHostsPath: knownHostsURL.path,
            offendingLineNumber: hashedLineNumber
        )
        let hashedAffected = try manager.removeConflictingEntries(for: hashedMismatch)
        XCTAssertEqual(hashedAffected, 1)
        XCTAssertEqual(try manager.loadEntries().map(\.hostPattern), ["192.168.1.10", "router.lan"])
    }
}
