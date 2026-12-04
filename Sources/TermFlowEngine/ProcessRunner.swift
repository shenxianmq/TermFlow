import Darwin
import Dispatch
import Foundation

struct ProcessExecutionResult: Sendable {
    let exitCode: Int32
    let stdout: Data
    let stderr: Data
    let outputTruncated: Bool

    init(exitCode: Int32, stdout: Data, stderr: Data, outputTruncated: Bool = false) {
        self.exitCode = exitCode
        self.stdout = stdout
        self.stderr = stderr
        self.outputTruncated = outputTruncated
    }

    var stdoutString: String {
        String(data: stdout, encoding: .utf8) ?? String(decoding: stdout, as: UTF8.self)
    }

    var stderrString: String {
        String(data: stderr, encoding: .utf8) ?? String(decoding: stderr, as: UTF8.self)
    }
}

private final class LockedDataBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private let maxBytes: Int
    private var data = Data()
    private var truncated = false

    init(maxBytes: Int) {
        self.maxBytes = max(1, maxBytes)
    }

    /// Appends chunk up to `maxBytes`. Returns `true` if this append crossed the limit.
    @discardableResult
    func append(_ bytes: UnsafeRawBufferPointer) -> Bool {
        guard !bytes.isEmpty else { return false }
        lock.lock()
        defer { lock.unlock() }

        let remaining = maxBytes - data.count
        if remaining <= 0 {
            let firstHit = !truncated
            truncated = true
            return firstHit
        }

        if bytes.count <= remaining {
            if let base = bytes.baseAddress {
                data.append(base.assumingMemoryBound(to: UInt8.self), count: bytes.count)
            }
            return false
        } else {
            if let base = bytes.baseAddress {
                data.append(base.assumingMemoryBound(to: UInt8.self), count: remaining)
            }
            let firstHit = !truncated
            truncated = true
            return firstHit
        }
    }

    func snapshot() -> (data: Data, truncated: Bool) {
        lock.lock()
        let copy = (data, truncated)
        lock.unlock()
        return copy
    }
}

private final class ProcessRunState: @unchecked Sendable {
    private let lock = NSLock()
    private var process: Process?
    private var isFinished = false
    private var wasCancelled = false
    private var didTimeout = false
    private var didExceedOutputLimit = false
    private var timeoutWorkItem: DispatchWorkItem?
    private var killEscalationItem: DispatchWorkItem?
    private var continuation: CheckedContinuation<ProcessExecutionResult, Error>?

    func attachContinuation(_ cont: CheckedContinuation<ProcessExecutionResult, Error>) {
        lock.lock()
        self.continuation = cont
        lock.unlock()
    }

    func registerProcessAndCheckCancel(_ proc: Process) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if isFinished { return false }
        self.process = proc
        return wasCancelled
    }

    func isCancelledBeforeLaunch() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return wasCancelled
    }

    func setTimeoutWorkItem(_ item: DispatchWorkItem) -> Bool {
        lock.lock()
        if isFinished {
            lock.unlock()
            item.cancel()
            return false
        }
        self.timeoutWorkItem = item
        lock.unlock()
        return true
    }

    func cancelFromTask() {
        lock.lock()
        if isFinished {
            lock.unlock()
            return
        }
        wasCancelled = true
        let proc = process
        lock.unlock()

        if let proc {
            terminateWithEscalation(proc)
        }
    }

    func triggerTimeout() {
        lock.lock()
        if isFinished {
            lock.unlock()
            return
        }
        didTimeout = true
        let proc = process
        lock.unlock()

        if let proc {
            terminateWithEscalation(proc)
        }
    }

    func triggerOutputLimitExceeded() {
        lock.lock()
        if isFinished {
            lock.unlock()
            return
        }
        didExceedOutputLimit = true
        let proc = process
        lock.unlock()

        if let proc {
            terminateWithEscalation(proc)
        }
    }

    func flags() -> (wasCancelled: Bool, didTimeout: Bool, didExceedOutputLimit: Bool) {
        lock.lock()
        defer { lock.unlock() }
        return (wasCancelled, didTimeout, didExceedOutputLimit)
    }

    func finish(with result: Result<ProcessExecutionResult, Error>) {
        lock.lock()
        if isFinished {
            lock.unlock()
            return
        }
        isFinished = true
        let cont = continuation
        continuation = nil
        let timeoutItem = timeoutWorkItem
        timeoutWorkItem = nil
        let killItem = killEscalationItem
        killEscalationItem = nil
        process = nil
        lock.unlock()

        timeoutItem?.cancel()
        killItem?.cancel()
        cont?.resume(with: result)
    }

    private func terminateWithEscalation(_ proc: Process) {
        let pid = proc.processIdentifier
        if proc.isRunning {
            proc.terminate()
            if pid > 0 {
                let item = DispatchWorkItem { [weak self] in
                    guard let self else { return }
                    self.lock.lock()
                    let stillActive = !self.isFinished
                    self.lock.unlock()
                    if stillActive && proc.isRunning {
                        _ = Darwin.kill(pid, SIGKILL)
                    }
                }
                lock.lock()
                if !isFinished {
                    killEscalationItem?.cancel()
                    killEscalationItem = item
                    lock.unlock()
                    DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + .milliseconds(200), execute: item)
                } else {
                    lock.unlock()
                }
            }
        }
    }
}

