import CryptoKit
import Darwin
import Foundation
import TermFlowCore

public final class SSHLaunchBuilder: SSHLaunchBuilderProtocol, Sendable {
    private let ephemeralRootOverride: URL?

    public init(ephemeralRootDirectory: URL? = nil) {
        self.ephemeralRootOverride = ephemeralRootDirectory
    }

    public func buildSSHLaunch(config: SSHResolvedConfig) throws -> SSHLaunchSpec {
        try buildInteractiveSSHLaunch(config: config, requiresAuthSentinel: false)
    }

    public func buildInteractiveSSHLaunch(
        config: SSHResolvedConfig,
        requiresAuthSentinel: Bool
    ) throws -> SSHLaunchSpec {
        try buildSpec(
            executablePath: "/usr/bin/ssh",
            portFlag: "-p",
            config: config,
            enableMultiplexing: !requiresAuthSentinel,
            leadingArguments: [],
            trailingArguments: [],
            forceBatchModeIfNoAskPass: false,
            requiresAuthSentinel: requiresAuthSentinel
        )
    }

    public func buildLocalShellLaunch(shellPath: String, workingDirectory: String?) -> SSHLaunchSpec {
        let resolvedShell = shellPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? "/bin/zsh"
            : shellPath
        var env = baseEnvironment()
        env["TERM"] = "xterm-256color"
        env["COLORTERM"] = "truecolor"
        env["LANG"] = "en_US.UTF-8"
        if let workingDirectory, !workingDirectory.isEmpty {
            env["PWD"] = NSString(string: workingDirectory).expandingTildeInPath
        }
        return SSHLaunchSpec(
            executablePath: resolvedShell,
            arguments: ["-l"],
            environment: env,
            askPassCleanupPath: nil
        )
    }

    public func cleanup(_ spec: SSHLaunchSpec) {
        guard let cleanupPath = spec.askPassCleanupPath, !cleanupPath.isEmpty else { return }
        Self.securelyRemoveAskPassDirectory(at: cleanupPath)
    }

    private enum AskPassSecretKind {
        case password
        case passphrase(expandedKeyPath: String)
    }

    public func cleanupOrphanAskPassDirectories() {
        let fm = FileManager.default
        let currentUID = getuid()
        let currentPID = getpid()
        let rootURL = resolvedEphemeralRootURL()

        var rootStat = stat()
        guard Darwin.lstat(rootURL.path, &rootStat) == 0,
              (rootStat.st_mode & S_IFMT) == S_IFDIR,
              rootStat.st_uid == currentUID,
              (rootStat.st_mode & 0o777) == 0o700
        else {
            return
        }

        guard let entries = try? fm.contentsOfDirectory(
            at: rootURL,
            includingPropertiesForKeys: nil,
            options: []
        ) else {
            return
        }

        for entry in entries where entry.lastPathComponent.hasPrefix("ap-") {
            var st = stat()
            guard Darwin.lstat(entry.path, &st) == 0,
                  (st.st_mode & S_IFMT) == S_IFDIR,
                  st.st_uid == currentUID
            else {
                continue
            }

            guard let ownerPID = Self.extractOwnerPID(from: entry, expectedUID: currentUID),
                  ownerPID > 0,
                  ownerPID != currentPID
            else {
                continue
            }

            if Darwin.kill(ownerPID, 0) == -1 && errno == ESRCH {
                Self.securelyRemoveAskPassDirectory(at: entry.path)
            }
        }
    }

    public func cleanupOwnedAskPassDirectories() {
        let fm = FileManager.default
        let currentUID = getuid()
        let currentPID = getpid()
        let rootURL = resolvedEphemeralRootURL()

        var rootStat = stat()
        guard Darwin.lstat(rootURL.path, &rootStat) == 0,
              (rootStat.st_mode & S_IFMT) == S_IFDIR,
              rootStat.st_uid == currentUID,
              (rootStat.st_mode & 0o777) == 0o700
        else {
            return
        }

        guard let entries = try? fm.contentsOfDirectory(
            at: rootURL,
            includingPropertiesForKeys: nil,
            options: []
        ) else {
            return
        }

        for entry in entries where entry.lastPathComponent.hasPrefix("ap-") {
            var st = stat()
            guard Darwin.lstat(entry.path, &st) == 0,
                  (st.st_mode & S_IFMT) == S_IFDIR,
                  st.st_uid == currentUID
            else {
                continue
            }

            if Self.extractOwnerPID(from: entry, expectedUID: currentUID) == currentPID {
                Self.securelyRemoveAskPassDirectory(at: entry.path)
            }
        }
    }

    public static func scrubAskPassSecretsPreservingDirectory(at cleanupPath: String) {
        guard !cleanupPath.isEmpty else { return }
        let fm = FileManager.default
        let dirURL = URL(fileURLWithPath: cleanupPath)
        var dirStat = stat()
        guard Darwin.lstat(dirURL.path, &dirStat) == 0,
              (dirStat.st_mode & S_IFMT) == S_IFDIR,
              let entries = try? fm.contentsOfDirectory(at: dirURL, includingPropertiesForKeys: nil, options: [])
        else {
            return
        }
        let preservedNames: Set<String> = ["auth-ok", ".owner-pid"]
        for entry in entries where !preservedNames.contains(entry.lastPathComponent) {
            var st = stat()
            guard Darwin.lstat(entry.path, &st) == 0 else { continue }
            if (st.st_mode & S_IFMT) == S_IFREG {
                if let handle = try? FileHandle(forWritingTo: entry) {
                    let size = Int(max(st.st_size, 1))
                    try? handle.seek(toOffset: 0)
                    try? handle.write(contentsOf: Data(repeating: 0, count: size))
                    try? handle.synchronize()
                    try? handle.close()
                }
            }
            try? fm.removeItem(at: entry)
        }
    }

