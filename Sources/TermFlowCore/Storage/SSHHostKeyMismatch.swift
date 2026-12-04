import Foundation

/// Parsed details of an OpenSSH host-key mismatch ("REMOTE HOST IDENTIFICATION HAS CHANGED!").
public struct SSHHostKeyMismatch: Identifiable, Equatable, Hashable, Sendable {
    public var id: String {
        "\(knownHostsPath):\(offendingLineNumber.map(String.init) ?? "-"):\(hostIdentifier ?? "-"):\(fingerprint ?? "-")"
    }

    /// Host token reported by OpenSSH, e.g. `10.10.10.1` or `[10.10.10.1]:2222`.
    public let hostIdentifier: String?
    /// Key algorithm name reported by OpenSSH, e.g. `ED25519`, `RSA`, `ECDSA`.
    public let keyType: String?
    /// New remote host key fingerprint, e.g. `SHA256:6YvW9s+uMW2U2ElwPgBOcF6vehO8j2FBH36EBUIp0Ss`.
    public let fingerprint: String?
    /// Path to the `known_hosts` file holding the conflicting entry.
    public let knownHostsPath: String
    /// 1-based line number of the offending entry in `knownHostsPath`, when reported.
    public let offendingLineNumber: Int?

    public init(
        hostIdentifier: String?,
        keyType: String?,
        fingerprint: String?,
        knownHostsPath: String,
        offendingLineNumber: Int?
    ) {
        self.hostIdentifier = hostIdentifier
        self.keyType = keyType
        self.fingerprint = fingerprint
        self.knownHostsPath = knownHostsPath
        self.offendingLineNumber = offendingLineNumber
    }

    public var displayHost: String {
        let trimmed = hostIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? "目标主机" : trimmed
    }

    /// Formats a host + port into OpenSSH's `known_hosts` host identifier format.
    public static func formatHostIdentifier(hostname: String, port: Int) -> String {
        let trimmed = hostname.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        let unwrapped: String
        if trimmed.hasPrefix("[") && trimmed.hasSuffix("]") && !trimmed.contains("]:") {
            unwrapped = String(trimmed.dropFirst().dropLast())
        } else {
            unwrapped = trimmed
        }
        if port != 22 && port > 0 {
            if unwrapped.hasPrefix("[") && unwrapped.contains("]:") {
                return unwrapped
            }
            return "[\(unwrapped)]:\(port)"
        }
        return unwrapped
    }

    /// Returns a copy with `hostIdentifier` filled from fallback if currently missing.
    public func withFallbackHostIdentifier(_ fallback: String?) -> SSHHostKeyMismatch {
        let existing = hostIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !existing.isEmpty {
            return self
        }
        let candidate = fallback?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !candidate.isEmpty else { return self }
        return SSHHostKeyMismatch(
            hostIdentifier: candidate,
            keyType: keyType,
            fingerprint: fingerprint,
            knownHostsPath: knownHostsPath,
            offendingLineNumber: offendingLineNumber
        )
    }
}

public enum SSHHostKeyMismatchParser {
    /// Reconstructs logical terminal lines from soft-wrapped physical rows so paths and fingerprints
    /// split across narrow terminal widths remain intact for parsing.
    public static func unwrapTerminalRows(_ rows: [(text: String, isWrapped: Bool)]) -> String {
        var logicalLines: [String] = []
        logicalLines.reserveCapacity(rows.count)
        for row in rows {
            if row.isWrapped, !logicalLines.isEmpty {
                logicalLines[logicalLines.count - 1].append(row.text)
            } else {
                logicalLines.append(row.text)
            }
        }
        return logicalLines.joined(separator: "\n")
    }

    /// Parses OpenSSH output (terminal or sftp stderr) for a strict host-key mismatch error.
    /// Returns `nil` for unrelated errors or unknown-host prompts that are not key changes.
    public static func parse(
        from rawOutput: String,
        defaultKnownHostsPath: String? = nil
    ) -> SSHHostKeyMismatch? {
        guard !rawOutput.isEmpty else { return nil }
        let normalized = stripANSIEscapes(rawOutput)
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")

        let hasBanner = normalized.contains("REMOTE HOST IDENTIFICATION HAS CHANGED")
        let offendingMatch = parseOffendingEntry(in: normalized)
        let changedHost = parseChangedHost(in: normalized)

        // Require positive evidence of a host key change (not merely "Host key verification failed"
        // caused by an unaccepted brand-new host or a cancelled prompt).
        guard hasBanner || offendingMatch != nil || changedHost != nil else {
            return nil
        }

        let fallbackPath = defaultKnownHostsPath
            ?? KnownHostsManager().fileURL.path
        let knownHostsPath = offendingMatch?.path
            ?? parseAddCorrectKeyPath(in: normalized)
            ?? fallbackPath
        let keyType = offendingMatch?.keyType ?? parseFingerprintKeyType(in: normalized)
        let fingerprint = parseFingerprint(in: normalized)

        return SSHHostKeyMismatch(
            hostIdentifier: changedHost,
            keyType: keyType,
            fingerprint: fingerprint,
            knownHostsPath: knownHostsPath,
            offendingLineNumber: offendingMatch?.lineNumber
        )
    }

