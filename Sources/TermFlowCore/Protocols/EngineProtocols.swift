import Foundation

public struct SSHJumpConfig: Sendable, Equatable {
    public var host: Host
    public var privateKeyPath: String?
    public var password: String?
    public var passphrase: String?

    public init(
        host: Host,
        privateKeyPath: String? = nil,
        password: String? = nil,
        passphrase: String? = nil
    ) {
        self.host = host
        self.privateKeyPath = privateKeyPath
        self.password = password
        self.passphrase = passphrase
    }
}

public struct SSHResolvedConfig: Equatable, Sendable {
    public var host: Host
    public var jumpHost: Host?
    public var jump: SSHJumpConfig?
    public var privateKeyPath: String?
    public var password: String?
    public var passphrase: String?
    public var extraSSHOptions: [String: String]

    public init(
        host: Host,
        jumpHost: Host? = nil,
        jump: SSHJumpConfig? = nil,
        privateKeyPath: String? = nil,
        password: String? = nil,
        passphrase: String? = nil,
        extraSSHOptions: [String: String] = [:]
    ) {
        self.host = host
        if let jump {
            self.jump = jump
            self.jumpHost = jump.host
        } else if let jumpHost {
            self.jumpHost = jumpHost
            self.jump = SSHJumpConfig(host: jumpHost)
        } else {
            self.jumpHost = nil
            self.jump = nil
        }
        self.privateKeyPath = privateKeyPath
        self.password = password
        self.passphrase = passphrase
        self.extraSSHOptions = extraSSHOptions
    }

    public var endpointIdentity: SFTPEndpointIdentity {
        SFTPEndpointIdentity(config: self)
    }
}

public struct SFTPEndpointIdentity: Equatable, Hashable, Sendable {
    public var hostId: UUID
    public var hostname: String
    public var port: Int?
    public var username: String
    public var authMethod: AuthMethod
    public var privateKeyPath: String
    public var compression: Bool
    public var keepAliveSeconds: Int

    public var jumpHostId: UUID?
    public var jumpHostname: String
    public var jumpPort: Int?
    public var jumpUsername: String
    public var jumpAuthMethod: AuthMethod?
    public var jumpPrivateKeyPath: String
    public var jumpCompression: Bool?

    public var extraSSHOptions: [String: String]

    public init(config: SSHResolvedConfig) {
        self.hostId = config.host.id
        self.hostname = config.host.hostname.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        self.port = config.host.port > 0 ? config.host.port : nil
        self.username = config.host.username.trimmingCharacters(in: .whitespacesAndNewlines)
        self.authMethod = config.host.authMethod
        if let rawKey = config.privateKeyPath?.trimmingCharacters(in: .whitespacesAndNewlines), !rawKey.isEmpty {
            self.privateKeyPath = (rawKey as NSString).expandingTildeInPath
        } else {
            self.privateKeyPath = ""
        }
        self.compression = config.host.compression
        self.keepAliveSeconds = config.host.keepAliveSeconds

        let effectiveJump = config.jump ?? config.jumpHost.map { SSHJumpConfig(host: $0) }
        if let jump = effectiveJump {
            let normalizedJumpHost = jump.host.hostname.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if !normalizedJumpHost.isEmpty {
                self.jumpHostId = jump.host.id
                self.jumpHostname = normalizedJumpHost
                self.jumpPort = jump.host.port > 0 ? jump.host.port : nil
                self.jumpUsername = jump.host.username.trimmingCharacters(in: .whitespacesAndNewlines)
                self.jumpAuthMethod = jump.host.authMethod
                if let rawJumpKey = jump.privateKeyPath?.trimmingCharacters(in: .whitespacesAndNewlines), !rawJumpKey.isEmpty {
                    self.jumpPrivateKeyPath = (rawJumpKey as NSString).expandingTildeInPath
                } else {
                    self.jumpPrivateKeyPath = ""
                }
                self.jumpCompression = jump.host.compression
            } else {
                self.jumpHostId = nil
                self.jumpHostname = ""
                self.jumpPort = nil
                self.jumpUsername = ""
                self.jumpAuthMethod = nil
                self.jumpPrivateKeyPath = ""
                self.jumpCompression = nil
            }
        } else {
            self.jumpHostId = nil
            self.jumpHostname = ""
            self.jumpPort = nil
            self.jumpUsername = ""
            self.jumpAuthMethod = nil
            self.jumpPrivateKeyPath = ""
            self.jumpCompression = nil
        }

        self.extraSSHOptions = config.extraSSHOptions
    }
}

