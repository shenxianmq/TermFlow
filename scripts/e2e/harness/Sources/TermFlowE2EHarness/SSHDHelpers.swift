import AppKit
import Darwin
import Foundation
import SwiftUI
import TermFlowCore
import TermFlowEngine
import TermFlowUI

public struct SubprocessOutput: Sendable {
    public let exitCode: Int32
    public let stdout: String
    public let stderr: String
}

/// Runs a short subprocess with concurrent stdout/stderr draining to prevent 64KB pipe deadlocks.
public func runSubprocess(
    executable: String,
    arguments: [String] = [],
    environment: [String: String]? = nil,
    currentDirectory: URL? = nil,
    timeout: TimeInterval = 30.0
) async throws -> SubprocessOutput {
    try await withCheckedThrowingContinuation { continuation in
        DispatchQueue.global(qos: .utility).async {
            do {
                let proc = Process()
                proc.executableURL = URL(fileURLWithPath: executable)
                proc.arguments = arguments
                if let environment {
                    var merged = ProcessInfo.processInfo.environment
                    for (k, v) in environment {
                        merged[k] = v
                    }
                    proc.environment = merged
                }
                if let currentDirectory {
                    proc.currentDirectoryURL = currentDirectory
                }

                let outPipe = Pipe()
                let errPipe = Pipe()
                proc.standardOutput = outPipe
                proc.standardError = errPipe

                final class DataBox: @unchecked Sendable {
                    let lock = NSLock()
                    var out = Data()
                    var err = Data()
                }
                let box = DataBox()
                let drainGroup = DispatchGroup()

                drainGroup.enter()
                DispatchQueue.global(qos: .utility).async {
                    let d = outPipe.fileHandleForReading.readDataToEndOfFile()
                    box.lock.lock()
                    box.out = d
                    box.lock.unlock()
                    drainGroup.leave()
                }

                drainGroup.enter()
                DispatchQueue.global(qos: .utility).async {
                    let d = errPipe.fileHandleForReading.readDataToEndOfFile()
                    box.lock.lock()
                    box.err = d
                    box.lock.unlock()
                    drainGroup.leave()
                }

                let termSem = DispatchSemaphore(value: 0)
                proc.terminationHandler = { _ in
                    termSem.signal()
                }

                try proc.run()

                let timedOut = (termSem.wait(timeout: .now() + timeout) == .timedOut)
                var exited = !timedOut
                if timedOut || proc.isRunning {
                    if proc.isRunning {
                        exited = false
                        proc.terminate()
                        if termSem.wait(timeout: .now() + 0.5) == .timedOut && proc.isRunning {
                            kill(proc.processIdentifier, SIGKILL)
                            _ = termSem.wait(timeout: .now() + 1.0)
                        }
                    }
                }

                drainGroup.wait()
                if !exited {
                    continuation.resume(throwing: E2EFailure("Subprocess timed out: \(executable) \(arguments.joined(separator: " "))"))
                    return
                }

                box.lock.lock()
                let outStr = String(data: box.out, encoding: .utf8) ?? String(decoding: box.out, as: UTF8.self)
                let errStr = String(data: box.err, encoding: .utf8) ?? String(decoding: box.err, as: UTF8.self)
                box.lock.unlock()

                continuation.resume(returning: SubprocessOutput(exitCode: proc.terminationStatus, stdout: outStr, stderr: errStr))
            } catch {
                continuation.resume(throwing: error)
            }
        }
    }
}

public final class IsolatedKnownHostsLaunchBuilder: SSHLaunchBuilderProtocol, @unchecked Sendable {
    private let base: SSHLaunchBuilder
    private let knownHostsPath: String

    public init(ephemeralRootDirectory: URL, knownHostsPath: String) {
        self.base = SSHLaunchBuilder(ephemeralRootDirectory: ephemeralRootDirectory)
        self.knownHostsPath = knownHostsPath
    }

