import Darwin
import Dispatch
import Foundation
import TermFlowCore

private final class TunnelStderrCollector: @unchecked Sendable {
    private static let maxBytes = 32 * 1024
    private static let maxLineBytes = 8 * 1024

    private let expectedRemotePort: Int?
    private let lock = NSLock()
    private var pendingLine = Data()
    private var errorData = Data()
    private var truncated = false
    private var _isAuthenticated = false
    private var _isRemoteForwardConfirmed = false

    init(expectedRemotePort: Int? = nil) {
        self.expectedRemotePort = expectedRemotePort
    }

    var isAuthenticated: Bool {
        lock.lock()
        defer { lock.unlock() }
        return _isAuthenticated
    }

    var isRemoteForwardConfirmed: Bool {
        lock.lock()
        defer { lock.unlock() }
        return _isRemoteForwardConfirmed
    }

    func append(_ bytes: UnsafeRawBufferPointer) {
        guard !bytes.isEmpty else { return }
        lock.lock()
        defer { lock.unlock() }

        for byte in bytes {
            if byte == 0x0A { // '\n'
                processLineLocked(pendingLine)
                pendingLine.removeAll(keepingCapacity: true)
            } else if pendingLine.count < Self.maxLineBytes {
                pendingLine.append(byte)
            }
        }
    }

    func text() -> String {
        lock.lock()
        var copy = errorData
        let trailing = pendingLine
        let wasTruncated = truncated
        lock.unlock()

        if !trailing.isEmpty {
            let line = Self.decodeLine(trailing)
            if !Self.isDebugLine(line) && !line.trimmingCharacters(in: .whitespaces).isEmpty {
                if !copy.isEmpty {
                    copy.append(0x0A)
                }
                copy.append(contentsOf: line.utf8)
            }
        }

        let raw = (String(data: copy, encoding: .utf8) ?? String(decoding: copy, as: UTF8.self))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if wasTruncated && !raw.isEmpty {
            return raw + "\n...[stderr truncated]"
        }
        return raw
    }

    private func processLineLocked(_ lineBytes: Data) {
        let line = Self.decodeLine(lineBytes)
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        if trimmed.hasPrefix("debug1:") {
            if trimmed.hasPrefix("debug1: Authenticated to ")
                || trimmed.hasPrefix("debug1: Authentication succeeded")
                || trimmed.hasPrefix("debug1: Entering interactive session.")
                || trimmed.hasPrefix("debug1: Local forwarding listening on ") {
                _isAuthenticated = true
            }
            if trimmed.hasPrefix("debug1: remote forward success for:") {
                if Self.matchesExpectedRemoteForwardPort(trimmed, expectedPort: expectedRemotePort) {
                    _isRemoteForwardConfirmed = true
                }
            }
        }
        guard !Self.isDebugLine(line) else { return }
        guard !trimmed.isEmpty else { return }

        let lineUTF8 = Array((line + "\n").utf8)
        let remaining = Self.maxBytes - errorData.count
        guard remaining > 0 else {
            truncated = true
            return
        }
        let countToCopy = min(remaining, lineUTF8.count)
        errorData.append(contentsOf: lineUTF8.prefix(countToCopy))
        if lineUTF8.count > remaining {
            truncated = true
        }
    }

    private static func matchesExpectedRemoteForwardPort(_ trimmedDebugLine: String, expectedPort: Int?) -> Bool {
        guard let expectedPort else { return true }
        guard let listenRange = trimmedDebugLine.range(of: "listen ") else { return false }
        let afterListen = trimmedDebugLine[listenRange.upperBound...]
        let listenEndpoint: Substring
        if let commaRange = afterListen.range(of: ",") {
            listenEndpoint = afterListen[..<commaRange.lowerBound]
        } else {
            listenEndpoint = afterListen
        }
        let normalized = listenEndpoint.trimmingCharacters(in: .whitespaces)
        return normalized == "\(expectedPort)" || normalized.hasSuffix(":\(expectedPort)")
    }

    private static func decodeLine(_ data: Data) -> String {
        var str = String(data: data, encoding: .utf8) ?? String(decoding: data, as: UTF8.self)
        if str.hasSuffix("\r") {
            str.removeLast()
        }
        return str
    }