    static func securelyRemoveAskPassDirectory(at cleanupPath: String) {
        guard !cleanupPath.isEmpty else { return }
        let fm = FileManager.default
        let dirURL = URL(fileURLWithPath: cleanupPath)
        var dirStat = stat()
        guard Darwin.lstat(dirURL.path, &dirStat) == 0 else { return }
        if (dirStat.st_mode & S_IFMT) == S_IFDIR,
           let entries = try? fm.contentsOfDirectory(at: dirURL, includingPropertiesForKeys: nil, options: []) {
            for entry in entries {
                var st = stat()
                guard Darwin.lstat(entry.path, &st) == 0,
                      (st.st_mode & S_IFMT) == S_IFREG
                else {
                    continue
                }
                if let handle = try? FileHandle(forWritingTo: entry) {
                    let size = Int(max(st.st_size, 1))
                    try? handle.seek(toOffset: 0)
                    try? handle.write(contentsOf: Data(repeating: 0, count: size))
                    try? handle.synchronize()
                    try? handle.close()
                }
            }
        }
        try? fm.removeItem(at: dirURL)
    }

    // MARK: - Internal Builders for SFTP & Port Forwarding

    func buildSFTPLaunch(config: SSHResolvedConfig, batchFilePath: String = "-") throws -> SSHLaunchSpec {
        var spec = try buildSpec(
            executablePath: "/usr/bin/sftp",
            portFlag: "-P",
            config: config,
            enableMultiplexing: true,
            leadingArguments: ["-b", batchFilePath],
            trailingArguments: [],
            forceBatchModeIfNoAskPass: true
        )
        spec.environment.removeValue(forKey: "LC_ALL")
        spec.environment["LANG"] = "en_US.UTF-8"
        spec.environment["LC_CTYPE"] = "en_US.UTF-8"
        spec.environment["LC_TIME"] = "C"
        return spec
    }

    func buildTunnelLaunch(rule: PortForwardRule, config: SSHResolvedConfig) throws -> SSHLaunchSpec {
        let rawBind = rule.bindAddress.trimmingCharacters(in: .whitespacesAndNewlines)
        let bind = rawBind.isEmpty
            ? "127.0.0.1"
            : try validateTunnelAddress(rawBind, fieldName: "bindAddress", allowWildcard: true)

        let rawRemoteHost = rule.remoteHost.trimmingCharacters(in: .whitespacesAndNewlines)
        let remoteHost = rawRemoteHost.isEmpty
            ? "127.0.0.1"
            : try validateTunnelAddress(rawRemoteHost, fieldName: "remoteHost", allowWildcard: false)

        let formattedBind = formatTunnelHost(bind)
        let formattedRemoteHost = formatTunnelHost(remoteHost)

        let validPortRange = 1...65535
        let forwardArgs: [String]
        switch rule.direction {
        case .local:
            guard validPortRange.contains(rule.localPort), validPortRange.contains(rule.remotePort) else {
                throw TermFlowEngineError.invalidConfiguration("Local forward requires localPort and remotePort in 1...65535")
            }
            forwardArgs = ["-L", "\(formattedBind):\(rule.localPort):\(formattedRemoteHost):\(rule.remotePort)"]
        case .remote:
            guard validPortRange.contains(rule.localPort), validPortRange.contains(rule.remotePort) else {
                throw TermFlowEngineError.invalidConfiguration("Remote forward requires remotePort and localPort in 1...65535")
            }
            forwardArgs = ["-R", "\(formattedBind):\(rule.remotePort):\(formattedRemoteHost):\(rule.localPort)"]
        case .dynamic:
            guard validPortRange.contains(rule.localPort) else {
                throw TermFlowEngineError.invalidConfiguration("Dynamic SOCKS5 forward requires localPort in 1...65535")
            }
            forwardArgs = ["-D", "\(formattedBind):\(rule.localPort)"]
        }

        var leading = ["-N", "-v", "-o", "ExitOnForwardFailure=yes"]
        leading.append(contentsOf: forwardArgs)

        return try buildSpec(
            executablePath: "/usr/bin/ssh",
            portFlag: "-p",
            config: config,
            enableMultiplexing: false,
            forbidMultiplexing: true,
            ignoredExtraOptionKeys: ["controlmaster", "controlpath", "controlpersist", "loglevel"],
            leadingArguments: leading,
            trailingArguments: [],
            forceBatchModeIfNoAskPass: true
        )
    }

    // MARK: - Core Spec Builder