    private func isolated(_ config: SSHResolvedConfig) -> SSHResolvedConfig {
        var copy = config
        if copy.extraSSHOptions["UserKnownHostsFile"] == nil {
            copy.extraSSHOptions["UserKnownHostsFile"] = knownHostsPath
        }
        if copy.extraSSHOptions["StrictHostKeyChecking"] == nil {
            copy.extraSSHOptions["StrictHostKeyChecking"] = "accept-new"
        }
        return copy
    }

    public func buildSSHLaunch(config: SSHResolvedConfig) throws -> SSHLaunchSpec {
        try base.buildSSHLaunch(config: isolated(config))
    }

    public func buildInteractiveSSHLaunch(config: SSHResolvedConfig, requiresAuthSentinel: Bool) throws -> SSHLaunchSpec {
        try base.buildInteractiveSSHLaunch(config: isolated(config), requiresAuthSentinel: requiresAuthSentinel)
    }

    public func buildLocalShellLaunch(shellPath: String, workingDirectory: String?) -> SSHLaunchSpec {
        base.buildLocalShellLaunch(shellPath: shellPath, workingDirectory: workingDirectory)
    }

    public func cleanup(_ spec: SSHLaunchSpec) {
        base.cleanup(spec)
    }

    public func cleanupOrphanAskPassDirectories() {
        base.cleanupOrphanAskPassDirectories()
    }

    public func cleanupOwnedAskPassDirectories() {
        base.cleanupOwnedAskPassDirectories()
    }
}

public final class IsolatedKnownHostsSFTPService: SFTPServiceProtocol, @unchecked Sendable {
    private let base: SFTPClient
    private let knownHostsPath: String

    public init(base: SFTPClient, knownHostsPath: String) {
        self.base = base
        self.knownHostsPath = knownHostsPath
    }

    private func isolated(_ config: SSHResolvedConfig) -> SSHResolvedConfig {
        var copy = config
        if copy.extraSSHOptions["UserKnownHostsFile"] == nil {
            copy.extraSSHOptions["UserKnownHostsFile"] = knownHostsPath
        }
        if copy.extraSSHOptions["StrictHostKeyChecking"] == nil {
            copy.extraSSHOptions["StrictHostKeyChecking"] = "accept-new"
        }
        return copy
    }

    public func listDirectory(config: SSHResolvedConfig, remotePath: String) async throws -> [SFTPEntry] {
        try await base.listDirectory(config: isolated(config), remotePath: remotePath)
    }

    public func upload(config: SSHResolvedConfig, localURL: URL, remotePath: String, progress: (@Sendable (SFTPTransferProgress) -> Void)?) async throws {
        try await base.upload(config: isolated(config), localURL: localURL, remotePath: remotePath, progress: progress)
    }

    public func download(config: SSHResolvedConfig, remotePath: String, localURL: URL, progress: (@Sendable (SFTPTransferProgress) -> Void)?) async throws {
        try await base.download(config: isolated(config), remotePath: remotePath, localURL: localURL, progress: progress)
    }

    public func makeDirectory(config: SSHResolvedConfig, remotePath: String) async throws {
        try await base.makeDirectory(config: isolated(config), remotePath: remotePath)
    }

    public func rename(config: SSHResolvedConfig, oldPath: String, newPath: String) async throws {
        try await base.rename(config: isolated(config), oldPath: oldPath, newPath: newPath)
    }

    public func remove(config: SSHResolvedConfig, remotePath: String, isDirectory: Bool) async throws {
        try await base.remove(config: isolated(config), remotePath: remotePath, isDirectory: isDirectory)
    }

    public func chmod(config: SSHResolvedConfig, remotePath: String, octalPermissions: String) async throws {
        try await base.chmod(config: isolated(config), remotePath: remotePath, octalPermissions: octalPermissions)
    }

    public func readTextFile(config: SSHResolvedConfig, remotePath: String, maxBytes: Int) async throws -> String {
        try await base.readTextFile(config: isolated(config), remotePath: remotePath, maxBytes: maxBytes)
    }

    public func writeTextFile(config: SSHResolvedConfig, remotePath: String, content: String) async throws {
        try await base.writeTextFile(config: isolated(config), remotePath: remotePath, content: content)
    }
}

public final class IsolatedKnownHostsPortForwardService: PortForwardServiceProtocol, @unchecked Sendable {
    private let base: PortForwardManager
    private let knownHostsPath: String

