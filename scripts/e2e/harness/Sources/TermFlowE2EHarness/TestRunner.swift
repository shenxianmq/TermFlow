import CryptoKit
import Darwin
import Foundation
import TermFlowCore
import TermFlowEngine
import TermFlowUI

public struct SSHDEnv: Codable, Sendable {
    public let port: Int
    public let host: String
    public let user: String
    public let client_key_path: String
    public let host_pub_path: String
    public let pid: Int32
    public let sftp_root: String
}

public struct TestCaseResult: Codable, Sendable {
    public let id: String
    public let group: String
    public let features: [String]
    public let passed: Bool
    public let durationMs: Double
    public let detail: String
}

public struct BM01Result: Codable, Sendable {
    public let local_p50: Double
    public let local_p95: Double
    public let ssh_p50: Double
    public let ssh_p95: Double
    public let passed: Bool
}

public struct BM02Result: Codable, Sendable {
    public let duration_s: Double
    public let throughput_mb_s: Double
    public let max_stall_ms: Double
    public let post_burst_ping_ms: Double
    public let passed: Bool
}

public struct BM03Result: Codable, Sendable {
    public let sftp_500_cold_p95: Double
    public let completion_warm_p95: Double
    public let cwd_update_p95: Double
    public let passed: Bool
}

public struct BM04Result: Codable, Sendable {
    public let p50: Double
    public let p95: Double
    public let max: Double
    public let expand_p95: Double
    public let passed: Bool
}

public struct HarnessBenchmarks: Codable, Sendable {
    public var bm01: BM01Result?
    public var bm02: BM02Result?
    public var bm03: BM03Result?
    public var bm04: BM04Result?
}

public struct HarnessReport: Codable, Sendable {
    public let tier: String
    public let timestamp: String
    public let total: Int
    public let passed: Int
    public let failed: Int
    public let results: [TestCaseResult]
    public let benchmarks: HarnessBenchmarks?
}

public struct E2EFailure: Error, LocalizedError, Sendable {
    public let message: String
    public init(_ message: String) { self.message = message }
    public var errorDescription: String? { message }
}

@inline(__always)
public func check(_ condition: Bool, _ message: @autoclosure () -> String) throws {
    if !condition {
        throw E2EFailure(message())
    }
}

@inline(__always)
public func checkEqual<T: Equatable>(_ actual: T, _ expected: T, _ context: @autoclosure () -> String = "") throws {
    if actual != expected {
        let prefix = context()
        let msg = prefix.isEmpty ? "Expected \(expected), got \(actual)" : "\(prefix): expected \(expected), got \(actual)"
        throw E2EFailure(msg)
    }
}

public func makeVaultJSONEncoder() -> JSONEncoder {
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .iso8601
    return encoder
}

public func makeVaultJSONDecoder() -> JSONDecoder {
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601
    return decoder
}

public final class E2EContext: @unchecked Sendable {
    public let projectRoot: URL
    public let tmpRoot: URL
    public let sshdEnv: SSHDEnv
    public let bastionEnv: SSHDEnv?
    public let dataDir: URL
    public let ephemeralRoot: URL
    public let knownHostsURL: URL
    public let mockRespondersPath: URL
    public let appBundleURL: URL

    public init(
        projectRoot: URL,
        tmpRoot: URL,
        sshdEnv: SSHDEnv,
        bastionEnv: SSHDEnv?,
        dataDir: URL,
        ephemeralRoot: URL,
        knownHostsURL: URL,
        mockRespondersPath: URL,
        appBundleURL: URL
    ) {
        self.projectRoot = projectRoot
        self.tmpRoot = tmpRoot
        self.sshdEnv = sshdEnv
        self.bastionEnv = bastionEnv
        self.dataDir = dataDir
        self.ephemeralRoot = ephemeralRoot
        self.knownHostsURL = knownHostsURL
        self.mockRespondersPath = mockRespondersPath
        self.appBundleURL = appBundleURL
    }

    public func makeSubdir(_ name: String) throws -> URL {
        let url = tmpRoot.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    public func makeIsolatedEnv(name: String) throws -> (dataDir: URL, ephemeralRoot: URL, knownHostsURL: URL) {
        let base = try makeSubdir("iso-\(name)-\(UUID().uuidString.prefix(8))")
        let d = base.appendingPathComponent("data", isDirectory: true)
        let e = base.appendingPathComponent("ephemeral", isDirectory: true)
        let kh = base.appendingPathComponent("known_hosts", isDirectory: false)
        try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: e, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: kh.path, contents: Data())
        return (d, e, kh)
    }