public struct TunnelBindingIdentity: Equatable, Hashable, Sendable {
    public var ruleId: UUID
    public var direction: PortForwardDirection
    public var bindAddress: String
    public var localPort: Int
    public var remoteHost: String
    public var remotePort: Int
    public var endpointIdentity: SFTPEndpointIdentity
    public var password: String?
    public var passphrase: String?
    public var jumpPassword: String?
    public var jumpPassphrase: String?

    public init(rule: PortForwardRule, config: SSHResolvedConfig) {
        self.ruleId = rule.id
        self.direction = rule.direction
        let trimmedBind = rule.bindAddress.trimmingCharacters(in: .whitespacesAndNewlines)
        self.bindAddress = trimmedBind.isEmpty ? "127.0.0.1" : trimmedBind
        self.localPort = rule.localPort
        if rule.direction == .dynamic {
            self.remoteHost = ""
            self.remotePort = 0
        } else {
            let trimmedRemote = rule.remoteHost.trimmingCharacters(in: .whitespacesAndNewlines)
            self.remoteHost = trimmedRemote.isEmpty ? "127.0.0.1" : trimmedRemote
            self.remotePort = rule.remotePort
        }
        self.endpointIdentity = config.endpointIdentity
        self.password = config.password
        self.passphrase = config.passphrase
        let effectiveJump = config.jump ?? config.jumpHost.map { SSHJumpConfig(host: $0) }
        self.jumpPassword = effectiveJump?.password
        self.jumpPassphrase = effectiveJump?.passphrase
    }
}

public struct SSHLaunchSpec: Sendable {
    public var executablePath: String
    public var arguments: [String]
    public var environment: [String: String]
    public var askPassCleanupPath: String?
    public var authSentinelPath: String?

    public init(
        executablePath: String,
        arguments: [String] = [],
        environment: [String: String] = [:],
        askPassCleanupPath: String? = nil,
        authSentinelPath: String? = nil
    ) {
        self.executablePath = executablePath
        self.arguments = arguments
        self.environment = environment
        self.askPassCleanupPath = askPassCleanupPath
        self.authSentinelPath = authSentinelPath
    }
}

public struct SFTPEntry: Identifiable, Hashable, Sendable {
    public var id: String { fullPath }
    public var name: String
    public var fullPath: String
    public var isDirectory: Bool
    public var isSymlink: Bool
    public var size: Int64
    public var permissions: String
    public var modifiedDate: Date?

    public init(
        name: String,
        fullPath: String,
        isDirectory: Bool,
        isSymlink: Bool = false,
        size: Int64 = 0,
        permissions: String = "",
        modifiedDate: Date? = nil
    ) {
        self.name = name
        self.fullPath = fullPath
        self.isDirectory = isDirectory
        self.isSymlink = isSymlink
        self.size = size
        self.permissions = permissions
        self.modifiedDate = modifiedDate
    }
}

public struct SFTPTransferProgress: Sendable {
    public var fileName: String
    public var bytesTransferred: Int64
    public var totalBytes: Int64
    public var fractionCompleted: Double

    public init(
        fileName: String,
        bytesTransferred: Int64,
        totalBytes: Int64,
        fractionCompleted: Double
    ) {
        self.fileName = fileName
        self.bytesTransferred = bytesTransferred
        self.totalBytes = totalBytes
        self.fractionCompleted = fractionCompleted
    }
}

