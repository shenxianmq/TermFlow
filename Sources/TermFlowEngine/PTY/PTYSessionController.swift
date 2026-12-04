import Darwin
import Dispatch
import Foundation

public final class PTYSessionController: @unchecked Sendable {
    private final class ManagedFD: @unchecked Sendable {
        let fd: Int32
        private let lock = NSLock()
        private var refCount: Int
        private var closed = false

        init(fd: Int32, initialRefCount: Int = 1) {
            self.fd = fd
            self.refCount = initialRefCount
        }

        func retain() -> Bool {
            lock.lock()
            defer { lock.unlock() }
            guard !closed, refCount > 0 else { return false }
            refCount += 1
            return true
        }

        func release() {
            var shouldClose = false
            lock.lock()
            if !closed && refCount > 0 {
                refCount -= 1
                if refCount == 0 {
                    closed = true
                    shouldClose = true
                }
            }
            lock.unlock()
            if shouldClose && fd >= 0 {
                Darwin.close(fd)
            }
        }
    }

    private enum ReapOutcome {
        case reaped(Int32)
        case stillAlive
        case alreadyReapedOrMissing
    }

    private let lock = NSLock()
    private let ioQueue = DispatchQueue(label: "com.termflow.engine.pty.io", qos: .userInteractive)
    private let writeQueue = DispatchQueue(label: "com.termflow.engine.pty.write", qos: .userInteractive)

    private var masterFD: Int32 = -1
    private var activeManagedFD: ManagedFD?
    private var _childPID: pid_t = -1
    private var _isRunning = false
    private var hasNotifiedExit = false
    private var hasReapedChild = false
    private var sessionGeneration: UInt64 = 0

    private var readSource: DispatchSourceRead?
    private var processSource: DispatchSourceProcess?

    private var _onOutput: (@Sendable (Data) -> Void)?
    private var _onExit: (@Sendable (Int32) -> Void)?

    public var onOutput: (@Sendable (Data) -> Void)? {
        get {
            lock.lock()
            defer { lock.unlock() }
            return _onOutput
        }
        set {
            lock.lock()
            _onOutput = newValue
            lock.unlock()
        }
    }

    public var onExit: (@Sendable (Int32) -> Void)? {
        get {
            lock.lock()
            defer { lock.unlock() }
            return _onExit
        }
        set {
            lock.lock()
            _onExit = newValue
            lock.unlock()
        }
    }

    public var isRunning: Bool {
        lock.lock()
        defer { lock.unlock() }
        return _isRunning
    }

    public var childPID: pid_t? {
        lock.lock()
        defer { lock.unlock() }
        return _childPID > 0 ? _childPID : nil
    }

    public init() {}

    deinit {
        terminate()
    }