    public init(base: PortForwardManager, knownHostsPath: String) {
        self.base = base
        self.knownHostsPath = knownHostsPath
    }

    private func isolated(_ config: SSHResolvedConfig) -> SSHResolvedConfig {
        var copy = config
        if copy.extraSSHOptions["UserKnownHostsFile"] == nil {
            copy.extraSSHOptions["UserKnownHostsFile"] = knownHostsPath
        }
        if copy.extraSSHOptions["StrictHostKeyChecking"] == nil {
            copy.extraSSHOptions["StrictHostKeyChecking"] = "accept-new"
        }
        return copy
    }

    public func start(rule: PortForwardRule, config: SSHResolvedConfig) async throws -> TunnelStatus {
        try await base.start(rule: rule, config: isolated(config))
    }

    public func stop(ruleId: UUID) async {
        await base.stop(ruleId: ruleId)
    }

    public func stopAll() async {
        await base.stopAll()
    }

    public nonisolated func stopAllSynchronously() {
        base.stopAllSynchronously()
    }

    public func status(for ruleId: UUID) async -> TunnelStatus {
        await base.status(for: ruleId)
    }

    public func allStatuses() async -> [UUID: TunnelStatus] {
        await base.allStatuses()
    }

    public func setStatusChangeHandler(_ handler: (@Sendable (UUID, TunnelStatus) -> Void)?) async {
        await base.setStatusChangeHandler(handler)
    }
}

public func makeIsolatedServices(ephemeralRoot: URL, knownHostsURL: URL) -> TermFlowServices {
    let realLB = SSHLaunchBuilder(ephemeralRootDirectory: ephemeralRoot)
    let isolatedLB = IsolatedKnownHostsLaunchBuilder(ephemeralRootDirectory: ephemeralRoot, knownHostsPath: knownHostsURL.path)
    return TermFlowServices(
        launchBuilder: isolatedLB,
        sftp: IsolatedKnownHostsSFTPService(base: SFTPClient(launchBuilder: realLB), knownHostsPath: knownHostsURL.path),
        portForwards: IsolatedKnownHostsPortForwardService(base: PortForwardManager(launchBuilder: realLB), knownHostsPath: knownHostsURL.path),
        keyGenerator: SSHKeyGenerator(),
        knownHosts: KnownHostsManager(fileURL: knownHostsURL)
    )
}

public func withPortForwardCleanup<T>(
    _ mgr: PortForwardManager,
    _ body: () async throws -> T
) async throws -> T {
    do {
        let result = try await body()
        await mgr.stopAll()
        return result
    } catch {
        await mgr.stopAll()
        throw error
    }
}

public func withPersistentSFTPCleanup<T>(
    _ session: PersistentSFTPSession,
    _ body: () async throws -> T
) async throws -> T {
    do {
        let result = try await body()
        await session.close()
        return result
    } catch {
        await session.close()
        throw error
    }
}

public func checkSecretAbsentInProcessArgv(_ secret: String) async throws -> Bool {
    let out = try await runSubprocess(executable: "/bin/ps", arguments: ["-eo", "pid,command"])
    return !out.stdout.contains(secret)
}

public func findFreeLocalPort(ipv6: Bool = false) throws -> Int {
    let family = ipv6 ? AF_INET6 : AF_INET
    let fd = Darwin.socket(family, SOCK_STREAM, 0)
    guard fd >= 0 else {
        throw E2EFailure("socket() failed: errno=\(errno)")
    }
    defer { Darwin.close(fd) }

    var reuse: Int32 = 1
    setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))

    if ipv6 {
        var addr = sockaddr_in6()
        addr.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
        addr.sin6_family = sa_family_t(AF_INET6)
        addr.sin6_port = 0
        addr.sin6_addr = in6addr_loopback
        let bindRes = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in6>.size))
            }
        }
        guard bindRes == 0 else { throw E2EFailure("bind(ipv6) failed: errno=\(errno)") }
        var len = socklen_t(MemoryLayout<sockaddr_in6>.size)
        let nameRes = withUnsafeMutablePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.getsockname(fd, $0, &len)
            }
        }
        guard nameRes == 0 else { throw E2EFailure("getsockname(ipv6) failed") }
        return Int(UInt16(bigEndian: addr.sin6_port))
    } else {
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        let bindRes = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindRes == 0 else { throw E2EFailure("bind(ipv4) failed: errno=\(errno)") }
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let nameRes = withUnsafeMutablePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.getsockname(fd, $0, &len)
            }
        }
        guard nameRes == 0 else { throw E2EFailure("getsockname(ipv4) failed") }
        return Int(UInt16(bigEndian: addr.sin_port))
    }
}