    private func buildSpec(
        executablePath: String,
        portFlag: String,
        config: SSHResolvedConfig,
        enableMultiplexing: Bool,
        forbidMultiplexing: Bool = false,
        ignoredExtraOptionKeys: Set<String> = [],
        leadingArguments: [String],
        trailingArguments: [String],
        forceBatchModeIfNoAskPass: Bool = false,
        requiresAuthSentinel: Bool = false
    ) throws -> SSHLaunchSpec {
        // 1. Validate ALL parameters and extra SSH options BEFORE creating any ephemeral files.
        let hostname = try validateToken(config.host.hostname, fieldName: "hostname", allowEmpty: false)
        let username = try validateToken(config.host.username, fieldName: "username", allowEmpty: true)
        if config.host.port > 65535 {
            throw TermFlowEngineError.invalidConfiguration("Host port \(config.host.port) exceeds 65535")
        }

        let expandedKeyPath: String?
        if let keyPath = config.privateKeyPath?.trimmingCharacters(in: .whitespacesAndNewlines), !keyPath.isEmpty {
            try validateNoControlChars(keyPath, fieldName: "privateKeyPath")
            expandedKeyPath = NSString(string: keyPath).expandingTildeInPath
        } else {
            expandedKeyPath = nil
        }

        let effectiveJump = config.jump ?? config.jumpHost.map { SSHJumpConfig(host: $0) }
        var validatedJump: (
            config: SSHJumpConfig,
            hostname: String,
            username: String,
            port: Int?,
            expandedKeyPath: String?,
            secret: (value: String, kind: AskPassSecretKind)?
        )?

        if let jump = effectiveJump {
            let jumpHostName = try validateToken(jump.host.hostname, fieldName: "jumpHost.hostname", allowEmpty: true)
            if !jumpHostName.isEmpty {
                let jumpUser = try validateToken(jump.host.username, fieldName: "jumpHost.username", allowEmpty: true)
                if jump.host.port > 65535 {
                    throw TermFlowEngineError.invalidConfiguration("Jump host port \(jump.host.port) exceeds 65535")
                }
                let jumpPort: Int? = jump.host.port > 0 ? jump.host.port : nil
                let expandedJumpKeyPath: String?
                if let rawJumpKey = jump.privateKeyPath?.trimmingCharacters(in: .whitespacesAndNewlines), !rawJumpKey.isEmpty {
                    try validateNoControlChars(rawJumpKey, fieldName: "jump.privateKeyPath")
                    expandedJumpKeyPath = NSString(string: rawJumpKey).expandingTildeInPath
                } else {
                    expandedJumpKeyPath = nil
                }

                let jumpSecret: (value: String, kind: AskPassSecretKind)?
                if jump.host.authMethod == .password, let jumpPassword = jump.password, !jumpPassword.isEmpty {
                    jumpSecret = (jumpPassword, .password)
                } else if let expandedJumpKeyPath, let jumpPassphrase = jump.passphrase, !jumpPassphrase.isEmpty {
                    jumpSecret = (jumpPassphrase, .passphrase(expandedKeyPath: expandedJumpKeyPath))
                } else {
                    jumpSecret = nil
                }

                validatedJump = (
                    config: jump,
                    hostname: jumpHostName,
                    username: jumpUser,
                    port: jumpPort,
                    expandedKeyPath: expandedJumpKeyPath,
                    secret: jumpSecret
                )
            }
        }

        var validatedExtraOptions: [(key: String, value: String)] = []
        validatedExtraOptions.reserveCapacity(config.extraSSHOptions.count)
        for key in config.extraSSHOptions.keys.sorted() {
            guard let value = config.extraSSHOptions[key] else { continue }
            try validateExtraSSHOption(key: key, value: value)
            if ignoredExtraOptionKeys.contains(key.lowercased()) {
                continue
            }
            validatedExtraOptions.append((key: key, value: value))
        }

        let extraKeysLower = Set(validatedExtraOptions.map { $0.key.lowercased() })
        let extraOptionsLowerMap: [String: String] = Dictionary(
            validatedExtraOptions.map { ($0.key.lowercased(), $0.value) },
            uniquingKeysWith: { _, latest in latest }
        )

        // 2. Resolve target secret (NEVER passed in CLI arguments).
        // Passphrase secrets are only armed when a concrete privateKeyPath is configured.
        let targetSecret: (value: String, kind: AskPassSecretKind)?
        if config.host.authMethod == .password, let password = config.password, !password.isEmpty {
            targetSecret = (password, .password)
        } else if let expandedKeyPath, let passphrase = config.passphrase, !passphrase.isEmpty {
            targetSecret = (passphrase, .passphrase(expandedKeyPath: expandedKeyPath))
        } else {
            targetSecret = nil
        }

        let needsJumpIsolation: Bool
        if let jump = validatedJump {
            needsJumpIsolation = (jump.expandedKeyPath != nil) || (jump.secret != nil) || (targetSecret != nil)
        } else {
            needsJumpIsolation = false
        }

        // 3. Create ephemeral directory when target secret, jump isolation, or auth sentinel requires it.
        var askPassDirURL: URL?
        var committed = false
        defer {
            if !committed, let dir = askPassDirURL {
                Self.securelyRemoveAskPassDirectory(at: dir.path)
            }
        }

        if targetSecret != nil || needsJumpIsolation || requiresAuthSentinel {
            askPassDirURL = try createEphemeralAskPassDirectory()
        }

        // 4. Build CLI arguments. Place BatchMode BEFORE leadingArguments (e.g. sftp -b) so first-match-wins succeeds.
        var args: [String] = []
        if forceBatchModeIfNoAskPass && !extraKeysLower.contains("batchmode") {
            if targetSecret != nil {
                args.append(contentsOf: ["-o", "BatchMode=no"])
            } else {
                args.append(contentsOf: ["-o", "BatchMode=yes"])
            }
        }
        args.append(contentsOf: leadingArguments)

        if config.host.port > 0 {
            args.append(contentsOf: [portFlag, String(config.host.port)])
        }

        if config.host.compression {
            args.append("-C")
        }

        if let expandedKeyPath {
            args.append(contentsOf: ["-i", expandedKeyPath])
            if config.host.authMethod == .privateKey && !extraKeysLower.contains("identitiesonly") {
                args.append(contentsOf: ["-o", "IdentitiesOnly=yes"])
            }
        }

        // Prevent non-interactive privateKey sessions (SFTP/Tunnels) from falling back to password/kbd-interactive.
        if forceBatchModeIfNoAskPass && config.host.authMethod == .privateKey {
            if !extraKeysLower.contains("passwordauthentication") {
                args.append(contentsOf: ["-o", "PasswordAuthentication=no"])
            }
            if !extraKeysLower.contains("kbdinteractiveauthentication") {
                args.append(contentsOf: ["-o", "KbdInteractiveAuthentication=no"])
            }
        }

        if let jump = validatedJump {
            if needsJumpIsolation {
                guard let dirURL = askPassDirURL else {
                    throw TermFlowEngineError.invalidConfiguration("Failed to prepare ephemeral jump isolation directory")
                }
                let proxyScriptPath = try createIsolatedJumpProxyScript(
                    in: dirURL,
                    jump: jump.config,
                    jumpHostName: jump.hostname,
                    jumpUser: jump.username,
                    jumpPort: jump.port,
                    expandedJumpKeyPath: jump.expandedKeyPath,
                    jumpSecret: jump.secret,
                    forceBatchModeIfNoAskPass: forceBatchModeIfNoAskPass,
                    extraOptionsLowerMap: extraOptionsLowerMap
                )
                if !extraKeysLower.contains("proxycommand") {
                    args.append(contentsOf: ["-o", "ProxyCommand=\(Self.shellSingleQuoted(proxyScriptPath)) %h %p"])
                }
            } else {
                let formattedJumpHost: String
                if jump.hostname.contains(":") && !(jump.hostname.hasPrefix("[") && jump.hostname.hasSuffix("]")) {
                    formattedJumpHost = "[\(jump.hostname)]"
                } else {
                    formattedJumpHost = jump.hostname
                }
                let jumpHostPort = jump.port.map { "\(formattedJumpHost):\($0)" } ?? formattedJumpHost
                let jumpSpec = jump.username.isEmpty
                    ? jumpHostPort
                    : "\(jump.username)@\(jumpHostPort)"
                args.append(contentsOf: ["-J", jumpSpec])
            }
        }

        if config.host.keepAliveSeconds > 0 {
            if !extraKeysLower.contains("serveraliveinterval") {
                args.append(contentsOf: ["-o", "ServerAliveInterval=\(config.host.keepAliveSeconds)"])
            }
            if !extraKeysLower.contains("serveralivecountmax") {
                args.append(contentsOf: ["-o", "ServerAliveCountMax=3"])
            }
        }

        if !extraKeysLower.contains("stricthostkeychecking") {
            args.append(contentsOf: ["-o", "StrictHostKeyChecking=accept-new"])
        }

        // ControlMaster / ControlPersist multiplexing using a short temp socket path (< 104 bytes)
        if enableMultiplexing && !requiresAuthSentinel && !forbidMultiplexing {
            let controlMasterValue = extraOptionsLowerMap["controlmaster"]?.lowercased()
            if controlMasterValue != "no" {
                if !extraKeysLower.contains("controlmaster") {
                    args.append(contentsOf: ["-o", "ControlMaster=auto"])
                }
                if !extraKeysLower.contains("controlpersist") {
                    args.append(contentsOf: ["-o", "ControlPersist=60"])
                }
                if !extraKeysLower.contains("controlpath") {
                    let socketPath = makeSafeControlPath(
                        host: config.host,
                        resolvedHostname: hostname,
                        expandedKeyPath: expandedKeyPath,
                        jump: validatedJump?.config,
                        expandedJumpKeyPath: validatedJump?.expandedKeyPath
                    )
                    args.append(contentsOf: ["-o", "ControlPath=\(socketPath)"])
                }
            }
        } else {
            if requiresAuthSentinel || forbidMultiplexing || !extraKeysLower.contains("controlmaster") {
                args.append(contentsOf: ["-o", "ControlMaster=no"])
            }
            if requiresAuthSentinel || forbidMultiplexing || !extraKeysLower.contains("controlpath") {
                args.append(contentsOf: ["-o", "ControlPath=none"])
            }
        }

        var authSentinelPath: String?
        if requiresAuthSentinel {
            guard let dirURL = askPassDirURL else {
                throw TermFlowEngineError.invalidConfiguration("Failed to prepare ephemeral auth sentinel directory")
            }
            let sentinelPath = dirURL.appendingPathComponent("auth-ok").path
            args.append(contentsOf: ["-o", "PermitLocalCommand=yes"])
            args.append(contentsOf: ["-o", "LocalCommand=/usr/bin/touch \(Self.shellSingleQuoted(sentinelPath))"])
            authSentinelPath = sentinelPath
        }

        var env = baseEnvironment()
        env["TERM"] = "xterm-256color"
        env["COLORTERM"] = "truecolor"
        env["LANG"] = "en_US.UTF-8"

        if let targetSecret {
            guard let dirURL = askPassDirURL else {
                throw TermFlowEngineError.invalidConfiguration("Failed to prepare ephemeral askpass directory")
            }
            if case .password = targetSecret.kind {
                if !extraKeysLower.contains("pubkeyauthentication") {
                    args.append(contentsOf: ["-o", "PubkeyAuthentication=no"])
                }
                if !extraKeysLower.contains("preferredauthentications") {
                    args.append(contentsOf: ["-o", "PreferredAuthentications=password,keyboard-interactive"])
                }
            }
            let askPassScriptPath = try writeAskPassPair(
                in: dirURL,
                hopPrefix: "target",
                secretFileName: "secret",
                scriptFileName: "askpass.sh",
                secret: targetSecret.value,
                kind: targetSecret.kind
            )
            env["SSH_ASKPASS"] = askPassScriptPath
            env["SSH_ASKPASS_REQUIRE"] = "force"
            env["DISPLAY"] = ":0"
        } else {
            env.removeValue(forKey: "SSH_ASKPASS")
            if forceBatchModeIfNoAskPass || needsJumpIsolation {
                env["SSH_ASKPASS_REQUIRE"] = "never"
            } else {
                env.removeValue(forKey: "SSH_ASKPASS_REQUIRE")
            }
        }

        for option in validatedExtraOptions {
            args.append(contentsOf: ["-o", "\(option.key)=\(option.value)"])
        }

        let target = username.isEmpty ? hostname : "\(username)@\(hostname)"
        args.append("--")
        args.append(target)
        args.append(contentsOf: trailingArguments)

        committed = true
        return SSHLaunchSpec(
            executablePath: executablePath,
            arguments: args,
            environment: env,
            askPassCleanupPath: askPassDirURL?.path,
            authSentinelPath: authSentinelPath
        )
    }