    public func start(
        executable: String,
        arguments: [String] = [],
        environment: [String: String] = [:],
        workingDirectory: String? = nil,
        cols: UInt16 = 80,
        rows: UInt16 = 24
    ) throws {
        lock.lock()
        if _isRunning {
            lock.unlock()
            throw TermFlowEngineError.ptyError("PTY session is already running")
        }
        hasNotifiedExit = false
        hasReapedChild = false
        lock.unlock()

        guard FileManager.default.isExecutableFile(atPath: executable) else {
            throw TermFlowEngineError.ptyError("Executable not found or not executable: \(executable)")
        }

        // Prepare all C strings before forkpty() for async-signal safety in child process.
        let cExec = strdup(executable)
        let cWorkDir: UnsafeMutablePointer<CChar>? = workingDirectory.flatMap {
            $0.isEmpty ? nil : strdup(NSString(string: $0).expandingTildeInPath)
        }

        var argvList: [UnsafeMutablePointer<CChar>?] = [strdup(executable)]
        for arg in arguments {
            argvList.append(strdup(arg))
        }
        argvList.append(nil)

        var mergedEnv = environment.isEmpty ? ProcessInfo.processInfo.environment : environment
        if mergedEnv["TERM"] == nil {
            mergedEnv["TERM"] = "xterm-256color"
        }
        var envpList: [UnsafeMutablePointer<CChar>?] = mergedEnv.map { key, value in
            strdup("\(key)=\(value)")
        }
        envpList.append(nil)

        defer {
            if let cExec { free(cExec) }
            if let cWorkDir { free(cWorkDir) }
            for ptr in argvList where ptr != nil { free(ptr) }
            for ptr in envpList where ptr != nil { free(ptr) }
        }

        var winSize = winsize(
            ws_row: rows > 0 ? rows : 24,
            ws_col: cols > 0 ? cols : 80,
            ws_xpixel: 0,
            ws_ypixel: 0
        )

        var fd: Int32 = -1
        let pid = forkpty(&fd, nil, nil, &winSize)

        if pid < 0 {
            let errStr = String(cString: strerror(errno))
            throw TermFlowEngineError.ptyError("forkpty failed: \(errStr)")
        }

        if pid == 0 {
            // Child process: async-signal-safe POSIX calls only.
            if let cWorkDir {
                _ = chdir(cWorkDir)
            }
            var emptySet = sigset_t()
            sigemptyset(&emptySet)
            _ = sigprocmask(SIG_SETMASK, &emptySet, nil)
            signal(SIGPIPE, SIG_DFL)
            signal(SIGINT, SIG_DFL)
            signal(SIGTERM, SIG_DFL)
            signal(SIGHUP, SIG_DFL)
            signal(SIGWINCH, SIG_DFL)

            argvList.withUnsafeMutableBufferPointer { argvBuf in
                envpList.withUnsafeMutableBufferPointer { envpBuf in
                    _ = execve(cExec, argvBuf.baseAddress, envpBuf.baseAddress)
                }
            }
            _exit(127)
        }

        // Parent process
        let flags = fcntl(fd, F_GETFL)
        if flags >= 0 {
            _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        }
        let fdFlags = fcntl(fd, F_GETFD)
        if fdFlags >= 0 {
            _ = fcntl(fd, F_SETFD, fdFlags | FD_CLOEXEC)
        }

        let managedFD = ManagedFD(fd: fd, initialRefCount: 1)
        lock.lock()
        self.sessionGeneration &+= 1
        let generation = self.sessionGeneration
        self.masterFD = fd
        self.activeManagedFD = managedFD
        self._childPID = pid
        self._isRunning = true
        self.hasReapedChild = false
        lock.unlock()

        setupDispatchSources(fd: fd, managedFD: managedFD, pid: pid, generation: generation)
    }

    public func write(_ text: String) {
        guard !text.isEmpty else { return }
        writeData(Data(text.utf8))
    }

    public func writeData(_ data: Data) {
        guard !data.isEmpty else { return }
        // Run writes on a dedicated writeQueue so EAGAIN backpressure on large pastes
        // never starves PTY read draining on ioQueue.
        writeQueue.async { [weak self] in
            guard let self else { return }
            self.lock.lock()
            let initialFD = self.masterFD
            let managedFD = self.activeManagedFD
            let initialRunning = self._isRunning
            self.lock.unlock()

            guard initialRunning, initialFD >= 0, let managedFD else { return }

            data.withUnsafeBytes { rawBuf in
                guard let base = rawBuf.baseAddress else { return }
                var offset = 0
                let total = rawBuf.count
                var zeroProgressDeadline: Date?

                while offset < total {
                    // Synchronize non-blocking Darwin.write with FD lifetime in rSource cancelHandler.
                    self.lock.lock()
                    let currentFD = self.masterFD
                    let running = self._isRunning
                    let written: Int
                    let err: Int32
                    if running && currentFD == initialFD && currentFD >= 0 {
                        written = Darwin.write(currentFD, base.advanced(by: offset), total - offset)
                        err = errno
                    } else {
                        written = -1
                        err = EBADF
                    }
                    self.lock.unlock()

                    if written > 0 {
                        offset += written
                        zeroProgressDeadline = nil
                    } else if written < 0 {
                        if err == EINTR {
                            continue
                        }
                        if err == EAGAIN || err == EWOULDBLOCK {
                            let deadline = zeroProgressDeadline ?? Date().addingTimeInterval(15.0)
                            zeroProgressDeadline = deadline
                            if Date() >= deadline {
                                break
                            }
                            guard managedFD.retain() else {
                                break
                            }
                            var pfd = pollfd(fd: initialFD, events: Int16(POLLOUT), revents: 0)
                            let pollRC = Darwin.poll(&pfd, 1, 50)
                            managedFD.release()
                            if pollRC > 0 && (pfd.revents & Int16(POLLHUP | POLLERR | POLLNVAL)) != 0 {
                                break
                            }
                            if pollRC < 0 && errno != EINTR {
                                break
                            }
                            continue
                        }
                        break
                    } else {
                        break
                    }
                }
            }
        }
    }