public func isProcessAlive(_ pid: Int32) -> Bool {
    if pid <= 0 { return false }
    if Darwin.kill(pid, 0) == 0 { return true }
    return errno == EPERM
}

/// Thread-safe PTY driver wrapping PTYSessionController for opaque-box interactive SSH & local shell testing.
public final class PTYDriver: @unchecked Sendable {
    public let pty = PTYSessionController()
    private let lock = NSLock()
    private var rawBuffer = Data()
    private var exitCode: Int32?
    private var waiters: [CheckedContinuation<Void, Never>] = []

    public init() {
        pty.onOutput = { [weak self] data in
            guard let self else { return }
            self.lock.lock()
            self.rawBuffer.append(data)
            let pending = self.waiters
            self.waiters.removeAll(keepingCapacity: true)
            self.lock.unlock()
            for cont in pending { cont.resume() }
        }
        pty.onExit = { [weak self] code in
            guard let self else { return }
            self.lock.lock()
            self.exitCode = code
            let pending = self.waiters
            self.waiters.removeAll(keepingCapacity: true)
            self.lock.unlock()
            for cont in pending { cont.resume() }
        }
    }

    private func notifyWaiters() {
        lock.lock()
        let pending = waiters
        waiters.removeAll(keepingCapacity: true)
        lock.unlock()
        for cont in pending { cont.resume() }
    }

    public func start(
        spec: SSHLaunchSpec,
        workingDirectory: String? = nil,
        cols: UInt16 = 120,
        rows: UInt16 = 40
    ) throws {
        var env = ProcessInfo.processInfo.environment
        for (k, v) in spec.environment {
            env[k] = v
        }
        try pty.start(
            executable: spec.executablePath,
            arguments: spec.arguments,
            environment: env,
            workingDirectory: workingDirectory,
            cols: cols,
            rows: rows
        )
    }

    public func startCustom(
        executable: String,
        arguments: [String] = [],
        environment: [String: String] = [:],
        workingDirectory: String? = nil,
        cols: UInt16 = 120,
        rows: UInt16 = 40
    ) throws {
        var env = ProcessInfo.processInfo.environment
        for (k, v) in environment {
            env[k] = v
        }
        try pty.start(
            executable: executable,
            arguments: arguments,
            environment: env,
            workingDirectory: workingDirectory,
            cols: cols,
            rows: rows
        )
    }

    public var currentText: String {
        lock.lock()
        defer { lock.unlock() }
        return String(decoding: rawBuffer, as: UTF8.self)
    }

