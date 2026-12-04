import Foundation
import TermFlowCore

public final class SSHKeyGenerator: SSHKeyGeneratorProtocol, Sendable {
    public init() {}

    public func generateKeyPair(
        label: String,
        type: String,
        destinationDirectory: URL,
        passphrase: String?
    ) async throws -> SSHKeyEntry {
        let fm = FileManager.default
        try fm.createDirectory(
            at: destinationDirectory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )

        let normalizedType = type.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let keyType: String
        switch normalizedType {
        case "", "ed25519":
            keyType = "ed25519"
        case "rsa":
            keyType = "rsa"
        case "ecdsa":
            keyType = "ecdsa"
        default:
            throw TermFlowEngineError.invalidConfiguration("Unsupported SSH key type: \(type)")
        }

        let baseName = sanitizeFileName(label.isEmpty ? "id_\(keyType)" : label)
        var targetURL = destinationDirectory.appendingPathComponent(baseName)
        if fm.fileExists(atPath: targetURL.path) || fm.fileExists(atPath: targetURL.path + ".pub") {
            let suffix = UUID().uuidString.prefix(6).lowercased()
            targetURL = destinationDirectory.appendingPathComponent("\(baseName)_\(suffix)")
        }

        var args = ["-t", keyType]
        if keyType == "rsa" {
            args.append(contentsOf: ["-b", "4096"])
        }
        args.append(contentsOf: [
            "-C", label.isEmpty ? "termflow" : label,
            "-f", targetURL.path
        ])

        if let passphrase, !passphrase.isEmpty {
            if passphrase.contains("\n") || passphrase.contains("\r") || passphrase.contains("\0") {
                throw TermFlowEngineError.invalidConfiguration("Passphrase cannot contain newline or NUL characters")
            }
            // Avoid exposing non-empty passphrase in process argv; feed interactively over PTY.
            try await runKeygenWithPassphraseViaPTY(arguments: args, passphrase: passphrase)
        } else {
            args.append(contentsOf: ["-N", "", "-q"])
            let result = try await ProcessRunner.run(
                executablePath: "/usr/bin/ssh-keygen",
                arguments: args
            )
            guard result.exitCode == 0 else {
                throw TermFlowEngineError.keyGenerationError(
                    result.stderrString.isEmpty
                        ? "ssh-keygen exited with status \(result.exitCode)"
                        : result.stderrString.trimmingCharacters(in: .whitespacesAndNewlines)
                )
            }
        }

        try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: targetURL.path)
        try? fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: targetURL.path + ".pub")

        let inspection: (publicKey: String, fingerprint: String, keyType: String)
        do {
            inspection = try await inspectPublicKey(at: targetURL.path)
        } catch {
            try? fm.removeItem(at: targetURL)
            try? fm.removeItem(atPath: targetURL.path + ".pub")
            throw error
        }
        return SSHKeyEntry(
            label: label.isEmpty ? targetURL.lastPathComponent : label,
            privateKeyPath: targetURL.path,
            publicKeyContent: inspection.publicKey,
            keyType: inspection.keyType,
            fingerprint: inspection.fingerprint
        )
    }

    public func inspectPublicKey(at privateKeyPath: String) async throws -> (publicKey: String, fingerprint: String, keyType: String) {
        let expandedPath = NSString(string: privateKeyPath).expandingTildeInPath
        let fm = FileManager.default
        let pubPath = expandedPath.hasSuffix(".pub") ? expandedPath : "\(expandedPath).pub"

        let publicKey: String
        let targetForFingerprint: String
        var passphraseProtectedFallback = false

        if fm.fileExists(atPath: pubPath) {
            publicKey = try String(contentsOfFile: pubPath, encoding: .utf8)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            targetForFingerprint = pubPath
        } else if fm.fileExists(atPath: expandedPath) {
            let pubResult = try await ProcessRunner.run(
                executablePath: "/usr/bin/ssh-keygen",
                arguments: ["-y", "-P", "", "-f", expandedPath]
            )
            if pubResult.exitCode == 0 {
                publicKey = pubResult.stdoutString.trimmingCharacters(in: .whitespacesAndNewlines)
                targetForFingerprint = expandedPath
            } else {
                let errStr = pubResult.stderrString.trimmingCharacters(in: .whitespacesAndNewlines)
                if errStr.localizedCaseInsensitiveContains("passphrase")
                    || errStr.localizedCaseInsensitiveContains("bad decrypt") {
                    publicKey = ""
                    targetForFingerprint = expandedPath
                    passphraseProtectedFallback = true
                } else {
                    throw TermFlowEngineError.keyGenerationError(
                        "Unable to extract public key: \(errStr)"
                    )
                }
            }
        } else {
            throw TermFlowEngineError.keyGenerationError("Key file not found at \(expandedPath)")
        }

        let fpResult = try await ProcessRunner.run(
            executablePath: "/usr/bin/ssh-keygen",
            arguments: ["-l", "-f", targetForFingerprint]
        )
        guard fpResult.exitCode == 0 else {
            if passphraseProtectedFallback {
                throw TermFlowEngineError.keyGenerationError(
                    "Private key is passphrase-protected and has no companion .pub file"
                )
            }
            throw TermFlowEngineError.keyGenerationError(
                "Unable to inspect key fingerprint: \(fpResult.stderrString.trimmingCharacters(in: .whitespacesAndNewlines))"
            )
        }

        let parsed = parseFingerprintLine(fpResult.stdoutString, fallbackPublicKey: publicKey)
        return (publicKey: publicKey, fingerprint: parsed.fingerprint, keyType: parsed.keyType)
    }

    // MARK: - Helpers

    private func runKeygenWithPassphraseViaPTY(arguments: [String], passphrase: String) async throws {
        final class KeygenPTYState: @unchecked Sendable {
            private let lock = NSLock()
            private var output = ""
            private var sentFirst = false
            private var sentSecond = false
            private var finished = false
            private var continuation: CheckedContinuation<Void, Error>?
            private var timeoutWork: DispatchWorkItem?

            func attachContinuation(_ cont: CheckedContinuation<Void, Error>, timeoutWork: DispatchWorkItem) {
                lock.lock()
                if finished {
                    lock.unlock()
                    timeoutWork.cancel()
                    return
                }
                self.continuation = cont
                self.timeoutWork = timeoutWork
                lock.unlock()
            }

            func consumeOutput(_ chunk: String) -> Bool {
                lock.lock()
                defer { lock.unlock() }
                output.append(chunk)
                if !sentFirst && output.localizedCaseInsensitiveContains("Enter passphrase") {
                    sentFirst = true
                    return true
                }
                if sentFirst && !sentSecond && output.localizedCaseInsensitiveContains("same passphrase") {
                    sentSecond = true
                    return true
                }
                return false
            }

            func finishWithExit(_ code: Int32) {
                lock.lock()
                guard !finished else {
                    lock.unlock()
                    return
                }
                finished = true
                let cont = continuation
                continuation = nil
                let work = timeoutWork
                timeoutWork = nil
                let errOut = output.trimmingCharacters(in: .whitespacesAndNewlines)
                lock.unlock()

                work?.cancel()
                if code == 0 {
                    cont?.resume(returning: ())
                } else {
                    let message = errOut.isEmpty ? "ssh-keygen exited with status \(code)" : errOut
                    cont?.resume(throwing: TermFlowEngineError.keyGenerationError(message))
                }
            }

            func finishWithError(_ error: Error) {
                lock.lock()
                guard !finished else {
                    lock.unlock()
                    return
                }
                finished = true
                let cont = continuation
                continuation = nil
                let work = timeoutWork
                timeoutWork = nil
                lock.unlock()

                work?.cancel()
                cont?.resume(throwing: error)
            }
        }

        let pty = PTYSessionController()
        let state = KeygenPTYState()

        defer {
            pty.onOutput = nil
            pty.onExit = nil
            pty.terminate()
        }

        pty.onOutput = { [weak pty] data in
            let chunk = String(decoding: data, as: UTF8.self)
            if state.consumeOutput(chunk) {
                pty?.write("\(passphrase)\n")
            }
        }

        pty.onExit = { code in
            state.finishWithExit(code)
        }

        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                let timeoutWork = DispatchWorkItem { [weak pty] in
                    pty?.terminate()
                    state.finishWithError(
                        TermFlowEngineError.keyGenerationError("Timed out generating passphrase-protected SSH key")
                    )
                }
                state.attachContinuation(continuation, timeoutWork: timeoutWork)
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 15.0, execute: timeoutWork)

                do {
                    try pty.start(
                        executable: "/usr/bin/ssh-keygen",
                        arguments: arguments,
                        environment: ["PATH": "/usr/bin:/bin", "TERM": "dumb"]
                    )
                } catch {
                    state.finishWithError(error)
                }
            }
        } onCancel: {
            pty.terminate()
            state.finishWithError(CancellationError())
        }
    }

    private func sanitizeFileName(_ input: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_"))
        let cleaned = input.unicodeScalars.map { scalar -> String in
            allowed.contains(scalar) ? String(scalar) : "_"
        }.joined()
        let trimmed = cleaned.trimmingCharacters(in: CharacterSet(charactersIn: "_"))
        return trimmed.isEmpty ? "termflow_key" : String(trimmed.prefix(48))
    }

    private func parseFingerprintLine(_ output: String, fallbackPublicKey: String) -> (fingerprint: String, keyType: String) {
        // Typical ssh-keygen -l output:
        // 256 SHA256:xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx comment (ED25519)
        let firstLine = output
            .components(separatedBy: .newlines)
            .first { !$0.trimmingCharacters(in: .whitespaces).isEmpty } ?? ""

        let parts = firstLine.split(whereSeparator: { $0.isWhitespace })
        let fingerprint = parts.count >= 2 ? String(parts[1]) : firstLine.trimmingCharacters(in: .whitespacesAndNewlines)

        var keyType = ""
        if let openParen = firstLine.lastIndex(of: "("),
           let closeParen = firstLine.lastIndex(of: ")"),
           openParen < closeParen {
            keyType = String(firstLine[firstLine.index(after: openParen)..<closeParen]).lowercased()
        }

        if keyType.isEmpty {
            let lowerPub = fallbackPublicKey.lowercased()
            if lowerPub.hasPrefix("ssh-ed25519") {
                keyType = "ed25519"
            } else if lowerPub.hasPrefix("ssh-rsa") {
                keyType = "rsa"
            } else if lowerPub.hasPrefix("ecdsa-") {
                keyType = "ecdsa"
            } else {
                keyType = "unknown"
            }
        }

        return (fingerprint, keyType)
    }
}