    public func resize(cols: UInt16, rows: UInt16) {
        guard cols > 0, rows > 0 else { return }
        lock.lock()
        let fd = masterFD
        let pid = _childPID
        let running = _isRunning
        if running && fd >= 0 {
            var ws = winsize(ws_row: rows, ws_col: cols, ws_xpixel: 0, ws_ypixel: 0)
            _ = ioctl(fd, TIOCSWINSZ, &ws)
        }
        if running && !hasReapedChild && pid > 0 {
            _ = Darwin.kill(-pid, SIGWINCH)
            _ = Darwin.kill(pid, SIGWINCH)
        }
        lock.unlock()
    }

    public func terminate() {
        lock.lock()
        let pid = _childPID
        let generation = sessionGeneration
        let alreadyReaped = hasReapedChild
        let rSource = readSource
        let pSource = processSource
        readSource = nil
        processSource = nil
        masterFD = -1
        activeManagedFD = nil
        _childPID = -1
        _isRunning = false

        let exitHandler: (@Sendable (Int32) -> Void)?
        if pid > 0 && !hasNotifiedExit {
            hasNotifiedExit = true
            exitHandler = _onExit
        } else {
            exitHandler = nil
        }
        _onOutput = nil
        _onExit = nil
        lock.unlock()

        // FD is closed atomically via ManagedFD refcount once rSource.cancelHandler and any active poll() complete.
        rSource?.cancel()
        pSource?.cancel()

        guard pid > 0 else { return }

        if !alreadyReaped {
            _ = Darwin.kill(-pid, SIGHUP)
            _ = Darwin.kill(pid, SIGHUP)
            _ = Darwin.kill(pid, SIGTERM)
        }

        // Attempt a fast non-blocking reap first; if still running, reap on a background utility queue
        // with bounded SIGKILL escalation so terminate() never blocks the caller indefinitely.
        switch tryReapChildNonBlocking(pid: pid, generation: generation) {
        case .reaped(let code):
            exitHandler?(code)
            return
        case .alreadyReapedOrMissing:
            exitHandler?(0)
            return
        case .stillAlive:
            break
        }

        DispatchQueue.global(qos: .utility).async { [weak self] in
            var finalCode: Int32 = 0
            var reaped = false
            for _ in 0..<15 {
                let outcome = self?.tryReapChildNonBlocking(pid: pid, generation: generation) ?? .alreadyReapedOrMissing
                switch outcome {
                case .reaped(let code):
                    finalCode = code
                    reaped = true
                case .alreadyReapedOrMissing:
                    reaped = true
                case .stillAlive:
                    break
                }
                if reaped { break }
                usleep(10_000)
            }

            if !reaped {
                var shouldKill = false
                if let self {
                    self.lock.lock()
                    shouldKill = (self.sessionGeneration == generation && !self.hasReapedChild)
                    self.lock.unlock()
                }
                if shouldKill {
                    _ = Darwin.kill(-pid, SIGKILL)
                    _ = Darwin.kill(pid, SIGKILL)
                }
                for _ in 0..<50 {
                    let outcome = self?.tryReapChildNonBlocking(pid: pid, generation: generation) ?? .alreadyReapedOrMissing
                    switch outcome {
                    case .reaped(let code):
                        finalCode = code
                        reaped = true
                    case .alreadyReapedOrMissing:
                        reaped = true
                    case .stillAlive:
                        break
                    }
                    if reaped { break }
                    usleep(10_000)
                }
            }
            exitHandler?(finalCode)
        }
    }

    // MARK: - Private

    private func setupDispatchSources(fd: Int32, managedFD: ManagedFD, pid: pid_t, generation: UInt64) {
        let rSource = DispatchSource.makeReadSource(fileDescriptor: fd, queue: ioQueue)
        rSource.setEventHandler { [weak self] in
            self?.drainMasterFD(fd: fd)
        }
        rSource.setCancelHandler { [weak self] in
            // Single authoritative release site prevents double-close and write/poll-after-close races.
            if let self {
                self.lock.lock()
                if self.masterFD == fd {
                    self.masterFD = -1
                    self.activeManagedFD = nil
                }
                self.lock.unlock()
            }
            managedFD.release()
        }

        let pSource = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: ioQueue)
        pSource.setEventHandler { [weak self] in
            self?.handleProcessExit(pid: pid, generation: generation)
        }

