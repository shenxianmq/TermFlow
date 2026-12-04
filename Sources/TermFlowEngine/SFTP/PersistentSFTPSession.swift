import CryptoKit
import Darwin
import Foundation
import TermFlowCore

/// Persistent interactive `/usr/bin/sftp -b -` worker scoped to a single SSH terminal pane.
///
/// Reuses one long-lived SFTP channel per pane (avoiding per-directory process spawn, SSH handshake,
/// `sftp-server` startup, and repeated Keychain lookups) so uncached remote directory completions
/// complete in a single SFTP RTT (~30-60ms).
///
/// Security & Safety invariants:
/// - Immediately scrubs ephemeral AskPass secrets from disk as soon as the initial `pwd` handshake succeeds.
/// - Concurrently drains `stderr` via a non-blocking readability handler to prevent 64KB OS pipe deadlocks.
/// - Never invokes `cd` inside the persistent `sftp` process, so a failed `-ls` never mutates remote cwd.
public final class PersistentSFTPSession: @unchecked Sendable {
    private static let handshakePromptLine = "sftp> pwd"
    private static let remoteWorkingDirPrefix = "Remote working directory:"

    private let launchBuilder: any SSHLaunchBuilderProtocol
    private let sftpParser: SFTPClient
    private let queue = DispatchQueue(label: "com.termflow.persistent-sftp-session", qos: .userInitiated)

    // All mutable state below is accessed strictly on `queue` (except `isClosedFlag` atomic guard).
    private var process: Process?
    private var stdinHandle: FileHandle?
    private var stdoutHandle: FileHandle?
    private var stderrHandle: FileHandle?
    private var activeSpec: SSHLaunchSpec?
    private var activeConfigFingerprint: String?
    private var isClosed: Bool = false

    // Synchronized stderr rolling buffer (drained asynchronously from stderr readabilityHandler).
    private let stderrLock = NSLock()
    private var recentStderr = Data()

    // Synchronized stdout buffer + condition variable for blocking reads on `queue` without spinning.
    private let stdoutCondition = NSCondition()
    private var stdoutBuffer = Data()
    private var stdoutEOF = false

    /// Test-only hook allowing unit tests to supply a direct SFTP launch spec (e.g. `-D /usr/libexec/sftp-server`).
    internal var customSpecBuilder: (@Sendable (SSHResolvedConfig) throws -> SSHLaunchSpec)?

    internal var activeWorkerPIDForTesting: Int32? {
        if DispatchQueue.getSpecific(key: Self.queueKey) == true {
            guard let proc = process, proc.isRunning else { return nil }
            return proc.processIdentifier
        }
        return queue.sync {
            guard let proc = process, proc.isRunning else { return nil }
            return proc.processIdentifier
        }
    }

    public init(launchBuilder: any SSHLaunchBuilderProtocol = SSHLaunchBuilder()) {
        self.launchBuilder = launchBuilder
        self.sftpParser = SFTPClient(launchBuilder: launchBuilder)
    }

    deinit {
        closeSynchronously()
    }