    public var byteCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return rawBuffer.count
    }

    public var exitedStatus: Int32? {
        lock.lock()
        defer { lock.unlock() }
        return exitCode
    }

    public func clearBuffer() {
        lock.lock()
        rawBuffer.removeAll(keepingCapacity: true)
        lock.unlock()
    }

    public func write(_ text: String) {
        pty.write(text)
    }

    public func writeData(_ data: Data) {
        pty.writeData(data)
    }

    public func resize(cols: UInt16, rows: UInt16) {
        pty.resize(cols: cols, rows: rows)
    }

    private func snapshotOutputAndExitLocked(fromOffset: Int) -> (String, Int32?) {
        let text: String
        if fromOffset > 0 && rawBuffer.count > fromOffset {
            text = String(decoding: rawBuffer[fromOffset...], as: UTF8.self)
        } else if fromOffset == 0 {
            text = String(decoding: rawBuffer, as: UTF8.self)
        } else {
            text = ""
        }
        return (text, exitCode)
    }

    private enum SubstringPollState {
        case matched(String)
        case exited(Int32, String)
        case pending
    }

    private func checkSubstringSync(_ needleData: Data, fromOffset: Int, scanFrom: inout Int) -> SubstringPollState {
        lock.lock()
        defer { lock.unlock() }
        let effectiveStart = max(fromOffset, scanFrom)
        if effectiveStart < rawBuffer.count {
            if rawBuffer.range(of: needleData, options: [], in: effectiveStart..<rawBuffer.count) != nil {
                let text = String(decoding: rawBuffer[fromOffset...], as: UTF8.self)
                return .matched(text)
            }
            scanFrom = max(fromOffset, rawBuffer.count - max(0, needleData.count - 1))
        }
        if let exited = exitCode {
            let text = fromOffset <= rawBuffer.count ? String(decoding: rawBuffer[fromOffset...], as: UTF8.self) : ""
            return .exited(exited, text)
        }
        return .pending
    }

    private func registerSubstringWaiterSync(
        _ needleData: Data,
        fromOffset: Int,
        scanFrom: Int,
        deadline: Date,
        cont: CheckedContinuation<Void, Never>
    ) -> TimeInterval? {
        lock.lock()
        let remaining = deadline.timeIntervalSinceNow
        let effectiveStart = max(fromOffset, scanFrom)
        let matchedNow = effectiveStart < rawBuffer.count
            && rawBuffer.range(of: needleData, options: [], in: effectiveStart..<rawBuffer.count) != nil
        if matchedNow || exitCode != nil || remaining <= 0 {
            lock.unlock()
            return nil
        }
        waiters.append(cont)
        let slice = min(max(remaining, 0.001), 0.25)
        lock.unlock()
        return slice
    }

    private func registerExitWaiterSync(
        deadline: Date,
        cont: CheckedContinuation<Void, Never>
    ) -> TimeInterval? {
        lock.lock()
        let remaining = deadline.timeIntervalSinceNow
        if exitCode != nil || remaining <= 0 {
            lock.unlock()
            return nil
        }
        waiters.append(cont)
        let slice = min(max(remaining, 0.001), 0.25)
        lock.unlock()
        return slice
    }

    public func waitForSubstring(_ substring: String, fromOffset: Int = 0, timeout: TimeInterval = 8.0) async throws -> String {
        let needleData = Data(substring.utf8)
        let deadline = Date().addingTimeInterval(timeout)
        var scanFrom = fromOffset
        while true {
            switch checkSubstringSync(needleData, fromOffset: fromOffset, scanFrom: &scanFrom) {
            case .matched(let text):
                return text
            case .exited(let code, let text):
                throw E2EFailure("PTY exited (\(code)) before '\(substring)' appeared. Output tail: \(String(text.suffix(300)))")
            case .pending:
                if Date() >= deadline {
                    let tail = String(currentText.suffix(400))
                    throw E2EFailure("Timed out waiting \(timeout)s for '\(substring)'. Output tail: \(tail)")
                }
            }

            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                if let slice = registerSubstringWaiterSync(needleData, fromOffset: fromOffset, scanFrom: scanFrom, deadline: deadline, cont: cont) {
                    DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + slice) { [weak self] in
                        self?.notifyWaiters()
                    }
                } else {
                    cont.resume()
                }
            }
        }
    }

    public func waitForExit(timeout: TimeInterval = 5.0) async -> Int32? {
        let deadline = Date().addingTimeInterval(timeout)
        while true {
            if let code = exitedStatus {
                return code
            }
            if Date() >= deadline {
                return nil
            }

            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                if let slice = registerExitWaiterSync(deadline: deadline, cont: cont) {
                    DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + slice) { [weak self] in
                        self?.notifyWaiters()
                    }
                } else {
                    cont.resume()
                }
            }
        }
    }

    public func terminate() {
        pty.terminate()
    }
}