    private func validateTunnelAddress(_ value: String, fieldName: String, allowWildcard: Bool) throws -> String {
        if allowWildcard && value == "*" {
            return "*"
        }
        if value.hasPrefix("-") {
            throw TermFlowEngineError.invalidConfiguration("\(fieldName) cannot start with '-'")
        }
        for scalar in value.unicodeScalars {
            if scalar.value < 0x20 || scalar.value == 0x7f {
                throw TermFlowEngineError.invalidConfiguration("\(fieldName) contains invalid control characters")
            }
            if CharacterSet.whitespacesAndNewlines.contains(scalar) {
                throw TermFlowEngineError.invalidConfiguration("\(fieldName) cannot contain whitespace")
            }
        }
        if value.contains("/") {
            throw TermFlowEngineError.invalidConfiguration("\(fieldName) contains invalid path character '/'")
        }
        return value
    }

    private func formatTunnelHost(_ host: String) -> String {
        if host.contains(":") && !(host.hasPrefix("[") && host.hasSuffix("]")) {
            return "[\(host)]"
        }
        return host
    }

    private func validateToken(_ raw: String, fieldName: String, allowEmpty: Bool) throws -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            if allowEmpty { return "" }
            throw TermFlowEngineError.invalidConfiguration("\(fieldName) cannot be empty")
        }
        if trimmed.hasPrefix("-") {
            throw TermFlowEngineError.invalidConfiguration("\(fieldName) cannot start with '-'")
        }
        for scalar in raw.unicodeScalars {
            if scalar.value < 0x20 || scalar.value == 0x7f {
                throw TermFlowEngineError.invalidConfiguration("\(fieldName) contains invalid control characters")
            }
            if CharacterSet.whitespacesAndNewlines.contains(scalar) {
                throw TermFlowEngineError.invalidConfiguration("\(fieldName) cannot contain whitespace")
            }
        }
        return trimmed
    }

    private func validateNoControlChars(_ value: String, fieldName: String) throws {
        for scalar in value.unicodeScalars {
            if scalar.value < 0x20 || scalar.value == 0x7f {
                throw TermFlowEngineError.invalidConfiguration("\(fieldName) contains invalid control characters")
            }
        }
    }

    private func validateExtraSSHOption(key: String, value: String) throws {
        guard !key.isEmpty,
              let first = key.unicodeScalars.first,
              CharacterSet.letters.contains(first),
              key.unicodeScalars.allSatisfy({ CharacterSet.alphanumerics.contains($0) })
        else {
            throw TermFlowEngineError.invalidConfiguration("Invalid SSH option key: \(key)")
        }
        let lowerKey = key.lowercased()
        if lowerKey == "localcommand" || lowerKey == "permitlocalcommand" {
            throw TermFlowEngineError.invalidConfiguration("SSH option '\(key)' is not allowed in extraSSHOptions")
        }
        if value.hasPrefix("-") && lowerKey == "proxycommand" {
            throw TermFlowEngineError.invalidConfiguration("Invalid SSH option value for \(key)")
        }
        try validateNoControlChars(value, fieldName: "extraSSHOptions[\(key)]")
    }

    private func baseEnvironment() -> [String: String] {
        var env = ProcessInfo.processInfo.environment
        if env["PATH"] == nil {
            env["PATH"] = "/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
        }
        return env
    }

    private func makeSafeControlPath(
        host: TermFlowCore.Host,
        resolvedHostname: String,
        expandedKeyPath: String?,
        jump: SSHJumpConfig?,
        expandedJumpKeyPath: String?
    ) -> String {
        var components: [String] = [
            "target",
            host.id.uuidString,
            host.username,
            resolvedHostname.lowercased(),
            host.port > 0 ? String(host.port) : "inherit",
            host.authMethod.rawValue,
            expandedKeyPath ?? ""
        ]
        if let jump {
            components.append(contentsOf: [
                "jump",
                jump.host.id.uuidString,
                jump.host.username,
                jump.host.hostname.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
                jump.host.port > 0 ? String(jump.host.port) : "inherit",
                jump.host.authMethod.rawValue,
                expandedJumpKeyPath ?? ""
            ])
        } else {
            components.append("no-jump")
        }
        let keyMaterial = components.joined(separator: "\u{1F}")
        let digest = SHA256.hash(data: Data(keyMaterial.utf8))
        let shortHash = digest.prefix(8).map { String(format: "%02x", $0) }.joined()

        let tempBase = NSTemporaryDirectory()
        let preferredDir = URL(fileURLWithPath: tempBase, isDirectory: true)
            .appendingPathComponent("tf", isDirectory: true)
        let preferredSocket = preferredDir.appendingPathComponent("s-\(shortHash)").path

        // Unix domain sockets on macOS have a 104-byte sun_path limit.
        let socketDir: URL
        let socketPath: String
        if preferredSocket.utf8.count <= 88 {
            socketDir = preferredDir
            socketPath = preferredSocket
        } else {
            let fallbackDir = URL(fileURLWithPath: "/tmp/tf-\(getuid())", isDirectory: true)
            socketDir = fallbackDir
            socketPath = fallbackDir.appendingPathComponent("s-\(shortHash)").path
        }

        let currentUID = getuid()
        var dirStat = stat()
        if Darwin.lstat(socketDir.path, &dirStat) != 0 && errno == ENOENT {
            try? FileManager.default.createDirectory(
                at: socketDir,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
        }
        guard Darwin.lstat(socketDir.path, &dirStat) == 0,
              (dirStat.st_mode & S_IFMT) == S_IFDIR,
              dirStat.st_uid == currentUID
        else {
            return "none"
        }
        if (dirStat.st_mode & 0o777) != 0o700 {
            _ = Darwin.chmod(socketDir.path, 0o700)
            guard Darwin.lstat(socketDir.path, &dirStat) == 0,
                  (dirStat.st_mode & S_IFMT) == S_IFDIR,
                  dirStat.st_uid == currentUID,
                  (dirStat.st_mode & 0o777) == 0o700
            else {
                return "none"
            }
        }
        return socketPath
    }

    private func resolvedEphemeralRootURL() -> URL {
        if let override = ephemeralRootOverride {
            return override
        }
        if let envRoot = ProcessInfo.processInfo.environment["TERMFLOW_EPHEMERAL_ROOT"]?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !envRoot.isEmpty {
            return URL(fileURLWithPath: (envRoot as NSString).expandingTildeInPath, isDirectory: true)
        }
        return URL(fileURLWithPath: "/tmp/com.termflow.ephemeral-\(getuid())", isDirectory: true)
    }

    private func ensureSafeEphemeralRootDirectory() throws -> URL {
        let rootURL = resolvedEphemeralRootURL()
        let rootPath = rootURL.path
        let uid = getuid()

        var st = stat()
        if Darwin.lstat(rootPath, &st) != 0 {
            guard errno == ENOENT else {
                let err = errno
                throw TermFlowEngineError.invalidConfiguration(
                    "Failed to inspect ephemeral root directory: \(String(cString: strerror(err)))"
                )
            }
            let parentURL = rootURL.deletingLastPathComponent()
            if parentURL.path != "/tmp" && !FileManager.default.fileExists(atPath: parentURL.path) {
                try FileManager.default.createDirectory(
                    at: parentURL,
                    withIntermediateDirectories: true
                )
            }
            if Darwin.mkdir(rootPath, 0o700) != 0 && errno != EEXIST {
                let err = errno
                throw TermFlowEngineError.invalidConfiguration(
                    "Failed to create ephemeral root directory: \(String(cString: strerror(err)))"
                )
            }
        }

        guard Darwin.lstat(rootPath, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFDIR,
              st.st_uid == uid
        else {
            throw TermFlowEngineError.invalidConfiguration(
                "Ephemeral root directory failed ownership or non-symlink verification"
            )
        }

        if (st.st_mode & 0o777) != 0o700 {
            _ = Darwin.chmod(rootPath, 0o700)
            guard Darwin.lstat(rootPath, &st) == 0,
                  (st.st_mode & S_IFMT) == S_IFDIR,
                  st.st_uid == uid,
                  (st.st_mode & 0o777) == 0o700
            else {
                throw TermFlowEngineError.invalidConfiguration(
                    "Ephemeral root directory failed 0700 permission verification"
                )
            }
        }

        return rootURL
    }

    private static func extractOwnerPID(from dirURL: URL, expectedUID: uid_t) -> pid_t? {
        let pidFileURL = dirURL.appendingPathComponent(".owner-pid")
        var st = stat()
        if Darwin.lstat(pidFileURL.path, &st) == 0,
           (st.st_mode & S_IFMT) == S_IFREG,
           st.st_uid == expectedUID,
           let content = try? String(contentsOf: pidFileURL, encoding: .utf8),
           let parsed = Int32(content.trimmingCharacters(in: .whitespacesAndNewlines)),
           parsed > 0 {
            return pid_t(parsed)
        }

        // Fallback: parse `ap-<pid>-<uuid>`
        let name = dirURL.lastPathComponent
        guard name.hasPrefix("ap-") else { return nil }
        let parts = name.split(separator: "-", maxSplits: 2, omittingEmptySubsequences: false)
        guard parts.count >= 2, let parsed = Int32(parts[1]), parsed > 0 else { return nil }
        return pid_t(parsed)
    }

    private func createEphemeralAskPassDirectory() throws -> URL {
        let rootURL = try ensureSafeEphemeralRootDirectory()
        let uid = getuid()
        let pid = getpid()
        let dirURL = rootURL.appendingPathComponent("ap-\(pid)-\(UUID().uuidString.lowercased())", isDirectory: true)
        let dirPath = dirURL.path

        guard Darwin.mkdir(dirPath, 0o700) == 0 else {
            let err = errno
            throw TermFlowEngineError.invalidConfiguration(
                "Failed to create ephemeral askpass directory: \(String(cString: strerror(err)))"
            )
        }
        _ = Darwin.chmod(dirPath, 0o700)
        var st = stat()
        guard Darwin.lstat(dirPath, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFDIR,
              st.st_uid == uid,
              (st.st_mode & 0o777) == 0o700
        else {
            try? FileManager.default.removeItem(atPath: dirPath)
            throw TermFlowEngineError.invalidConfiguration("Ephemeral askpass directory failed 0700 permission verification")
        }

        let ownerPidURL = dirURL.appendingPathComponent(".owner-pid")
        do {
            try writeExclusiveFile(at: ownerPidURL, data: Data("\(pid)\n".utf8), mode: 0o600)
        } catch {
            try? FileManager.default.removeItem(atPath: dirPath)
            throw error
        }

        return dirURL
    }

    private func writeExclusiveFile(at url: URL, data: Data, mode: mode_t) throws {
        let fd = Darwin.open(url.path, O_WRONLY | O_CREAT | O_EXCL, mode)
        guard fd >= 0 else {
            let err = errno
            throw TermFlowEngineError.invalidConfiguration(
                "Failed to create ephemeral file \(url.lastPathComponent): \(String(cString: strerror(err)))"
            )
        }
        defer { _ = Darwin.close(fd) }
        _ = Darwin.fchmod(fd, mode)
        try data.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return }
            var offset = 0
            let total = rawBuf.count
            while offset < total {
                let written = Darwin.write(fd, base.advanced(by: offset), total - offset)
                if written < 0 {
                    if errno == EINTR { continue }
                    let err = errno
                    throw TermFlowEngineError.invalidConfiguration(
                        "Failed to write ephemeral file \(url.lastPathComponent): \(String(cString: strerror(err)))"
                    )
                }
                offset += written
            }
        }
    }

    private func writeAskPassPair(
        in dirURL: URL,
        hopPrefix: String,
        secretFileName: String,
        scriptFileName: String,
        secret: String,
        kind: AskPassSecretKind
    ) throws -> String {
        let secretURL = dirURL.appendingPathComponent(secretFileName)
        try writeExclusiveFile(at: secretURL, data: Data(secret.utf8), mode: 0o600)

        let lockPath = dirURL.appendingPathComponent("\(hopPrefix)-used.lock").path
        let quotedSecretPath = Self.shellSingleQuoted(secretURL.path)
        let quotedLockPath = Self.shellSingleQuoted(lockPath)
        let scriptContent: String

        switch kind {
        case .password:
            scriptContent = """
            #!/bin/sh
            export LC_ALL=C
            raw_prompt="${1:-}"
            nl='
            '
            cr=$(printf '\r')
            case "$raw_prompt" in
              *"$nl"*|*"$cr"*)
                exit 1
                ;;
            esac
            case "$raw_prompt" in
              \\(*)
                case "$raw_prompt" in
                  *') '*)
                    body="${raw_prompt#*') '}"
                    ;;
                  *)
                    exit 1
                    ;;
                esac
                trimmed=$(printf '%s' "$body" | /usr/bin/sed 's/[[:space:]]*$//' | /usr/bin/tr 'A-Z' 'a-z')
                case "$trimmed" in
                  *passphrase*|*'old password'*|*'new password'*|*retype*|*otp*|*one-time*|*verification*|*code*|*token*|*authenticity*|*yes/no*)
                    exit 1
                    ;;
                  'password:'|'password for '*:)
                    ;;
                  *)
                    exit 1
                    ;;
                esac
                ;;
              *)
                trimmed=$(printf '%s' "$raw_prompt" | /usr/bin/sed 's/[[:space:]]*$//' | /usr/bin/tr 'A-Z' 'a-z')
                case "$trimmed" in
                  'enter '*|'retype '*|*'old password'*|*'new password'*|*'one-time'*|*'verification code'*|*'otp '*|*passphrase*|*authenticity*|*yes/no*)
                    exit 1
                    ;;
                  'password:'|'password for '*:|*"'s password:")
                    ;;
                  *)
                    exit 1
                    ;;
                esac
                ;;
            esac
            /bin/mkdir \(quotedLockPath) 2>/dev/null || exit 1
            exec /bin/cat \(quotedSecretPath)
            """
        case .passphrase(let expandedKeyPath):
            var expectedBytes = Data("Enter passphrase for key '".utf8)
            expectedBytes.append(Data(expandedKeyPath.utf8).prefix(100))
            expectedBytes.append(Data("':".utf8))
            let expectedPromptURL = dirURL.appendingPathComponent("\(hopPrefix)-expected-prompt")
            try writeExclusiveFile(at: expectedPromptURL, data: expectedBytes, mode: 0o600)
            let quotedExpectedPath = Self.shellSingleQuoted(expectedPromptURL.path)
            scriptContent = """
            #!/bin/sh
            export LC_ALL=C
            raw_prompt="${1:-}"
            trimmed="${raw_prompt% }"
            printf '%s' "$trimmed" | /usr/bin/cmp -s - \(quotedExpectedPath) || exit 1
            /bin/mkdir \(quotedLockPath) 2>/dev/null || exit 1
            exec /bin/cat \(quotedSecretPath)
            """
        }

        let scriptURL = dirURL.appendingPathComponent(scriptFileName)
        try writeExclusiveFile(at: scriptURL, data: Data(scriptContent.utf8), mode: 0o700)
        return scriptURL.path
    }

    private func createIsolatedJumpProxyScript(
        in dirURL: URL,
        jump: SSHJumpConfig,
        jumpHostName: String,
        jumpUser: String,
        jumpPort: Int?,
        expandedJumpKeyPath: String?,
        jumpSecret: (value: String, kind: AskPassSecretKind)?,
        forceBatchModeIfNoAskPass: Bool,
        extraOptionsLowerMap: [String: String]
    ) throws -> String {
        var envLines: [String] = []
        var sshArgs: [String] = []

        if let jumpSecret {
            let jumpAskPassPath = try writeAskPassPair(
                in: dirURL,
                hopPrefix: "jump",
                secretFileName: "jump-secret",
                scriptFileName: "jump-askpass.sh",
                secret: jumpSecret.value,
                kind: jumpSecret.kind
            )
            envLines.append("export SSH_ASKPASS=\(Self.shellSingleQuoted(jumpAskPassPath))")
            envLines.append("export SSH_ASKPASS_REQUIRE=force")
            envLines.append("export DISPLAY=:0")
            sshArgs.append("-o BatchMode=no")
            if jump.host.authMethod == .password {
                sshArgs.append("-o PubkeyAuthentication=no")
                sshArgs.append("-o PreferredAuthentications=password,keyboard-interactive")
            }
        } else {
            envLines.append("unset SSH_ASKPASS")
            envLines.append("export SSH_ASKPASS_REQUIRE=never")
            if forceBatchModeIfNoAskPass {
                sshArgs.append("-o BatchMode=yes")
            }
        }

        if let expandedJumpKeyPath {
            sshArgs.append("-i \(Self.shellSingleQuoted(expandedJumpKeyPath))")
            sshArgs.append("-o IdentitiesOnly=yes")
        }

        if jump.host.authMethod == .privateKey {
            if extraOptionsLowerMap["passwordauthentication"] == nil {
                sshArgs.append("-o PasswordAuthentication=no")
            }
            if extraOptionsLowerMap["kbdinteractiveauthentication"] == nil {
                sshArgs.append("-o KbdInteractiveAuthentication=no")
            }
        }

        if let jumpPort {
            sshArgs.append("-p \(jumpPort)")
        }

        if jump.host.compression {
            sshArgs.append("-C")
        }

        if jump.host.keepAliveSeconds > 0 {
            sshArgs.append("-o ServerAliveInterval=\(jump.host.keepAliveSeconds)")
            sshArgs.append("-o ServerAliveCountMax=3")
        }

        if let identityAgent = extraOptionsLowerMap["identityagent"] {
            sshArgs.append("-o \(Self.shellSingleQuoted("IdentityAgent=\(identityAgent)"))")
        }
        if let connectTimeout = extraOptionsLowerMap["connecttimeout"] {
            sshArgs.append("-o \(Self.shellSingleQuoted("ConnectTimeout=\(connectTimeout)"))")
        }
        if let logLevel = extraOptionsLowerMap["loglevel"] {
            sshArgs.append("-o \(Self.shellSingleQuoted("LogLevel=\(logLevel)"))")
        }

        if let strictOpt = extraOptionsLowerMap["stricthostkeychecking"] {
            sshArgs.append("-o \(Self.shellSingleQuoted("StrictHostKeyChecking=\(strictOpt)"))")
        } else {
            sshArgs.append("-o StrictHostKeyChecking=accept-new")
        }

        if let knownHostsOpt = extraOptionsLowerMap["userknownhostsfile"] {
            sshArgs.append("-o \(Self.shellSingleQuoted("UserKnownHostsFile=\(knownHostsOpt)"))")
        }

        sshArgs.append("-o ControlMaster=no")
        sshArgs.append("-o ControlPath=none")

        let targetHost: String
        if jumpHostName.hasPrefix("[") && jumpHostName.hasSuffix("]") && jumpHostName.count > 2 {
            targetHost = String(jumpHostName.dropFirst().dropLast())
        } else {
            targetHost = jumpHostName
        }
        let jumpTarget = jumpUser.isEmpty ? targetHost : "\(jumpUser)@\(targetHost)"

        let scriptContent = """
        #!/bin/sh
        \(envLines.joined(separator: "\n"))
        host="$1"
        port="$2"
        case "$host" in
          \\[*\\])
            dest="$host:$port"
            ;;
          *:*)
            dest="[$host]:$port"
            ;;
          *)
            dest="$host:$port"
            ;;
        esac
        exec /usr/bin/ssh \(sshArgs.joined(separator: " ")) -W "$dest" -- \(Self.shellSingleQuoted(jumpTarget))
        """

        let proxyURL = dirURL.appendingPathComponent("jump-proxy.sh")
        try writeExclusiveFile(at: proxyURL, data: Data(scriptContent.utf8), mode: 0o700)
        return proxyURL.path
    }

    private static func shellSingleQuoted(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}