    public func makePrimaryHost(
        id: UUID = UUID(),
        label: String = "Ephemeral-Primary",
        authMethod: AuthMethod = .privateKey,
        keyId: UUID? = nil,
        passwordSecretId: String? = nil,
        jumpHostId: UUID? = nil,
        startupSnippet: String? = nil,
        themeId: String? = nil,
        keepAliveSeconds: Int = 30
    ) -> TermFlowCore.Host {
        TermFlowCore.Host(
            id: id,
            label: label,
            hostname: sshdEnv.host,
            port: sshdEnv.port,
            username: sshdEnv.user,
            authMethod: authMethod,
            keyId: keyId,
            passwordSecretId: passwordSecretId,
            jumpHostId: jumpHostId,
            startupSnippet: startupSnippet,
            themeId: themeId,
            keepAliveSeconds: keepAliveSeconds
        )
    }

    public func makePrimaryResolvedConfig(
        host: TermFlowCore.Host? = nil,
        knownHostsPath: String? = nil,
        passphrase: String? = nil,
        privateKeyPath: String? = nil,
        extraOptions: [String: String] = [:]
    ) -> SSHResolvedConfig {
        var opts = extraOptions
        opts["UserKnownHostsFile"] = knownHostsPath ?? knownHostsURL.path
        if opts["StrictHostKeyChecking"] == nil {
            opts["StrictHostKeyChecking"] = "accept-new"
        }
        return SSHResolvedConfig(
            host: host ?? makePrimaryHost(),
            privateKeyPath: privateKeyPath ?? sshdEnv.client_key_path,
            passphrase: passphrase,
            extraSSHOptions: opts
        )
    }

    public func makeBastionHost(id: UUID = UUID(), label: String = "Ephemeral-Bastion") throws -> TermFlowCore.Host {
        guard let bastionEnv else {
            throw E2EFailure("Bastion sshd env.json is required but was not provided")
        }
        return Host(
            id: id,
            label: label,
            hostname: bastionEnv.host,
            port: bastionEnv.port,
            username: bastionEnv.user,
            authMethod: .privateKey
        )
    }

    public func makeBastionResolvedJump() throws -> SSHJumpConfig {
        guard let bastionEnv else {
            throw E2EFailure("Bastion sshd env.json is required but was not provided")
        }
        let bHost = try makeBastionHost()
        return SSHJumpConfig(host: bHost, privateKeyPath: bastionEnv.client_key_path)
    }
}

public func runTestCase(
    _ id: String,
    group: String,
    features: [String],
    body: () async throws -> String?
) async -> TestCaseResult {
    let start = CFAbsoluteTimeGetCurrent()
    do {
        let detail = try await body() ?? "ok"
        let ms = (CFAbsoluteTimeGetCurrent() - start) * 1000.0
        let paddedId = id.padding(toLength: 10, withPad: " ", startingAt: 0)
        print("  [PASS] \(paddedId) (\(String(format: "%.1f", ms)) ms) — \(detail)")
        return TestCaseResult(id: id, group: group, features: features, passed: true, durationMs: ms, detail: detail)
    } catch {
        let ms = (CFAbsoluteTimeGetCurrent() - start) * 1000.0
        let msg = error.localizedDescription
        let paddedId = id.padding(toLength: 10, withPad: " ", startingAt: 0)
        print("  [FAIL] \(paddedId) (\(String(format: "%.1f", ms)) ms) — \(msg)")
        return TestCaseResult(id: id, group: group, features: features, passed: false, durationMs: ms, detail: msg)
    }
}

public func sha256Hex(of data: Data) -> String {
    SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
}

public func percentile(_ sortedValues: [Double], p: Double) -> Double {
    guard !sortedValues.isEmpty else { return 0 }
    let idx = min(sortedValues.count - 1, max(0, Int(ceil(p * Double(sortedValues.count))) - 1))
    return sortedValues[idx]
}

public func writeHarnessReport(_ report: HarnessReport, to path: URL) throws {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    let data = try encoder.encode(report)
    try FileManager.default.createDirectory(at: path.deletingLastPathComponent(), withIntermediateDirectories: true)
    try data.write(to: path, options: .atomic)
}

public final class LockedArray<Element: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [Element] = []

    public init() {}

    public func append(_ item: Element) {
        lock.lock()
        items.append(item)
        lock.unlock()
    }

    public var last: Element? {
        lock.lock()
        defer { lock.unlock() }
        return items.last
    }

    public var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return items.count
    }
}