/// Waits for a Process to terminate using terminationHandler + DispatchSemaphore, avoiding Foundation's waitUntilExit() CFRunLoop deadlock on Swift cooperative threads.
@discardableResult
public func waitForProcessTermination(_ process: Process, timeout: TimeInterval, semaphore: DispatchSemaphore? = nil) -> Bool {
    if !process.isRunning {
        return true
    }
    if let semaphore {
        let deadline = Date().addingTimeInterval(timeout)
        while process.isRunning && Date() < deadline {
            if semaphore.wait(timeout: .now() + 0.05) == .success {
                return true
            }
        }
        return !process.isRunning
    }
    let deadline = Date().addingTimeInterval(timeout)
    while process.isRunning && Date() < deadline {
        Thread.sleep(forTimeInterval: 0.02)
    }
    return !process.isRunning
}

/// Manages background mock_responders.py processes (http-echo, tcp-echo, mock-github-releases).
public final class MockResponderProcess: @unchecked Sendable {
    private let process: Process
    private let termSemaphore = DispatchSemaphore(value: 0)
    private let stopLock = NSLock()
    private var stopped = false
    public let readyJSON: [String: Any]
    public let port: Int

    public init(scriptURL: URL, arguments: [String], readyFile: URL, timeout: TimeInterval = 6.0) async throws {
        try? FileManager.default.removeItem(at: readyFile)
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        proc.arguments = [scriptURL.path] + arguments + ["--ready-file", readyFile.path]
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        let sem = termSemaphore
        proc.terminationHandler = { _ in
            sem.signal()
        }
        try proc.run()
        self.process = proc

        let deadline = Date().addingTimeInterval(timeout)
        var parsed: [String: Any]? = nil
        while Date() < deadline {
            if FileManager.default.fileExists(atPath: readyFile.path),
               let data = try? Data(contentsOf: readyFile),
               let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let _ = obj["port"] as? Int {
                parsed = obj
                break
            }
            if !proc.isRunning {
                throw E2EFailure("Mock responder exited prematurely with status \(proc.terminationStatus)")
            }
            try await Task.sleep(nanoseconds: 30_000_000)
        }
        guard let ready = parsed, let p = ready["port"] as? Int else {
            proc.terminate()
            throw E2EFailure("Mock responder failed to become ready within \(timeout)s")
        }
        self.readyJSON = ready
        self.port = p
    }

    public func stop() {
        stopLock.lock()
        if stopped {
            stopLock.unlock()
            return
        }
        stopped = true
        stopLock.unlock()

        let pid = process.processIdentifier
        if process.isRunning {
            process.terminate()
            if !waitForProcessTermination(process, timeout: 1.5, semaphore: termSemaphore) {
                if pid > 0 {
                    kill(pid, SIGKILL)
                }
                _ = waitForProcessTermination(process, timeout: 1.0, semaphore: termSemaphore)
            }
        }
    }

    deinit {
        stop()
    }
}

public func httpGetString(url: URL, timeout: TimeInterval = 5.0) async throws -> (statusCode: Int, body: String) {
    let config = URLSessionConfiguration.ephemeral
    config.timeoutIntervalForRequest = timeout
    config.timeoutIntervalForResource = timeout
    let session = URLSession(configuration: config)
    defer { session.invalidateAndCancel() }
    let (data, response) = try await session.data(from: url)
    guard let http = response as? HTTPURLResponse else {
        throw E2EFailure("Non-HTTP response from \(url)")
    }
    return (http.statusCode, String(data: data, encoding: .utf8) ?? "")
}