        lock.lock()
        self.readSource = rSource
        self.processSource = pSource
        lock.unlock()

        rSource.resume()
        pSource.resume()
    }

    private func drainMasterFD(fd: Int32) {
        lock.lock()
        let activeFD = masterFD
        lock.unlock()
        guard activeFD == fd, fd >= 0 else { return }

        var buffer = [UInt8](repeating: 0, count: 16384)
        while true {
            let n = Darwin.read(fd, &buffer, buffer.count)
            if n > 0 {
                let data = Data(bytes: buffer, count: n)
                let handler = onOutput
                handler?(data)
            } else if n == 0 {
                // EOF
                reapIfPossible()
                break
            } else {
                let err = errno
                if err == EINTR {
                    continue
                }
                if err == EAGAIN || err == EWOULDBLOCK {
                    break
                }
                // EIO on macOS indicates slave PTY closed
                reapIfPossible()
                break
            }
        }
    }

    private func tryReapChildNonBlocking(pid: pid_t, generation: UInt64) -> ReapOutcome {
        lock.lock()
        defer { lock.unlock() }
        guard pid > 0, sessionGeneration == generation, !hasReapedChild else {
            return .alreadyReapedOrMissing
        }
        var status: Int32 = 0
        let res = waitpid(pid, &status, WNOHANG)
        if res == pid {
            hasReapedChild = true
            return .reaped(Self.decodeExitStatus(status))
        }
        if res < 0 {
            hasReapedChild = true
            return .alreadyReapedOrMissing
        }
        return .stillAlive
    }

    private func handleProcessExit(pid: pid_t, generation: UInt64) {
        // Drain any remaining buffered output from PTY before closing.
        lock.lock()
        let fd = masterFD
        lock.unlock()
        if fd >= 0 {
            drainMasterFD(fd: fd)
        }

        var exitCode: Int32 = 0
        switch tryReapChildNonBlocking(pid: pid, generation: generation) {
        case .reaped(let code):
            exitCode = code
        case .alreadyReapedOrMissing:
            exitCode = 0
        case .stillAlive:
            for _ in 0..<50 {
                usleep(2_000)
                let outcome = tryReapChildNonBlocking(pid: pid, generation: generation)
                if case .reaped(let code) = outcome {
                    exitCode = code
                    break
                }
                if case .alreadyReapedOrMissing = outcome {
                    break
                }
            }
        }

        finishSession(exitCode: exitCode, generation: generation)
    }

    private func reapIfPossible() {
        lock.lock()
        let pid = _childPID
        let generation = sessionGeneration
        lock.unlock()
        guard pid > 0 else { return }

        if case .reaped(let code) = tryReapChildNonBlocking(pid: pid, generation: generation) {
            finishSession(exitCode: code, generation: generation)
        }
    }

    private func finishSession(exitCode: Int32, generation: UInt64) {
        lock.lock()
        guard sessionGeneration == generation else {
            lock.unlock()
            return
        }
        let rSource = readSource
        let pSource = processSource
        readSource = nil
        processSource = nil
        masterFD = -1
        activeManagedFD = nil
        _childPID = -1
        _isRunning = false
        lock.unlock()

        rSource?.cancel()
        pSource?.cancel()
        notifyExitIfNeeded(exitCode: exitCode, generation: generation)
    }

    private func notifyExitIfNeeded(exitCode: Int32, generation: UInt64) {
        lock.lock()
        if sessionGeneration != generation || hasNotifiedExit {
            _onOutput = nil
            _onExit = nil
            lock.unlock()
            return
        }
        hasNotifiedExit = true
        let handler = _onExit
        _onOutput = nil
        _onExit = nil
        lock.unlock()

        handler?(exitCode)
    }

    private static func decodeExitStatus(_ status: Int32) -> Int32 {
        let sig = status & 0x7f
        if sig == 0 {
            return (status >> 8) & 0xff
        }
        return 128 + sig
    }
}
