import Foundation

public enum TermFlowEngineError: Error, LocalizedError, Sendable {
    case invalidConfiguration(String)
    case processFailed(command: String, exitCode: Int32, stderr: String)
    case ptyError(String)
    case sftpError(String)
    case tunnelError(String)
    case keyGenerationError(String)
    case fileTooLarge(limit: Int)

    public var errorDescription: String? {
        switch self {
        case .invalidConfiguration(let message):
            return "Invalid configuration: \(message)"
        case .processFailed(let command, let exitCode, let stderr):
            let trimmed = stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                return "\(command) exited with status \(exitCode)"
            }
            return "\(command) exited with status \(exitCode): \(trimmed)"
        case .ptyError(let message):
            return "PTY error: \(message)"
        case .sftpError(let message):
            return "SFTP error: \(message)"
        case .tunnelError(let message):
            return "Tunnel error: \(message)"
        case .keyGenerationError(let message):
            return "SSH key error: \(message)"
        case .fileTooLarge(let limit):
            return "File exceeds maximum allowed size of \(limit) bytes"
        }
    }
}