public func tcpEchoRoundtrip(host: String = "127.0.0.1", port: Int, payload: String, timeout: TimeInterval = 5.0) async throws -> String {
    let deadline = Date().addingTimeInterval(timeout)
    var lastError = ""
    while Date() < deadline {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        if fd < 0 { throw E2EFailure("socket() failed") }
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = UInt16(port).bigEndian
        addr.sin_addr.s_addr = inet_addr(host)

        let rc = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        if rc == 0 {
            defer { Darwin.close(fd) }
            let bytes = Array(payload.utf8)
            let sent = bytes.withUnsafeBytes { ptr in
                Darwin.send(fd, ptr.baseAddress, ptr.count, 0)
            }
            if sent == bytes.count {
                var buf = [UInt8](repeating: 0, count: max(4096, bytes.count * 2))
                var received = Data()
                let readDeadline = Date().addingTimeInterval(2.5)
                while received.count < bytes.count && Date() < readDeadline {
                    let n = Darwin.recv(fd, &buf, buf.count, 0)
                    if n > 0 {
                        received.append(contentsOf: buf[0..<n])
                    } else {
                        break
                    }
                }
                return String(decoding: received, as: UTF8.self)
            }
            lastError = "short send"
        } else {
            lastError = String(cString: strerror(errno))
            Darwin.close(fd)
        }
        try await Task.sleep(nanoseconds: 80_000_000)
    }
    throw E2EFailure("TCP echo roundtrip to \(host):\(port) failed: \(lastError)")
}

public func startTCPOccupyingListener() throws -> (fd: Int32, port: Int) {
    let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
    guard fd >= 0 else { throw E2EFailure("socket() failed") }
    var reuse: Int32 = 1
    setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))
    var addr = sockaddr_in()
    addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    addr.sin_family = sa_family_t(AF_INET)
    addr.sin_port = 0
    addr.sin_addr.s_addr = inet_addr("127.0.0.1")
    let b = withUnsafePointer(to: &addr) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
        }
    }
    guard b == 0 else {
        Darwin.close(fd)
        throw E2EFailure("bind() failed")
    }
    guard Darwin.listen(fd, 5) == 0 else {
        Darwin.close(fd)
        throw E2EFailure("listen() failed")
    }
    var len = socklen_t(MemoryLayout<sockaddr_in>.size)
    _ = withUnsafeMutablePointer(to: &addr) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            Darwin.getsockname(fd, $0, &len)
        }
    }
    return (fd, Int(UInt16(bigEndian: addr.sin_port)))
}

@MainActor
public func ensureAppKitInitialized() {
    let app = NSApplication.shared
    app.setActivationPolicy(.prohibited)
}

@MainActor
public func pumpMainRunLoop(seconds: TimeInterval = 0.05) {
    RunLoop.main.run(until: Date().addingTimeInterval(seconds))
}

@MainActor
public func hostSwiftUIViewInWindow<V: View>(
    _ view: V,
    width: CGFloat,
    height: CGFloat
) -> (window: NSWindow, hostingView: NSHostingView<V>) {
    ensureAppKitInitialized()
    let window = NSWindow(
        contentRect: NSRect(x: -5000, y: -5000, width: width, height: height),
        styleMask: [.titled, .closable, .resizable, .fullSizeContentView],
        backing: .buffered,
        defer: false
    )
    window.isReleasedWhenClosed = false
    window.titlebarAppearsTransparent = true
    window.titleVisibility = .hidden
    let hosting = NSHostingView(rootView: view)
    hosting.frame = NSRect(x: 0, y: 0, width: width, height: height)
    window.contentView = hosting
    window.layoutIfNeeded()
    hosting.layoutSubtreeIfNeeded()
    pumpMainRunLoop(seconds: 0.08)
    return (window, hosting)
}

@MainActor
public func findSubview<T: NSView>(ofType type: T.Type, in root: NSView) -> T? {
    if let match = root as? T {
        return match
    }
    for sub in root.subviews {
        if let found = findSubview(ofType: type, in: sub) {
            return found
        }
    }
    return nil
}

@MainActor
public func collectAccessibilityIdentifiers(in root: NSView) -> Set<String> {
    var ids = Set<String>()
    func visitView(_ view: NSView) {
        let aid = view.accessibilityIdentifier()
        if !aid.isEmpty {
            ids.insert(aid)
        }
        if let children = view.accessibilityChildren() {
            for child in children {
                if let elem = child as? NSAccessibilityElement,
                   let cid = elem.accessibilityIdentifier(),
                   !cid.isEmpty {
                    ids.insert(cid)
                } else if let childView = child as? NSView {
                    let cid = childView.accessibilityIdentifier()
                    if !cid.isEmpty {
                        ids.insert(cid)
                    }
                }
            }
        }
        for sub in view.subviews {
            visitView(sub)
        }
    }
    visitView(root)
    return ids
}