public enum TunnelStatus: Equatable, Sendable {
    case stopped
    case starting
    case running(pid: Int32)
    case failed(String)
}

public protocol SFTPServiceProtocol: Sendable {
    func listDirectory(config: SSHResolvedConfig, remotePath: String) async throws -> [SFTPEntry]
    func upload(config: SSHResolvedConfig, localURL: URL, remotePath: String, progress: (@Sendable (SFTPTransferProgress) -> Void)?) async throws
    func download(config: SSHResolvedConfig, remotePath: String, localURL: URL, progress: (@Sendable (SFTPTransferProgress) -> Void)?) async throws
    func downloadDirectory(config: SSHResolvedConfig, remotePath: String, localURL: URL, progress: (@Sendable (SFTPTransferProgress) -> Void)?) async throws
    func makeDirectory(config: SSHResolvedConfig, remotePath: String) async throws
    func rename(config: SSHResolvedConfig, oldPath: String, newPath: String) async throws
    func remove(config: SSHResolvedConfig, remotePath: String, isDirectory: Bool) async throws
    func chmod(config: SSHResolvedConfig, remotePath: String, octalPermissions: String) async throws
    func readTextFile(config: SSHResolvedConfig, remotePath: String, maxBytes: Int) async throws -> String
    func writeTextFile(config: SSHResolvedConfig, remotePath: String, content: String) async throws
}

public extension SFTPServiceProtocol {
    func downloadDirectory(
        config: SSHResolvedConfig,
        remotePath: String,
        localURL: URL,
        progress: (@Sendable (SFTPTransferProgress) -> Void)?
    ) async throws {
        try await download(config: config, remotePath: remotePath, localURL: localURL, progress: progress)
    }
}

public protocol PortForwardServiceProtocol: Sendable {
    func start(rule: PortForwardRule, config: SSHResolvedConfig) async throws -> TunnelStatus
    func stop(ruleId: UUID) async
    func stopAll() async
    nonisolated func stopAllSynchronously()
    func status(for ruleId: UUID) async -> TunnelStatus
    func allStatuses() async -> [UUID: TunnelStatus]
    func setStatusChangeHandler(_ handler: (@Sendable (UUID, TunnelStatus) -> Void)?) async
}

public extension PortForwardServiceProtocol {
    nonisolated func stopAllSynchronously() {}
    func setStatusChangeHandler(_ handler: (@Sendable (UUID, TunnelStatus) -> Void)?) async {}
}

public protocol SSHLaunchBuilderProtocol: Sendable {
    func buildSSHLaunch(config: SSHResolvedConfig) throws -> SSHLaunchSpec
    func buildInteractiveSSHLaunch(config: SSHResolvedConfig, requiresAuthSentinel: Bool) throws -> SSHLaunchSpec
    func buildLocalShellLaunch(shellPath: String, workingDirectory: String?) -> SSHLaunchSpec
    func cleanup(_ spec: SSHLaunchSpec)
    func cleanupOrphanAskPassDirectories()
    func cleanupOwnedAskPassDirectories()
}

public extension SSHLaunchBuilderProtocol {
    func buildInteractiveSSHLaunch(config: SSHResolvedConfig, requiresAuthSentinel: Bool) throws -> SSHLaunchSpec {
        try buildSSHLaunch(config: config)
    }

    func cleanupOrphanAskPassDirectories() {}
    func cleanupOwnedAskPassDirectories() {}
}

public protocol SSHKeyGeneratorProtocol: Sendable {
    func generateKeyPair(label: String, type: String, destinationDirectory: URL, passphrase: String?) async throws -> SSHKeyEntry
    func inspectPublicKey(at privateKeyPath: String) async throws -> (publicKey: String, fingerprint: String, keyType: String)
}