    // MARK: - Private Regex Helpers

    private struct OffendingMatch {
        let keyType: String?
        let path: String
        let lineNumber: Int
    }

    private static func parseOffendingEntry(in text: String) -> OffendingMatch? {
        // Matches:
        //   Offending ED25519 key in /Users/demo/.ssh/known_hosts:5
        //   Offending key for IP in /Users/demo/.ssh/known_hosts:5
        //   Offending key in /Users/demo/.ssh/known_hosts:5
        let patterns: [(pattern: String, typeGroup: Int?, pathGroup: Int, lineGroup: Int)] = [
            (#"Offending\s+([A-Za-z0-9_-]+)\s+key\s+in\s+([^\r\n]+):(\d+)"#, 1, 2, 3),
            (#"Offending\s+key(?:\s+for\s+IP)?\s+in\s+([^\r\n]+):(\d+)"#, nil, 1, 2)
        ]

        var bestMatch: (location: Int, entry: OffendingMatch)?
        let nsText = text as NSString
        let range = NSRange(location: 0, length: nsText.length)

        for spec in patterns {
            guard let regex = try? NSRegularExpression(pattern: spec.pattern, options: [.caseInsensitive]) else {
                continue
            }
            // Use the match with the greatest location across all patterns so later attempts win.
            let matches = regex.matches(in: text, options: [], range: range)
            guard let match = matches.last else { continue }

            let pathRaw = nsText.substring(with: match.range(at: spec.pathGroup))
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let lineRaw = nsText.substring(with: match.range(at: spec.lineGroup))
            guard !pathRaw.isEmpty, let lineNum = Int(lineRaw), lineNum >= 1 else { continue }

            let keyType: String?
            if let typeGroup = spec.typeGroup, match.range(at: typeGroup).location != NSNotFound {
                keyType = nsText.substring(with: match.range(at: typeGroup))
                    .trimmingCharacters(in: .whitespacesAndNewlines)
            } else {
                keyType = nil
            }
            let entry = OffendingMatch(keyType: keyType, path: pathRaw, lineNumber: lineNum)
            if bestMatch == nil || match.range.location > bestMatch!.location {
                bestMatch = (match.range.location, entry)
            }
        }
        return bestMatch?.entry
    }

    private static func parseAddCorrectKeyPath(in text: String) -> String? {
        let pattern = #"Add correct host key in\s+([^\r\n]+?)\s+to get rid of this message"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: []) else { return nil }
        let nsText = text as NSString
        let range = NSRange(location: 0, length: nsText.length)
        guard let match = regex.matches(in: text, options: [], range: range).last else { return nil }
        let path = nsText.substring(with: match.range(at: 1)).trimmingCharacters(in: .whitespacesAndNewlines)
        return path.isEmpty ? nil : path
    }

    private static func parseChangedHost(in text: String) -> String? {
        // Matches: "Host key for 10.10.10.1 has changed and you have requested strict checking."
        // or "Host key for [10.10.10.1]:2222 has changed..."
        let pattern = #"Host key for\s+(\S+)\s+has changed"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: []) else { return nil }
        let nsText = text as NSString
        let range = NSRange(location: 0, length: nsText.length)
        guard let match = regex.matches(in: text, options: [], range: range).last else { return nil }
        let host = nsText.substring(with: match.range(at: 1)).trimmingCharacters(in: .whitespacesAndNewlines)
        return host.isEmpty ? nil : host
    }

    private static func parseFingerprintKeyType(in text: String) -> String? {
        let pattern = #"The fingerprint for the\s+([A-Za-z0-9_-]+)\s+key sent by the remote host"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: []) else { return nil }
        let nsText = text as NSString
        let range = NSRange(location: 0, length: nsText.length)
        guard let match = regex.matches(in: text, options: [], range: range).last else { return nil }
        let value = nsText.substring(with: match.range(at: 1)).trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? nil : value
    }

    private static func parseFingerprint(in text: String) -> String? {
        let pattern = #"(SHA256:[A-Za-z0-9+/=]+|MD5:[0-9a-fA-F:]+)"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: []) else { return nil }
        let nsText = text as NSString
        let range = NSRange(location: 0, length: nsText.length)
        guard let match = regex.matches(in: text, options: [], range: range).last else { return nil }
        var fp = nsText.substring(with: match.range(at: 1)).trimmingCharacters(in: .whitespacesAndNewlines)
        while fp.hasSuffix(".") || fp.hasSuffix(",") {
            fp.removeLast()
        }
        return fp.isEmpty ? nil : fp
    }

    private static func stripANSIEscapes(_ text: String) -> String {
        // Strip CSI and OSC escape sequences if raw PTY output ever reaches the parser.
        guard text.contains("\u{1B}") else { return text }
        let pattern = #"\u{1B}(?:\[[0-9;?]*[ -/]*[@-~]|\][^\u{07}\u{1B}]*(?:\u{07}|\u{1B}\\))"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: []) else {
            return text
        }
        let range = NSRange(location: 0, length: (text as NSString).length)
        return regex.stringByReplacingMatches(in: text, options: [], range: range, withTemplate: "")
    }
}