@MainActor
public func assertHostedViewFits<V: View>(
    _ view: V,
    width: CGFloat,
    height: CGFloat,
    checkAccessibilityIDs: [String] = [],
    label: String = "View"
) throws {
    let (win, hosting) = hostSwiftUIViewInWindow(view, width: width, height: height)
    defer { win.close() }
    hosting.sizingOptions = [.minSize, .intrinsicContentSize]
    win.layoutIfNeeded()
    hosting.layoutSubtreeIfNeeded()
    pumpMainRunLoop(seconds: 0.08)

    let fit = hosting.fittingSize
    try check(
        fit.width > 0 && fit.height > 0 && !fit.width.isNaN && !fit.height.isNaN,
        "\(label) fittingSize invalid: \(fit)"
    )
    try check(
        hosting.frame.width > 0 && hosting.frame.height > 0,
        "\(label) hosting frame empty: \(hosting.frame)"
    )
    try check(
        hosting.frame.width <= width + 0.5,
        "\(label) horizontal overflow at \(width)x\(height): hosting.frame.width=\(hosting.frame.width) (fittingSize=\(fit))"
    )

    func checkSubviews(in parent: NSView) throws {
        for sub in parent.subviews {
            if sub.isHidden || sub.isHiddenOrHasHiddenAncestor { continue }
            let b = sub.bounds
            try check(
                !b.origin.x.isNaN && !b.origin.y.isNaN && !b.size.width.isNaN && !b.size.height.isNaN,
                "\(label) NaN subview bounds in \(type(of: sub))"
            )
            let isControl = (sub is NSButton) || (sub is NSTextField) || (sub is NSScrollView) || (sub is TermFlowSwiftTermView) || (sub is NSSplitView)
            if isControl && b.width > 0 && b.height > 0 {
                let converted = sub.convert(b, to: hosting)
                try check(
                    converted.minX >= -1.5 && converted.maxX <= width + 1.5,
                    "\(label) control \(type(of: sub)) overflows \(width)pt: \(converted)"
                )
            }
            if sub is NSScrollView || sub is TermFlowSwiftTermView {
                continue
            }
            try checkSubviews(in: sub)
        }
    }
    try checkSubviews(in: hosting)

    if !checkAccessibilityIDs.isEmpty {
        let foundIDs = collectAccessibilityIdentifiers(in: hosting)
        for req in checkAccessibilityIDs {
            try check(foundIDs.contains(req), "\(label) missing accessibilityIdentifier '\(req)' (found: \(foundIDs.sorted()))")
        }
    }
}

@MainActor
public func dispatchKeyEvent(
    window: NSWindow,
    keyCode: UInt16,
    characters: String,
    modifiers: NSEvent.ModifierFlags = []
) throws {
    window.makeKey()
    guard let event = NSEvent.keyEvent(
        with: .keyDown,
        location: NSPoint(x: 10, y: 10),
        modifierFlags: modifiers,
        timestamp: ProcessInfo.processInfo.systemUptime,
        windowNumber: window.windowNumber,
        context: nil,
        characters: characters,
        charactersIgnoringModifiers: characters,
        isARepeat: false,
        keyCode: keyCode
    ) else {
        throw E2EFailure("Failed to construct NSEvent keyDown for keyCode=\(keyCode)")
    }
    window.sendEvent(event)
    pumpMainRunLoop(seconds: 0.08)
}

public func authorizeKeyOnSSHD(_ pubKeyContent: String, sshdEnv: SSHDEnv) throws {
    let stateDir = URL(fileURLWithPath: sshdEnv.client_key_path).deletingLastPathComponent()
    let authKeysURL = stateDir.appendingPathComponent("authorized_keys", isDirectory: false)
    var existing = (try? String(contentsOf: authKeysURL, encoding: .utf8)) ?? ""
    if !existing.isEmpty && !existing.hasSuffix("\n") {
        existing.append("\n")
    }
    existing.append(pubKeyContent.trimmingCharacters(in: .whitespacesAndNewlines) + "\n")
    try existing.write(to: authKeysURL, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: authKeysURL.path)
}