enum ProcessRunner {
    static func run(
        executablePath: String,
        arguments: [String],
        environment: [String: String]? = nil,
        stdinData: Data? = nil,
        workingDirectory: URL? = nil,
        timeout: TimeInterval? = 30,
        maxOutputBytes: Int = 16 * 1024 * 1024,
        onStdoutChunk: (@Sendable (Data) -> Void)? = nil
    ) async throws -> ProcessExecutionResult {
        try Task.checkCancellation()

        let state = ProcessRunState()

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                state.attachContinuation(continuation)

                if state.isCancelledBeforeLaunch() || Task.isCancelled {
                    state.finish(with: .failure(CancellationError()))
                    return
                }

                let readQueue = DispatchQueue(label: "com.termflow.engine.process.io", qos: .userInitiated)
                let process = Process()
                process.executableURL = URL(fileURLWithPath: executablePath)
                process.arguments = arguments
                if let environment {
                    process.environment = environment
                }
                if let workingDirectory {
                    process.currentDirectoryURL = workingDirectory
                }

                let stdoutPipe = Pipe()
                let stderrPipe = Pipe()
                process.standardOutput = stdoutPipe
                process.standardError = stderrPipe

                let stdinPipe: Pipe?
                if stdinData != nil {
                    let pipe = Pipe()
                    process.standardInput = pipe
                    stdinPipe = pipe
                } else {
                    process.standardInput = FileHandle.nullDevice
                    stdinPipe = nil
                }

                let stdoutBuffer = LockedDataBuffer(maxBytes: maxOutputBytes)
                let stderrBuffer = LockedDataBuffer(maxBytes: maxOutputBytes)
                let eofGroup = DispatchGroup()

                let outReadHandle = stdoutPipe.fileHandleForReading
                let errReadHandle = stderrPipe.fileHandleForReading
                let outFD = outReadHandle.fileDescriptor
                let errFD = errReadHandle.fileDescriptor
                setNonBlocking(outFD)
                setNonBlocking(errFD)

                eofGroup.enter()
                let outSource = DispatchSource.makeReadSource(fileDescriptor: outFD, queue: readQueue)
                outSource.setEventHandler {
                    drainPipeFD(outFD, into: stdoutBuffer, source: outSource, state: state, onChunk: onStdoutChunk)
                }
                outSource.setCancelHandler {
                    try? outReadHandle.close()
                    eofGroup.leave()
                }

                eofGroup.enter()
                let errSource = DispatchSource.makeReadSource(fileDescriptor: errFD, queue: readQueue)
                errSource.setEventHandler {
                    drainPipeFD(errFD, into: stderrBuffer, source: errSource, state: state)
                }
                errSource.setCancelHandler {
                    try? errReadHandle.close()
                    eofGroup.leave()
                }

                outSource.resume()
                errSource.resume()

                process.terminationHandler = { proc in
                    let exitCode = proc.terminationStatus

                    // Wait briefly for natural stdout/stderr EOF; force-close after 150ms if a grandchild
                    // inherited the pipe write end and stayed open.
                    let forceDrainWork = DispatchWorkItem {
                        outSource.cancel()
                        errSource.cancel()
                    }
                    readQueue.asyncAfter(deadline: .now() + .milliseconds(150), execute: forceDrainWork)

                    eofGroup.notify(queue: readQueue) {
                        forceDrainWork.cancel()
                        let flags = state.flags()
                        let outSnap = stdoutBuffer.snapshot()
                        let errSnap = stderrBuffer.snapshot()

                        if flags.wasCancelled {
                            state.finish(with: .failure(CancellationError()))
                            return
                        }
                        if flags.didTimeout {
                            let timeoutLabel = timeout.map { String(format: "%.1fs", $0) } ?? "timeout"
                            state.finish(
                                with: .failure(
                                    TermFlowEngineError.processFailed(
                                        command: executablePath,
                                        exitCode: exitCode,
                                        stderr: "Process timed out after \(timeoutLabel)"
                                    )
                                )
                            )
                            return
                        }
                        if flags.didExceedOutputLimit {
                            state.finish(
                                with: .failure(
                                    TermFlowEngineError.processFailed(
                                        command: executablePath,
                                        exitCode: exitCode,
                                        stderr: "Process output exceeded limit of \(maxOutputBytes) bytes"
                                    )
                                )
                            )
                            return
                        }

                        let result = ProcessExecutionResult(
                            exitCode: exitCode,
                            stdout: outSnap.data,
                            stderr: errSnap.data,
                            outputTruncated: outSnap.truncated || errSnap.truncated
                        )
                        state.finish(with: .success(result))
                    }
                }

                if state.isCancelledBeforeLaunch() || Task.isCancelled {
                    try? stdoutPipe.fileHandleForWriting.close()
                    try? stderrPipe.fileHandleForWriting.close()
                    if let stdinPipe {
                        try? stdinPipe.fileHandleForWriting.close()
                    }
                    outSource.cancel()
                    errSource.cancel()
                    state.finish(with: .failure(CancellationError()))
                    return
                }

                do {
                    try process.run()
                } catch {
                    try? stdoutPipe.fileHandleForWriting.close()
                    try? stderrPipe.fileHandleForWriting.close()
                    if let stdinPipe {
                        try? stdinPipe.fileHandleForWriting.close()
                    }
                    outSource.cancel()
                    errSource.cancel()
                    state.finish(with: .failure(error))
                    return
                }

                // Close parent-side write ends of stdout/stderr pipes if still open so EOF triggers reliably.
                try? stdoutPipe.fileHandleForWriting.close()
                try? stderrPipe.fileHandleForWriting.close()

                let cancelledDuringLaunch = state.registerProcessAndCheckCancel(process)
                if cancelledDuringLaunch || Task.isCancelled {
                    state.cancelFromTask()
                }

                if let timeout, timeout > 0 {
                    let timeoutItem = DispatchWorkItem {
                        state.triggerTimeout()
                    }
                    if state.setTimeoutWorkItem(timeoutItem) {
                        DispatchQueue.global(qos: .utility).asyncAfter(
                            deadline: .now() + timeout,
                            execute: timeoutItem
                        )
                    }
                }

                if let stdinPipe, let stdinData {
                    DispatchQueue.global(qos: .utility).async {
                        let writeHandle = stdinPipe.fileHandleForWriting
                        let writeFD = writeHandle.fileDescriptor
                        if writeFD >= 0 {
                            _ = fcntl(writeFD, F_SETNOSIGPIPE, 1)
                        }
                        do {
                            try writeHandle.write(contentsOf: stdinData)
                        } catch {
                            // Child may exit early before consuming all stdin; reap normally.
                        }
                        try? writeHandle.close()
                    }
                }
            }
        } onCancel: {
            state.cancelFromTask()
        }
    }

    private static func setNonBlocking(_ fd: Int32) {
        guard fd >= 0 else { return }
        let flags = fcntl(fd, F_GETFL, 0)
        if flags >= 0 {
            _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        }
    }

    private static func drainPipeFD(
        _ fd: Int32,
        into buffer: LockedDataBuffer,
        source: DispatchSourceRead,
        state: ProcessRunState,
        onChunk: (@Sendable (Data) -> Void)? = nil
    ) {
        var chunk = [UInt8](repeating: 0, count: 16384)
        while true {
            let n = chunk.withUnsafeMutableBytes { rawBuf -> Int in
                guard let base = rawBuf.baseAddress else { return 0 }
                return Darwin.read(fd, base, rawBuf.count)
            }
            if n > 0 {
                if let onChunk {
                    onChunk(Data(chunk.prefix(n)))
                }
                let hitLimit = chunk.withUnsafeBytes { rawBuf in
                    buffer.append(UnsafeRawBufferPointer(start: rawBuf.baseAddress, count: n))
                }
                if hitLimit {
                    state.triggerOutputLimitExceeded()
                    source.cancel()
                    return
                }
            } else if n == 0 {
                source.cancel()
                return
            } else {
                let err = errno
                if err == EINTR {
                    continue
                }
                if err == EAGAIN || err == EWOULDBLOCK {
                    return
                }
                source.cancel()
                return
            }
        }
    }
}
