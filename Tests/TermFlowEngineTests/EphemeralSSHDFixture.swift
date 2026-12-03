import Darwin
import Foundation
import TermFlowCore
@testable import TermFlowEngine

struct EphemeralSSHDEnv: Decodable, Sendable {
    let port: Int
    let host: String
    let user: String
    let client_key_path: String
    let host_pub_path: String
    let pid: Int32
    let sftp_root: String
}

final class EphemeralSSHDFixture: @unchecked Sendable {
    let stateDir: URL
    let env: EphemeralSSHDEnv
    let knownHostsPath: String
    private let scriptPath: String
    private var stopped = false

    init(repoRoot: URL) throws {
        self.scriptPath = repoRoot.appendingPathComponent("scripts/ephemeral-sshd-fixture.sh").path
        guard FileManager.default.isExecutableFile(atPath: scriptPath) else {
            throw NSError(
                domain: "EphemeralSSHDFixture",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "Fixture script not executable at \(scriptPath)"]
            )
        }

        let dir = URL(fileURLWithPath: "/tmp", isDirectory: true)
            .appendingPathComponent("tf-engine-sshd-\(UUID().uuidString.prefix(8))", isDirectory: true)
        self.stateDir = dir
        self.knownHostsPath = dir.appendingPathComponent("known_hosts").path

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/bin/bash")
        proc.arguments = [scriptPath, "start", dir.path]
        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = errPipe
        try proc.run()
        proc.waitUntilExit()

        let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
        let errData = errPipe.fileHandleForReading.readDataToEndOfFile()

        guard proc.terminationStatus == 0 else {
            let errStr = String(data: errData, encoding: .utf8) ?? ""
            throw NSError(
                domain: "EphemeralSSHDFixture",
                code: Int(proc.terminationStatus),
                userInfo: [NSLocalizedDescriptionKey: "ephemeral-sshd-fixture start failed: \(errStr)"]
            )
        }

        let envJSONPath = (String(data: outData, encoding: .utf8) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let jsonData = try Data(contentsOf: URL(fileURLWithPath: envJSONPath))
        self.env = try JSONDecoder().decode(EphemeralSSHDEnv.self, from: jsonData)
    }

    func resolvedConfig(extraOptions: [String: String] = [:]) -> SSHResolvedConfig {
        let host = Host(
            label: "Ephemeral SSHD",
            hostname: env.host,
            port: env.port,
            username: env.user,
            authMethod: .privateKey,
            keepAliveSeconds: 15,
            compression: false
        )
        var opts: [String: String] = [
            "StrictHostKeyChecking": "no",
            "UserKnownHostsFile": knownHostsPath,
            "IdentitiesOnly": "yes",
            "LogLevel": "ERROR",
            "ControlMaster": "no"
        ]
        for (k, v) in extraOptions {
            opts[k] = v
        }
        return SSHResolvedConfig(
            host: host,
            privateKeyPath: env.client_key_path,
            extraSSHOptions: opts
        )
    }

    func stop() {
        guard !stopped else { return }
        stopped = true
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/bin/bash")
        proc.arguments = [scriptPath, "stop", stateDir.path]
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        try? proc.run()
        proc.waitUntilExit()
    }

    deinit {
        stop()
    }

    static func locateRepoRoot(from filePath: String = #filePath) -> URL {
        // Resolve symlinks in case tests are run from a temporary symlinked harness.
        let resolved = URL(fileURLWithPath: filePath).resolvingSymlinksInPath()
        var current = resolved.deletingLastPathComponent()
        for _ in 0..<8 {
            let candidate = current.appendingPathComponent("scripts/ephemeral-sshd-fixture.sh")
            if FileManager.default.fileExists(atPath: candidate.path) {
                return current
            }
            current = current.deletingLastPathComponent()
        }
        return URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
    }

    static func allocateFreeTCPPort() throws -> Int {
        let sock = socket(AF_INET, SOCK_STREAM, 0)
        guard sock >= 0 else {
            throw NSError(domain: "EphemeralSSHDFixture", code: 2, userInfo: nil)
        }
        defer { Darwin.close(sock) }

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))

        let bindRC = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.bind(sock, sockPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindRC == 0 else {
            throw NSError(domain: "EphemeralSSHDFixture", code: 3, userInfo: nil)
        }

        var boundAddr = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let nameRC = withUnsafeMutablePointer(to: &boundAddr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.getsockname(sock, sockPtr, &len)
            }
        }
        guard nameRC == 0 else {
            throw NSError(domain: "EphemeralSSHDFixture", code: 4, userInfo: nil)
        }
        return Int(UInt16(bigEndian: boundAddr.sin_port))
    }
}