    private static func isDebugLine(_ line: String) -> Bool {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        return trimmed.hasPrefix("debug1:")
            || trimmed.hasPrefix("debug2:")
            || trimmed.hasPrefix("debug3:")
    }
}

public actor PortForwardManager: PortForwardServiceProtocol {
    private struct ActiveTunnel {
        let instanceId: UUID
        let process: Process
        let spec: SSHLaunchSpec
        let stderrPipe: Pipe
        let stderrReadSource: DispatchSourceRead
        let stderrCollector: TunnelStderrCollector
        var stoppingIntentionally: Bool = false
    }

    private struct ProcessMirrorEntry: @unchecked Sendable {
        let instanceId: UUID
        let pid: pid_t
        let process: Process
        var askPassCleanupPath: String?
    }

    private let launchBuilder: any SSHLaunchBuilderProtocol
    private let stderrQueue = DispatchQueue(label: "com.termflow.engine.tunnel.stderr", qos: .utility)

    private var activeTunnels: [UUID: ActiveTunnel] = [:]
    private var startingRuleIds: Set<UUID> = []
    private var ruleGenerations: [UUID: UInt64] = [:]
    private var statuses: [UUID: TunnelStatus] = [:]
    private var statusChangeHandler: (@Sendable (UUID, TunnelStatus) -> Void)?

    private let mirrorLock = NSLock()
    private nonisolated(unsafe) var processMirror: [UUID: ProcessMirrorEntry] = [:]
    private nonisolated(unsafe) var syncStopEpoch: UInt64 = 0

    public init(launchBuilder: any SSHLaunchBuilderProtocol = SSHLaunchBuilder()) {
        self.launchBuilder = launchBuilder
    }

    public func setStatusChangeHandler(_ handler: (@Sendable (UUID, TunnelStatus) -> Void)?) async {
        self.statusChangeHandler = handler
    }

    public func start(rule: PortForwardRule, config: SSHResolvedConfig) async throws -> TunnelStatus {
        try Task.checkCancellation()

        // Single-flight guard: prevent concurrent duplicate spawns for the same rule.
        if startingRuleIds.contains(rule.id) {
            return statuses[rule.id] ?? .starting
        }
        startingRuleIds.insert(rule.id)
        defer { startingRuleIds.remove(rule.id) }

        if activeTunnels[rule.id] != nil {
            await stop(ruleId: rule.id)
        }

        try Task.checkCancellation()

        let myGeneration = bumpGeneration(for: rule.id)
        setStatus(.starting, for: rule.id)

        let unbracketedBind = Self.normalizeHostForSocket(rule.bindAddress)
        let probeHost: String = {
            if unbracketedBind.isEmpty || unbracketedBind == "0.0.0.0" || unbracketedBind == "*" {
                return "127.0.0.1"
            }
            if unbracketedBind == "::" {
                return "::1"
            }
            return unbracketedBind
        }()

        let requiresLocalPortCheck = (rule.direction == .local || rule.direction == .dynamic)

        // Pre-spawn local port availability check for -L and -D off the actor's cooperative pool.
        if requiresLocalPortCheck {
            let checkHost = (unbracketedBind.isEmpty || unbracketedBind == "*") ? "127.0.0.1" : unbracketedBind
            let reachable = await Self.isTCPPortReachableAsync(host: probeHost, port: rule.localPort)
            let canBind = reachable ? false : await Self.isLocalPortAvailableToBindAsync(host: checkHost, port: rule.localPort)

            try Task.checkCancellation()
            guard ruleGenerations[rule.id] == myGeneration else {
                return statuses[rule.id] ?? .stopped
            }

            if reachable || !canBind {
                let msg = "Local port \(rule.localPort) is already in use"
                setStatus(.failed(msg), for: rule.id)
                return .failed(msg)
            }
        }

        let spec: SSHLaunchSpec
        do {
            spec = try makeTunnelSpec(rule: rule, config: config)
        } catch {
            let msg = error.localizedDescription
            setStatus(.failed(msg), for: rule.id)
            throw error
        }

        if Task.isCancelled {
            launchBuilder.cleanup(spec)
            if ruleGenerations[rule.id] == myGeneration {
                setStatus(.stopped, for: rule.id)
            }
            throw CancellationError()
        }

        let instanceId = UUID()
        let process = Process()
        process.executableURL = URL(fileURLWithPath: spec.executablePath)
        process.arguments = spec.arguments
        process.environment = spec.environment
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice

        let stderrPipe = Pipe()
        process.standardError = stderrPipe
        let expectedRemotePort: Int? = (rule.direction == .remote) ? rule.remotePort : nil
        let stderrCollector = TunnelStderrCollector(expectedRemotePort: expectedRemotePort)
        let errReadHandle = stderrPipe.fileHandleForReading
        let errFD = errReadHandle.fileDescriptor
        let fdFlags = fcntl(errFD, F_GETFL, 0)
        if fdFlags >= 0 {
            _ = fcntl(errFD, F_SETFL, fdFlags | O_NONBLOCK)
        }

        let stderrReadSource = DispatchSource.makeReadSource(fileDescriptor: errFD, queue: stderrQueue)
        stderrReadSource.setEventHandler {
            var buf = [UInt8](repeating: 0, count: 4096)
            while true {
                let n = buf.withUnsafeMutableBytes { rawBuf -> Int in
                    guard let base = rawBuf.baseAddress else { return 0 }
                    return Darwin.read(errFD, base, rawBuf.count)
                }
                if n > 0 {
                    buf.withUnsafeBytes { rawBuf in
                        stderrCollector.append(UnsafeRawBufferPointer(start: rawBuf.baseAddress, count: n))
                    }
                } else if n == 0 {
                    stderrReadSource.cancel()
                    break
                } else {
                    let err = errno
                    if err == EINTR { continue }
                    if err == EAGAIN || err == EWOULDBLOCK { break }
                    stderrReadSource.cancel()
                    break
                }
            }
        }
        stderrReadSource.setCancelHandler {
            try? errReadHandle.close()
        }
        stderrReadSource.resume()

        let ruleId = rule.id
        let queue = stderrQueue
        process.terminationHandler = { [weak self] proc in
            let exitCode = proc.terminationStatus
            let manager = self
            queue.asyncAfter(deadline: .now() + .milliseconds(40)) {
                stderrReadSource.cancel()
                let errText = stderrCollector.text()
                guard let manager else { return }
                Task {
                    await manager.handleUnexpectedTermination(
                        ruleId: ruleId,
                        instanceId: instanceId,
                        exitCode: exitCode,
                        stderr: errText
                    )
                }
            }
        }

        let spawnEpoch = currentMirrorEpoch()

        do {
            try process.run()
        } catch {
            try? stderrPipe.fileHandleForWriting.close()
            stderrReadSource.cancel()
            launchBuilder.cleanup(spec)
            let msg = "Failed to launch ssh tunnel: \(error.localizedDescription)"
            setStatus(.failed(msg), for: rule.id)
            return .failed(msg)
        }

        try? stderrPipe.fileHandleForWriting.close()

        let pid = process.processIdentifier
        let mirrorRegistered = registerMirrorIfEpochMatches(
            ruleId: rule.id,
            entry: ProcessMirrorEntry(
                instanceId: instanceId,
                pid: pid,
                process: process,
                askPassCleanupPath: spec.askPassCleanupPath
            ),
            expectedEpoch: spawnEpoch
        )
        guard mirrorRegistered else {
            await terminateProcessGracefully(process)
            stderrReadSource.cancel()
            launchBuilder.cleanup(spec)
            setStatus(.stopped, for: rule.id)
            return .stopped
        }

        activeTunnels[rule.id] = ActiveTunnel(
            instanceId: instanceId,
            process: process,
            spec: spec,
            stderrPipe: stderrPipe,
            stderrReadSource: stderrReadSource,
            stderrCollector: stderrCollector
        )

        let deadline = Date().addingTimeInterval(10.0)

        while Date() < deadline {
            if Task.isCancelled {
                await stopInstanceAndCleanup(ruleId: rule.id, instanceId: instanceId)
                throw CancellationError()
            }

            // If stop() superseded this instance while suspended, abort immediately.
            guard activeTunnels[rule.id]?.instanceId == instanceId else {
                return statuses[rule.id] ?? .stopped
            }

            if !process.isRunning {
                await drainStderrBriefly()
                guard activeTunnels[rule.id]?.instanceId == instanceId else {
                    return statuses[rule.id] ?? .stopped
                }
                let errText = stderrCollector.text()
                let msg = errText.isEmpty
                    ? "SSH tunnel exited immediately with status \(process.terminationStatus)"
                    : errText
                cleanupEntry(ruleId: rule.id, instanceId: instanceId, markStopping: true)
                setStatus(.failed(msg), for: rule.id)
                return .failed(msg)
            }

            if requiresLocalPortCheck {
                let isReachable = await Self.isTCPPortReachableAsync(host: probeHost, port: rule.localPort)
                if Task.isCancelled {
                    await stopInstanceAndCleanup(ruleId: rule.id, instanceId: instanceId)
                    throw CancellationError()
                }
                guard activeTunnels[rule.id]?.instanceId == instanceId else {
                    return statuses[rule.id] ?? .stopped
                }

                if isReachable && stderrCollector.isAuthenticated {
                    // Brief stabilization window so ExitOnForwardFailure exits are caught reliably.
                    do {
                        try await Task.sleep(nanoseconds: 150_000_000)
                    } catch {
                        await stopInstanceAndCleanup(ruleId: rule.id, instanceId: instanceId)
                        throw error
                    }

                    guard activeTunnels[rule.id]?.instanceId == instanceId else {
                        return statuses[rule.id] ?? .stopped
                    }

                    if process.isRunning {
                        // Tunnel is bound and authenticated; immediately scrub ephemeral askpass secret.
                        clearMirrorAskPass(ruleId: rule.id, instanceId: instanceId)
                        launchBuilder.cleanup(spec)

                        let runningStatus: TunnelStatus = .running(pid: process.processIdentifier)
                        setStatus(runningStatus, for: rule.id)
                        return runningStatus
                    } else {
                        await drainStderrBriefly()
                        guard activeTunnels[rule.id]?.instanceId == instanceId else {
                            return statuses[rule.id] ?? .stopped
                        }
                        let errText = stderrCollector.text()
                        let msg = errText.isEmpty
                            ? "SSH tunnel exited after bind check with status \(process.terminationStatus)"
                            : errText
                        cleanupEntry(ruleId: rule.id, instanceId: instanceId, markStopping: true)
                        setStatus(.failed(msg), for: rule.id)
                        return .failed(msg)
                    }
                }
            } else if stderrCollector.isRemoteForwardConfirmed && process.isRunning {
                clearMirrorAskPass(ruleId: rule.id, instanceId: instanceId)
                launchBuilder.cleanup(spec)

                let runningStatus: TunnelStatus = .running(pid: process.processIdentifier)
                setStatus(runningStatus, for: rule.id)
                return runningStatus
            }

            do {
                try await Task.sleep(nanoseconds: 50_000_000)
            } catch {
                await stopInstanceAndCleanup(ruleId: rule.id, instanceId: instanceId)
                throw error
            }
        }

        // Timed out waiting for tunnel readiness confirmation.
        let errText = stderrCollector.text()
        let fallbackTimeoutMessage = requiresLocalPortCheck
            ? "Timed out waiting for tunnel to bind \(probeHost):\(rule.localPort)"
            : "Timed out waiting for remote port forward \(rule.bindAddress):\(rule.remotePort) confirmation"
        let msg = errText.isEmpty ? fallbackTimeoutMessage : errText
        await stopInstanceAndCleanup(ruleId: rule.id, instanceId: instanceId, updateStatus: false)
        if ruleGenerations[rule.id] == myGeneration {
            setStatus(.failed(msg), for: rule.id)
        }
        return .failed(msg)
    }

    public func stop(ruleId: UUID) async {
        _ = bumpGeneration(for: ruleId)
        guard var tunnel = activeTunnels[ruleId] else {
            setStatus(.stopped, for: ruleId)
            return
        }
        let targetInstanceId = tunnel.instanceId
        tunnel.stoppingIntentionally = true
        activeTunnels[ruleId] = tunnel

        await terminateProcessGracefully(tunnel.process)

        tunnel.stderrReadSource.cancel()
        removeMirror(ruleId: ruleId, instanceId: targetInstanceId)
        launchBuilder.cleanup(tunnel.spec)
        if activeTunnels[ruleId]?.instanceId == targetInstanceId {
            activeTunnels.removeValue(forKey: ruleId)
        }
        setStatus(.stopped, for: ruleId)
    }

    public func stopAll() async {
        let ids = Array(activeTunnels.keys)
        for id in ids {
            await stop(ruleId: id)
        }
        // Sweep any residual mirror entries defensively.
        stopAllSynchronously()
    }

    public nonisolated func stopAllSynchronously() {
        mirrorLock.lock()
        syncStopEpoch &+= 1
        let entries = Array(processMirror.values)
        processMirror.removeAll()
        mirrorLock.unlock()

        guard !entries.isEmpty else { return }

        let ownPGID = getpgrp()

        // 1. Graceful SIGTERM to process group (when process is group leader) and process
        for entry in entries where entry.pid > 0 && Self.isProcessAlive(entry) {
            if entry.pid != ownPGID && Darwin.getpgid(entry.pid) == entry.pid {
                _ = Darwin.kill(-entry.pid, SIGTERM)
            }
            _ = Darwin.kill(entry.pid, SIGTERM)
        }

        // 2. Short wait <= 300ms for clean exit (checking process.isRunning & zombie status)
        for _ in 0..<15 {
            let anyAlive = entries.contains { Self.isProcessAlive($0) }
            if !anyAlive {
                break
            }
            usleep(20_000)
        }

        // 3. SIGKILL survivors
        for entry in entries where entry.pid > 0 && Self.isProcessAlive(entry) {
            if entry.pid != ownPGID && Darwin.getpgid(entry.pid) == entry.pid {
                _ = Darwin.kill(-entry.pid, SIGKILL)
            }
            _ = Darwin.kill(entry.pid, SIGKILL)
        }

        // 4. Immediately wipe & remove ephemeral askpass directories
        for entry in entries {
            if let path = entry.askPassCleanupPath, !path.isEmpty {
                SSHLaunchBuilder.securelyRemoveAskPassDirectory(at: path)
            }
        }
    }

    public func status(for ruleId: UUID) async -> TunnelStatus {
        statuses[ruleId] ?? .stopped
    }

    public func allStatuses() async -> [UUID: TunnelStatus] {
        statuses
    }

    // MARK: - Private Helpers

    private func setStatus(_ status: TunnelStatus, for ruleId: UUID) {
        let previous = statuses[ruleId]
        statuses[ruleId] = status
        if previous != status {
            statusChangeHandler?(ruleId, status)
        }
    }

    private func drainStderrBriefly() async {
        let queue = stderrQueue
        await withCheckedContinuation { continuation in
            queue.asyncAfter(deadline: .now() + .milliseconds(40)) {
                continuation.resume()
            }
        }
    }

    private func bumpGeneration(for ruleId: UUID) -> UInt64 {
        let next = (ruleGenerations[ruleId] ?? 0) &+ 1
        ruleGenerations[ruleId] = next
        return next
    }

    private func stopInstanceAndCleanup(ruleId: UUID, instanceId: UUID, updateStatus: Bool = true) async {
        guard var tunnel = activeTunnels[ruleId], tunnel.instanceId == instanceId else {
            return
        }
        tunnel.stoppingIntentionally = true
        activeTunnels[ruleId] = tunnel

        await terminateProcessGracefully(tunnel.process)

        tunnel.stderrReadSource.cancel()
        removeMirror(ruleId: ruleId, instanceId: instanceId)
        launchBuilder.cleanup(tunnel.spec)
        if activeTunnels[ruleId]?.instanceId == instanceId {
            activeTunnels.removeValue(forKey: ruleId)
            if updateStatus {
                setStatus(.stopped, for: ruleId)
            }
        }
    }

    private func terminateProcessGracefully(_ process: Process) async {
        guard process.isRunning else { return }
        let pid = process.processIdentifier
        let ownPGID = getpgrp()

        if pid > 0 && pid != ownPGID {
            _ = Darwin.kill(-pid, SIGTERM)
        }
        process.terminate()

        for _ in 0..<20 {
            if !process.isRunning { break }
            do {
                try await Task.sleep(nanoseconds: 25_000_000)
            } catch {
                // Respect cancellation during graceful stop by escalating immediately.
                break
            }
        }

        if process.isRunning, pid > 0 {
            if pid != ownPGID {
                _ = Darwin.kill(-pid, SIGKILL)
            }
            _ = Darwin.kill(pid, SIGKILL)
        }
    }

    private func handleUnexpectedTermination(ruleId: UUID, instanceId: UUID, exitCode: Int32, stderr: String) {
        guard let tunnel = activeTunnels[ruleId], tunnel.instanceId == instanceId else {
            return
        }
        activeTunnels.removeValue(forKey: ruleId)
        removeMirror(ruleId: ruleId, instanceId: instanceId)
        tunnel.stderrReadSource.cancel()
        launchBuilder.cleanup(tunnel.spec)

        if tunnel.stoppingIntentionally {
            setStatus(.stopped, for: ruleId)
        } else {
            let reason = stderr.isEmpty ? "Tunnel exited with status \(exitCode)" : stderr
            setStatus(.failed(reason), for: ruleId)
        }
    }

    private func cleanupEntry(ruleId: UUID, instanceId: UUID, markStopping: Bool) {
        guard var tunnel = activeTunnels[ruleId], tunnel.instanceId == instanceId else {
            return
        }
        if markStopping {
            tunnel.stoppingIntentionally = true
        }
        activeTunnels.removeValue(forKey: ruleId)
        removeMirror(ruleId: ruleId, instanceId: instanceId)
        tunnel.stderrReadSource.cancel()
        launchBuilder.cleanup(tunnel.spec)
    }

    private func currentMirrorEpoch() -> UInt64 {
        mirrorLock.lock()
        defer { mirrorLock.unlock() }
        return syncStopEpoch
    }

    private func registerMirrorIfEpochMatches(
        ruleId: UUID,
        entry: ProcessMirrorEntry,
        expectedEpoch: UInt64
    ) -> Bool {
        mirrorLock.lock()
        defer { mirrorLock.unlock() }
        guard syncStopEpoch == expectedEpoch else {
            return false
        }
        processMirror[ruleId] = entry
        return true
    }

    private func clearMirrorAskPass(ruleId: UUID, instanceId: UUID) {
        mirrorLock.lock()
        if var existing = processMirror[ruleId], existing.instanceId == instanceId {
            existing.askPassCleanupPath = nil
            processMirror[ruleId] = existing
        }
        mirrorLock.unlock()
    }

    private func removeMirror(ruleId: UUID, instanceId: UUID) {
        mirrorLock.lock()
        if processMirror[ruleId]?.instanceId == instanceId {
            processMirror.removeValue(forKey: ruleId)
        }
        mirrorLock.unlock()
    }

    private static func isProcessAlive(_ entry: ProcessMirrorEntry) -> Bool {
        guard entry.pid > 0, entry.process.isRunning, !isZombieProcess(entry.pid) else {
            return false
        }
        return Darwin.kill(entry.pid, 0) == 0 || errno == EPERM
    }

    private static func isZombieProcess(_ pid: pid_t) -> Bool {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        let rc = sysctl(&mib, UInt32(mib.count), &info, &size, nil, 0)
        guard rc == 0, size >= MemoryLayout<kinfo_proc>.stride else {
            return false
        }
        return info.kp_proc.p_stat == CChar(SZOMB)
    }

    private static func normalizeHostForSocket(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("[") && trimmed.hasSuffix("]") && trimmed.count > 2 {
            return String(trimmed.dropFirst().dropLast())
        }
        return trimmed
    }

    private static func formatTunnelHost(_ host: String) -> String {
        if host.contains(":") && !(host.hasPrefix("[") && host.hasSuffix("]")) {
            return "[\(host)]"
        }
        return host
    }

    private func makeTunnelSpec(rule: PortForwardRule, config: SSHResolvedConfig) throws -> SSHLaunchSpec {
        if let concrete = launchBuilder as? SSHLaunchBuilder {
            return try concrete.buildTunnelLaunch(rule: rule, config: config)
        }
        // Fallback adapter for custom SSHLaunchBuilderProtocol implementations.
        let baseSpec = try launchBuilder.buildSSHLaunch(config: config)
        let rawBind = rule.bindAddress.trimmingCharacters(in: .whitespacesAndNewlines)
        let rawRemote = rule.remoteHost.trimmingCharacters(in: .whitespacesAndNewlines)
        let bind = Self.formatTunnelHost(rawBind.isEmpty ? "127.0.0.1" : rawBind)
        let remoteHost = Self.formatTunnelHost(rawRemote.isEmpty ? "127.0.0.1" : rawRemote)
        var extra: [String] = [
            "-N",
            "-v",
            "-o", "ExitOnForwardFailure=yes",
            "-o", "ControlMaster=no",
            "-o", "ControlPath=none"
        ]
        switch rule.direction {
        case .local:
            extra.append(contentsOf: ["-L", "\(bind):\(rule.localPort):\(remoteHost):\(rule.remotePort)"])
        case .remote:
            extra.append(contentsOf: ["-R", "\(bind):\(rule.remotePort):\(remoteHost):\(rule.localPort)"])
        case .dynamic:
            extra.append(contentsOf: ["-D", "\(bind):\(rule.localPort)"])
        }
        return SSHLaunchSpec(
            executablePath: baseSpec.executablePath,
            arguments: extra + baseSpec.arguments,
            environment: baseSpec.environment,
            askPassCleanupPath: baseSpec.askPassCleanupPath
        )
    }

    // MARK: - Off-Pool Socket Probes

    private static func isTCPPortReachableAsync(host: String, port: Int) async -> Bool {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(returning: isTCPPortReachable(host: host, port: port))
            }
        }
    }

    private static func isLocalPortAvailableToBindAsync(host: String, port: Int) async -> Bool {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(returning: isLocalPortAvailableToBind(host: host, port: port))
            }
        }
    }

    private static func isTCPPortReachable(host: String, port: Int) -> Bool {
        var hints = addrinfo(
            ai_flags: 0,
            ai_family: AF_UNSPEC,
            ai_socktype: SOCK_STREAM,
            ai_protocol: IPPROTO_TCP,
            ai_addrlen: 0,
            ai_canonname: nil,
            ai_addr: nil,
            ai_next: nil
        )
        var res: UnsafeMutablePointer<addrinfo>?
        let status = getaddrinfo(host, String(port), &hints, &res)
        guard status == 0, let firstAddr = res else {
            return false
        }
        defer { freeaddrinfo(firstAddr) }

        var ptr: UnsafeMutablePointer<addrinfo>? = firstAddr
        while let current = ptr {
            let info = current.pointee
            let sock = socket(info.ai_family, info.ai_socktype, info.ai_protocol)
            if sock >= 0 {
                defer { Darwin.close(sock) }
                let flags = fcntl(sock, F_GETFL, 0)
                if flags >= 0 {
                    _ = fcntl(sock, F_SETFL, flags | O_NONBLOCK)
                }

                let rc = Darwin.connect(sock, info.ai_addr, info.ai_addrlen)
                if rc == 0 {
                    return true
                }
                if errno == EINPROGRESS {
                    var pfd = pollfd(fd: sock, events: Int16(POLLOUT), revents: 0)
                    let pollRC = Darwin.poll(&pfd, 1, 100)
                    if pollRC > 0 {
                        var soError: Int32 = 0
                        var len = socklen_t(MemoryLayout<Int32>.size)
                        if getsockopt(sock, SOL_SOCKET, SO_ERROR, &soError, &len) == 0 && soError == 0 {
                            return true
                        }
                    }
                }
            }
            ptr = info.ai_next
        }
        return false
    }

    private static func isLocalPortAvailableToBind(host: String, port: Int) -> Bool {
        var hints = addrinfo(
            ai_flags: AI_PASSIVE,
            ai_family: AF_UNSPEC,
            ai_socktype: SOCK_STREAM,
            ai_protocol: IPPROTO_TCP,
            ai_addrlen: 0,
            ai_canonname: nil,
            ai_addr: nil,
            ai_next: nil
        )
        var res: UnsafeMutablePointer<addrinfo>?
        let status = getaddrinfo(host, String(port), &hints, &res)
        guard status == 0, let firstAddr = res else {
            return false
        }
        defer { freeaddrinfo(firstAddr) }

        var ptr: UnsafeMutablePointer<addrinfo>? = firstAddr
        while let current = ptr {
            let info = current.pointee
            let sock = socket(info.ai_family, info.ai_socktype, info.ai_protocol)
            if sock >= 0 {
                defer { Darwin.close(sock) }
                // Do NOT set SO_REUSEPORT so any actively listening socket causes EADDRINUSE.
                var reuseAddr: Int32 = 1
                _ = setsockopt(sock, SOL_SOCKET, SO_REUSEADDR, &reuseAddr, socklen_t(MemoryLayout<Int32>.size))
                if Darwin.bind(sock, info.ai_addr, info.ai_addrlen) == 0 {
                    return true
                }
            }
            ptr = info.ai_next
        }
        return false
    }
}