    /// Lists entries in `remotePath` (`"."` for remote home, or normalized remote path).
    /// Safe to cancel from Swift concurrency tasks; cancellation does not corrupt the session unless
    /// a read times out, in which case the worker restarts cleanly on the next request.
    public func listDirectory(
        config: SSHResolvedConfig,
        remotePath: String,
        timeout: TimeInterval = 8.0
    ) async throws -> [SFTPEntry] {
        try Task.checkCancellation()
        let cancelFlag = CancelFlag()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                queue.async { [weak self] in
                    guard let self else {
                        continuation.resume(throwing: CancellationError())
                        return
                    }
                    if cancelFlag.isCancelled || self.isClosed {
                        continuation.resume(throwing: CancellationError())
                        return
                    }
                    do {
                        let entries = try self.executeListDirectorySync(
                            config: config,
                            remotePath: remotePath,
                            timeout: timeout
                        )
                        continuation.resume(returning: entries)
                    } catch {
                        continuation.resume(throwing: error)
                    }
                }
            }
        } onCancel: {
            // Do not kill a healthy persistent session on routine task cancellation (e.g. fast typing);
            // skip queued requests that have not started yet, while leaving any live worker warm.
            cancelFlag.cancel()
        }
    }

    private final class CancelFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var cancelled = false

        func cancel() {
            lock.lock()
            cancelled = true
            lock.unlock()
        }

        var isCancelled: Bool {
            lock.lock()
            defer { lock.unlock() }
            return cancelled
        }
    }

    private struct BenignRemoteListingError: Error {
        let underlying: TermFlowEngineError
    }

    /// Gracefully resets the running worker (e.g. on reconnect) while keeping the session reusable.
    public func reset() async {
        await withCheckedContinuation { continuation in
            queue.async { [weak self] in
                self?.teardownProcessLocked()
                continuation.resume()
            }
        }
    }

    /// Gracefully closes the persistent `sftp` process and scrubs any remaining AskPass directory.
    public func close() async {
        await withCheckedContinuation { continuation in
            queue.async { [weak self] in
                self?.closeLocked()
                continuation.resume()
            }
        }
    }

    /// Synchronous teardown for `deinit` and synchronous session shutdown paths.
    public func closeSynchronously() {
        if DispatchQueue.getSpecific(key: Self.queueKey) == true {
            closeLocked()
            return
        }
        queue.sync {
            closeLocked()
        }
    }

    private static let queueKey = DispatchSpecificKey<Bool>()

    // MARK: - Serial Worker Execution (runs on `queue`)

    private func executeListDirectorySync(
        config: SSHResolvedConfig,
        remotePath: String,
        timeout: TimeInterval
    ) throws -> [SFTPEntry] {
        queue.setSpecific(key: Self.queueKey, value: true)
        guard !isClosed else { throw CancellationError() }

        let normalizedBase = sftpParser.normalizeRemotePath(remotePath)
        let lsCommand: String
        if normalizedBase.isEmpty || normalizedBase == "." {
            lsCommand = "-ls -lna"
        } else {
            let quoted = try sftpParser.quoteSFTPArgument(normalizedBase)
            lsCommand = "-ls -lna \(quoted)"
        }

        // Attempt once on warm session (or freshly started session); retry once if a warm session died mid-idle.
        var lastError: Error?
        for attempt in 0..<2 {
            guard !isClosed else { throw CancellationError() }
            let wasAlreadyRunning = (process?.isRunning == true)
            do {
                try ensureConnectedLocked(config: config, timeout: max(timeout, 12.0))
                let rawOutput = try sendAndReadUntilPwdLocked(
                    commandBlock: "\(lsCommand)\npwd\n",
                    timeout: timeout
                )
                let entries = parseDirectoryOutput(rawOutput, normalizedBase: normalizedBase)
                if entries.isEmpty {
                    let errText = readRecentStderr()
                    if Self.isBenignRemoteListingStderr(errText) {
                        throw BenignRemoteListingError(underlying: .sftpError(errText))
                    }
                }
                return entries
            } catch let benign as BenignRemoteListingError {
                throw benign.underlying
            } catch {
                lastError = error
                teardownProcessLocked()
                // Only auto-retry when a previously running session unexpectedly dropped (e.g. idle timeout).
                if !(wasAlreadyRunning && attempt == 0) {
                    throw error
                }
            }
        }

        throw lastError ?? TermFlowEngineError.sftpError("Persistent SFTP listing failed")
    }

    private static func isBenignRemoteListingStderr(_ errText: String) -> Bool {
        errText.localizedCaseInsensitiveContains("Can't ls:")
            || errText.localizedCaseInsensitiveContains("not found")
            || errText.localizedCaseInsensitiveContains("No such file")
            || errText.localizedCaseInsensitiveContains("Permission denied")
            || errText.localizedCaseInsensitiveContains("remote readdir")
    }

    private func ensureConnectedLocked(config: SSHResolvedConfig, timeout: TimeInterval) throws {
        let fingerprint = configFingerprint(config)
        if let proc = process, proc.isRunning, activeConfigFingerprint == fingerprint {
            return
        }

        teardownProcessLocked()
        guard !isClosed else { throw CancellationError() }

        let spec = try makeSFTPSpec(config: config)
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: spec.executablePath)
        proc.arguments = spec.arguments
        proc.environment = spec.environment

        let stdinPipe = Pipe()
        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        proc.standardInput = stdinPipe
        proc.standardOutput = stdoutPipe
        proc.standardError = stderrPipe

        resetPipeBuffers()

        // Concurrent non-blocking stderr drain to prevent 64KB OS pipe buffer deadlock.
        let errReadHandle = stderrPipe.fileHandleForReading
        errReadHandle.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            if data.isEmpty {
                handle.readabilityHandler = nil
                return
            }
            self?.appendStderr(data)
        }

        // Concurrent stdout reader pushing into ring buffer + signaling semaphore.
        let outReadHandle = stdoutPipe.fileHandleForReading
        outReadHandle.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard let self else {
                if data.isEmpty { handle.readabilityHandler = nil }
                return
            }
            if data.isEmpty {
                handle.readabilityHandler = nil
                self.markStdoutEOF()
            } else {
                self.appendStdout(data)
            }
        }

        do {
            try proc.run()
        } catch {
            outReadHandle.readabilityHandler = nil
            errReadHandle.readabilityHandler = nil
            launchBuilder.cleanup(spec)
            throw TermFlowEngineError.processFailed(
                command: "sftp",
                exitCode: -1,
                stderr: error.localizedDescription
            )
        }

        self.process = proc
        self.stdinHandle = stdinPipe.fileHandleForWriting
        self.stdoutHandle = outReadHandle
        self.stderrHandle = errReadHandle
        self.activeSpec = spec
        self.activeConfigFingerprint = fingerprint

        // Verify authentication & SFTP subsystem readiness with a zero-side-effect `pwd` probe.
        do {
            _ = try sendAndReadUntilPwdLocked(commandBlock: "pwd\n", timeout: timeout)
            // Auth confirmed: immediately scrub ephemeral AskPass secrets from disk.
            if let currentSpec = self.activeSpec {
                launchBuilder.cleanup(currentSpec)
                self.activeSpec = nil
            }
        } catch {
            teardownProcessLocked()
            throw error
        }
    }

    private func sendAndReadUntilPwdLocked(commandBlock: String, timeout: TimeInterval) throws -> String {
        guard let stdin = stdinHandle, let proc = process, proc.isRunning else {
            throw TermFlowEngineError.sftpError("Persistent SFTP worker is not running")
        }

        // Discard any leftover bytes from an interrupted earlier read before issuing a new command.
        clearStdoutBuffer()
        clearRecentStderr()

        do {
            try stdin.write(contentsOf: Data(commandBlock.utf8))
        } catch {
            throw TermFlowEngineError.sftpError("Failed to write command to persistent SFTP worker: \(error.localizedDescription)")
        }

        let deadline = CFAbsoluteTimeGetCurrent() + timeout
        var accumulated = Data()

        while true {
            stdoutCondition.lock()
            while stdoutBuffer.isEmpty && !stdoutEOF {
                let remaining = deadline - CFAbsoluteTimeGetCurrent()
                if remaining <= 0 {
                    stdoutCondition.unlock()
                    throw TermFlowEngineError.sftpError("Persistent SFTP request timed out after \(Int(ceil(timeout)))s")
                }
                _ = stdoutCondition.wait(until: Date(timeIntervalSinceNow: min(remaining, 0.25)))
            }
            let chunk = stdoutBuffer
            stdoutBuffer.removeAll(keepingCapacity: true)
            let eof = stdoutEOF
            stdoutCondition.unlock()

            if !chunk.isEmpty {
                accumulated.append(chunk)
                if let completionOffset = findPwdCompletionEndOffset(in: accumulated) {
                    let responseData = accumulated.prefix(completionOffset)
                    return String(decoding: responseData, as: UTF8.self)
                }
            }

            if eof {
                let errText = readRecentStderr()
                throw TermFlowEngineError.sftpError(
                    errText.isEmpty ? "Persistent SFTP worker exited unexpectedly" : errText
                )
            }
        }
    }

    /// Locates the end of the `sftp> pwd\nRemote working directory: ...\n` response terminator.
    private func findPwdCompletionEndOffset(in data: Data) -> Int? {
        guard !data.isEmpty else { return nil }
        let text = String(decoding: data, as: UTF8.self)
        guard let rwdRange = text.range(of: Self.remoteWorkingDirPrefix, options: .backwards) else {
            return nil
        }
        // Verify that the line after `Remote working directory:` is complete (ends with `\n`).
        guard let lineEnd = text[rwdRange.upperBound...].firstIndex(of: "\n") else {
            return nil
        }
        // Confirm `Remote working directory:` starts at the beginning of a line.
        if rwdRange.lowerBound > text.startIndex {
            let prev = text[text.index(before: rwdRange.lowerBound)]
            guard prev == "\n" || prev == "\r" else { return nil }
        }
        let endIdx = text.index(after: lineEnd)
        return text.utf8.distance(from: text.startIndex, to: endIdx)
    }

    private func parseDirectoryOutput(_ rawOutput: String, normalizedBase: String) -> [SFTPEntry] {
        // Strip the trailing `sftp> pwd` / `Remote working directory:` lines before parsing.
        let rawLines = rawOutput.split(separator: "\n", omittingEmptySubsequences: false)
        let hasDotEntry = rawLines.contains { raw in
            let clean = raw.hasSuffix("\r") ? raw.dropLast() : raw
            let trimmed = clean.trimmingCharacters(in: .whitespaces)
            return trimmed.hasSuffix("/.")
                || trimmed.hasSuffix("/..")
                || trimmed.hasSuffix(" .")
                || trimmed.hasSuffix(" ..")
                || trimmed.hasSuffix("\t.")
                || trimmed.hasSuffix("\t..")
        }

        let filteredLines = rawLines
            .filter { line in
                let clean = line.hasSuffix("\r") ? line.dropLast() : line
                if clean.hasPrefix("sftp>") { return false }
                if clean.hasPrefix(Self.remoteWorkingDirPrefix) { return false }
                return true
            }
            .joined(separator: "\n")

        let parsed = sftpParser.parseListing(output: filteredLines, basePath: normalizedBase)

        // If `ls -lna <path>` was invoked on a regular file (not a directory), OpenSSH prints the file's
        // own path (containing `/` or matching `normalizedBase` verbatim without `.`/`..` directory markers).
        let baseLeaf = (normalizedBase as NSString).lastPathComponent
        return parsed.filter { entry in
            guard !entry.name.isEmpty, entry.name != ".", entry.name != ".." else { return false }
            if entry.name.contains("/") { return false }
            if !hasDotEntry && normalizedBase != "." && !normalizedBase.isEmpty {
                if !entry.isDirectory && (entry.name == normalizedBase || entry.name == baseLeaf) {
                    return false
                }
            }
            return true
        }
    }

    private func closeLocked() {
        isClosed = true
        teardownProcessLocked()
    }

    private func teardownProcessLocked() {
        if let out = stdoutHandle {
            out.readabilityHandler = nil
            try? out.close()
        }
        if let err = stderrHandle {
            err.readabilityHandler = nil
            try? err.close()
        }
        if let input = stdinHandle {
            try? input.write(contentsOf: Data("bye\n".utf8))
            try? input.close()
        }
        if let proc = process {
            if proc.isRunning {
                proc.terminate()
                let deadline = CFAbsoluteTimeGetCurrent() + 0.15
                while proc.isRunning && CFAbsoluteTimeGetCurrent() < deadline {
                    usleep(10_000)
                }
                if proc.isRunning {
                    Darwin.kill(proc.processIdentifier, SIGKILL)
                }
            }
        }
        if let spec = activeSpec {
            launchBuilder.cleanup(spec)
        }
        process = nil
        stdinHandle = nil
        stdoutHandle = nil
        stderrHandle = nil
        activeSpec = nil
        activeConfigFingerprint = nil
        markStdoutEOF()
    }

    // MARK: - Thread-Safe Pipe Buffer Helpers

    private func resetPipeBuffers() {
        stdoutCondition.lock()
        stdoutBuffer.removeAll(keepingCapacity: true)
        stdoutEOF = false
        stdoutCondition.unlock()

        stderrLock.lock()
        recentStderr.removeAll(keepingCapacity: true)
        stderrLock.unlock()
    }

    private func clearStdoutBuffer() {
        stdoutCondition.lock()
        stdoutBuffer.removeAll(keepingCapacity: true)
        stdoutCondition.unlock()
    }

    private func appendStdout(_ data: Data) {
        stdoutCondition.lock()
        stdoutBuffer.append(data)
        stdoutCondition.signal()
        stdoutCondition.unlock()
    }

    private func markStdoutEOF() {
        stdoutCondition.lock()
        stdoutEOF = true
        stdoutCondition.broadcast()
        stdoutCondition.unlock()
    }

    private func clearRecentStderr() {
        stderrLock.lock()
        recentStderr.removeAll(keepingCapacity: true)
        stderrLock.unlock()
    }

    private func appendStderr(_ data: Data) {
        stderrLock.lock()
        recentStderr.append(data)
        if recentStderr.count > 4096 {
            recentStderr.removeFirst(recentStderr.count - 4096)
        }
        stderrLock.unlock()
    }

    private func readRecentStderr() -> String {
        stderrLock.lock()
        let copy = recentStderr
        stderrLock.unlock()
        return String(decoding: copy, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func makeSFTPSpec(config: SSHResolvedConfig) throws -> SSHLaunchSpec {
        if let customSpecBuilder {
            return try customSpecBuilder(config)
        }
        if let concrete = launchBuilder as? SSHLaunchBuilder {
            return try concrete.buildSFTPLaunch(config: config, batchFilePath: "-")
        }
        let sshSpec = try launchBuilder.buildSSHLaunch(config: config)
        if sshSpec.executablePath != "/usr/bin/ssh" {
            return sshSpec
        }
        var sftpArgs: [String] = ["-b", "-"]
        var idx = 0
        while idx < sshSpec.arguments.count {
            let arg = sshSpec.arguments[idx]
            if arg == "-p", idx + 1 < sshSpec.arguments.count {
                sftpArgs.append("-P")
                sftpArgs.append(sshSpec.arguments[idx + 1])
                idx += 2
            } else {
                sftpArgs.append(arg)
                idx += 1
            }
        }
        return SSHLaunchSpec(
            executablePath: "/usr/bin/sftp",
            arguments: sftpArgs,
            environment: sshSpec.environment,
            askPassCleanupPath: sshSpec.askPassCleanupPath
        )
    }

    private func configFingerprint(_ config: SSHResolvedConfig) -> String {
        let id = config.endpointIdentity
        let effectiveJump = config.jump ?? config.jumpHost.map { SSHJumpConfig(host: $0) }
        var hasher = SHA256()
        func feed(_ value: String) {
            let bytes = Array(value.utf8)
            var len = UInt64(bytes.count).littleEndian
            withUnsafeBytes(of: &len) { hasher.update(bufferPointer: $0) }
            hasher.update(data: bytes)
        }

        feed(id.hostId.uuidString)
        feed(id.hostname)
        feed(id.port.map(String.init) ?? "")
        feed(id.username)
        feed(id.authMethod.rawValue)
        feed(id.privateKeyPath)
        feed(id.compression ? "1" : "0")
        feed(String(id.keepAliveSeconds))
        feed(config.password ?? "")
        feed(config.passphrase ?? "")

        feed(id.jumpHostId?.uuidString ?? "")
        feed(id.jumpHostname)
        feed(id.jumpPort.map(String.init) ?? "")
        feed(id.jumpUsername)
        feed(id.jumpAuthMethod?.rawValue ?? "")
        feed(id.jumpPrivateKeyPath)
        feed(id.jumpCompression.map { $0 ? "1" : "0" } ?? "")
        feed(effectiveJump.map { String($0.host.keepAliveSeconds) } ?? "")
        feed(effectiveJump?.password ?? "")
        feed(effectiveJump?.passphrase ?? "")

        for key in id.extraSSHOptions.keys.sorted() {
            feed(key)
            feed(id.extraSSHOptions[key] ?? "")
        }

        let digest = hasher.finalize()
        return digest.map { String(format: "%02x", $0) }.joined()
    }
}
