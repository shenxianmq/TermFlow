import Darwin
import Foundation
import TermFlowCore

public final class SFTPClient: SFTPServiceProtocol, Sendable {
    private let launchBuilder: any SSHLaunchBuilderProtocol

    public init(launchBuilder: any SSHLaunchBuilderProtocol = SSHLaunchBuilder()) {
        self.launchBuilder = launchBuilder
    }

    public func listDirectory(config: SSHResolvedConfig, remotePath: String) async throws -> [SFTPEntry] {
        try await listDirectoryInternal(config: config, remotePath: remotePath, strict: false)
    }

    private func listDirectoryInternal(
        config: SSHResolvedConfig,
        remotePath: String,
        strict: Bool
    ) async throws -> [SFTPEntry] {
        let normalizedBase = normalizeRemotePath(remotePath)
        let commands: [String]
        if normalizedBase.isEmpty || normalizedBase == "." {
            commands = ["ls -lna"]
        } else {
            commands = [
                "cd \(try quoteSFTPArgument(normalizedBase))",
                "ls -lna"
            ]
        }

        let output = try await executeBatch(config: config, commands: commands)
        return try parseListingInternal(output: output, basePath: normalizedBase, strict: strict)
    }

    public func upload(
        config: SSHResolvedConfig,
        localURL: URL,
        remotePath: String,
        progress: (@Sendable (SFTPTransferProgress) -> Void)?
    ) async throws {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: localURL.path, isDirectory: &isDirectory) else {
            throw TermFlowEngineError.sftpError("Local path does not exist: \(localURL.path)")
        }
        if isDirectory.boolValue {
            try await uploadDirectory(config: config, localURL: localURL, remotePath: remotePath, progress: progress)
            return
        }

        let attrs = try FileManager.default.attributesOfItem(atPath: localURL.path)
        let totalBytes = (attrs[.size] as? NSNumber)?.int64Value ?? 0
        let fileName = localURL.lastPathComponent

        progress?(
            SFTPTransferProgress(
                fileName: fileName,
                bytesTransferred: 0,
                totalBytes: totalBytes,
                fractionCompleted: 0.0
            )
        )

        let cmd = "put \(try quoteSFTPArgument(localURL.path)) \(try quoteSFTPArgument(remotePath))"
        if let progress {
            let tracker = SFTPProgressTracker(
                fileName: fileName,
                knownTotalBytes: totalBytes,
                localPartURL: nil,
                progressHandler: progress
            )
            _ = try await executeBatch(
                config: config,
                commands: ["progress", cmd],
                timeout: nil,
                onStdoutChunk: { tracker.consume($0) }
            )
        } else {
            _ = try await executeBatch(config: config, commands: [cmd], timeout: nil)
        }

        progress?(
            SFTPTransferProgress(
                fileName: fileName,
                bytesTransferred: totalBytes,
                totalBytes: totalBytes,
                fractionCompleted: 1.0
            )
        )
    }

    private func uploadDirectory(
        config: SSHResolvedConfig,
        localURL: URL,
        remotePath: String,
        progress: (@Sendable (SFTPTransferProgress) -> Void)?
    ) async throws {
        let normalizedRoot = normalizeRemotePath(remotePath)
        let rootName = localURL.lastPathComponent
        let rootStandardized = localURL.standardizedFileURL
        let rootPrefix = rootStandardized.path.hasSuffix("/")
            ? rootStandardized.path
            : rootStandardized.path + "/"

        var remoteDirs: [String] = [normalizedRoot]
        var filesToUpload: [(localURL: URL, remotePath: String, size: Int64)] = []
        var totalBytes: Int64 = 0

        let keys: [URLResourceKey] = [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]
        guard let enumerator = FileManager.default.enumerator(
            at: rootStandardized,
            includingPropertiesForKeys: keys,
            options: []
        ) else {
            throw TermFlowEngineError.sftpError("Unable to enumerate local directory: \(localURL.path)")
        }

        while let item = enumerator.nextObject() as? URL {
            let values = try item.resourceValues(forKeys: Set(keys))
            if values.isSymbolicLink == true {
                if values.isDirectory == true {
                    enumerator.skipDescendants()
                }
                continue
            }
            let itemPath = item.standardizedFileURL.path
            guard itemPath.hasPrefix(rootPrefix) else { continue }
            let relativePath = String(itemPath.dropFirst(rootPrefix.count))
            guard !relativePath.isEmpty else { continue }

            let targetRemote = joinRemotePath(base: normalizedRoot, name: relativePath)
            if values.isDirectory == true {
                remoteDirs.append(targetRemote)
            } else if values.isRegularFile == true {
                let size = Int64(values.fileSize ?? 0)
                totalBytes += size
                filesToUpload.append((localURL: item, remotePath: targetRemote, size: size))
            }
        }

        remoteDirs.sort { lhs, rhs in
            let lDepth = lhs.split(separator: "/").count
            let rDepth = rhs.split(separator: "/").count
            if lDepth != rDepth { return lDepth < rDepth }
            return lhs < rhs
        }

        progress?(
            SFTPTransferProgress(
                fileName: rootName,
                bytesTransferred: 0,
                totalBytes: totalBytes,
                fractionCompleted: 0.0
            )
        )

        // Create root and subdirectories (-mkdir tolerates existing directories; cd validates root exists).
        var dirCommands: [String] = []
        dirCommands.reserveCapacity(remoteDirs.count + 1)
        for (idx, dir) in remoteDirs.enumerated() {
            let quotedDir = try quoteSFTPArgument(dir)
            dirCommands.append("-mkdir \(quotedDir)")
            if idx == 0 {
                dirCommands.append("cd \(quotedDir)")
            }
        }

        let dirChunkSize = 200
        var dirStart = 0
        while dirStart < dirCommands.count {
            try Task.checkCancellation()
            let dirEnd = min(dirStart + dirChunkSize, dirCommands.count)
            _ = try await executeBatch(config: config, commands: Array(dirCommands[dirStart..<dirEnd]), timeout: 120)
            dirStart = dirEnd
        }

        let expectedTotalBytes = totalBytes
        var completedBytes: Int64 = 0
        let totalCount = filesToUpload.count
        var completedFiles = 0
        var index = 0
        let largeFileThreshold: Int64 = 4 * 1024 * 1024

        while index < filesToUpload.count {
            try Task.checkCancellation()
            let entry = filesToUpload[index]

            if entry.size >= largeFileThreshold {
                let baseCompleted = completedBytes
                let fileNameLabel = "\(rootName)/\(entry.localURL.lastPathComponent)"
                let cmd = "put \(try quoteSFTPArgument(entry.localURL.path)) \(try quoteSFTPArgument(entry.remotePath))"
                if let progress {
                    let tracker = SFTPProgressTracker(
                        fileName: fileNameLabel,
                        knownTotalBytes: entry.size,
                        localPartURL: nil,
                        progressHandler: { fileProgress in
                            let aggBytes = baseCompleted + fileProgress.bytesTransferred
                            let frac = expectedTotalBytes > 0 ? min(1.0, Double(aggBytes) / Double(expectedTotalBytes)) : 1.0
                            progress(
                                SFTPTransferProgress(
                                    fileName: fileNameLabel,
                                    bytesTransferred: aggBytes,
                                    totalBytes: expectedTotalBytes,
                                    fractionCompleted: frac
                                )
                            )
                        }
                    )
                    _ = try await executeBatch(
                        config: config,
                        commands: ["progress", cmd],
                        timeout: nil,
                        onStdoutChunk: { tracker.consume($0) }
                    )
                } else {
                    _ = try await executeBatch(config: config, commands: [cmd], timeout: nil)
                }
                completedBytes += entry.size
                completedFiles += 1
                index += 1
                continue
            }

            // Batch small/medium files into one SFTP session per chunk for speed.
            var chunkCommands: [String] = []
            var chunkBytes: Int64 = 0
            var chunkFiles = 0
            while index < filesToUpload.count && chunkFiles < 25 && chunkBytes < 16 * 1024 * 1024 {
                let next = filesToUpload[index]
                if next.size >= largeFileThreshold && !chunkCommands.isEmpty {
                    break
                }
                chunkCommands.append("put \(try quoteSFTPArgument(next.localURL.path)) \(try quoteSFTPArgument(next.remotePath))")
                chunkBytes += next.size
                chunkFiles += 1
                index += 1
            }

            _ = try await executeBatch(config: config, commands: chunkCommands, timeout: nil)
            completedBytes += chunkBytes
            completedFiles += chunkFiles

            let fraction: Double
            if totalBytes > 0 {
                fraction = min(0.99, Double(completedBytes) / Double(totalBytes))
            } else if totalCount > 0 {
                fraction = min(0.99, Double(completedFiles) / Double(totalCount))
            } else {
                fraction = 1.0
            }
            progress?(
                SFTPTransferProgress(
                    fileName: rootName,
                    bytesTransferred: completedBytes,
                    totalBytes: totalBytes,
                    fractionCompleted: fraction
                )
            )
        }

        progress?(
            SFTPTransferProgress(
                fileName: rootName,
                bytesTransferred: totalBytes,
                totalBytes: totalBytes,
                fractionCompleted: 1.0
            )
        )
    }

    public func download(
        config: SSHResolvedConfig,
        remotePath: String,
        localURL: URL,
        progress: (@Sendable (SFTPTransferProgress) -> Void)?
    ) async throws {
        let parentDir = localURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parentDir, withIntermediateDirectories: true)

        let tempURL = parentDir.appendingPathComponent(".tf-dl-\(UUID().uuidString).part", isDirectory: false)
        var renamed = false
        defer {
            if !renamed {
                try? FileManager.default.removeItem(at: tempURL)
            }
        }

        let fileName = URL(fileURLWithPath: remotePath).lastPathComponent
        progress?(
            SFTPTransferProgress(
                fileName: fileName,
                bytesTransferred: 0,
                totalBytes: 0,
                fractionCompleted: 0.0
            )
        )

        let cmd = "get \(try quoteSFTPArgument(remotePath)) \(try quoteSFTPArgument(tempURL.path))"
        if let progress {
            let tracker = SFTPProgressTracker(
                fileName: fileName,
                knownTotalBytes: nil,
                localPartURL: tempURL,
                progressHandler: progress
            )
            _ = try await executeBatch(
                config: config,
                commands: ["progress", cmd],
                timeout: nil,
                onStdoutChunk: { tracker.consume($0) }
            )
        } else {
            _ = try await executeBatch(config: config, commands: [cmd], timeout: nil)
        }

        if Darwin.rename(tempURL.path, localURL.path) != 0 {
            let err = errno
            throw TermFlowEngineError.sftpError(
                "Failed to atomically replace local file '\(localURL.lastPathComponent)': \(String(cString: strerror(err)))"
            )
        }
        renamed = true

        let attrs = try? FileManager.default.attributesOfItem(atPath: localURL.path)
        let finalBytes = (attrs?[.size] as? NSNumber)?.int64Value ?? 0
        progress?(
            SFTPTransferProgress(
                fileName: fileName,
                bytesTransferred: finalBytes,
                totalBytes: finalBytes,
                fractionCompleted: 1.0
            )
        )
    }

    public func downloadDirectory(
        config: SSHResolvedConfig,
        remotePath: String,
        localURL: URL,
        progress: (@Sendable (SFTPTransferProgress) -> Void)?
    ) async throws {
        let normalizedRoot = normalizeRemotePath(remotePath)
        if normalizedRoot == "." || normalizedRoot == "/" || normalizedRoot == ".."
            || normalizedRoot.hasSuffix("/.") || normalizedRoot.hasSuffix("/..") {
            throw TermFlowEngineError.invalidConfiguration("Refusing to download protected or relative directory: \(remotePath)")
        }

        let folderName = (normalizedRoot as NSString).lastPathComponent
        progress?(
            SFTPTransferProgress(
                fileName: folderName,
                bytesTransferred: 0,
                totalBytes: 0,
                fractionCompleted: 0.0
            )
        )

        var relativeDirs: [String] = []
        var remoteFiles: [(remotePath: String, relativePath: String, size: Int64)] = []
        try await collectSubtreeTopDown(
            config: config,
            directoryPath: normalizedRoot,
            relativePrefix: "",
            relativeDirs: &relativeDirs,
            files: &remoteFiles
        )

        let totalBytes = remoteFiles.reduce(Int64(0)) { $0 + max(0, $1.size) }
        let parentDir = localURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parentDir, withIntermediateDirectories: true)

        let stagingDir = parentDir.appendingPathComponent(".tf-dl-dir-\(UUID().uuidString).part", isDirectory: true)
        try FileManager.default.createDirectory(
            at: stagingDir,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        var finalized = false
        defer {
            if !finalized {
                try? FileManager.default.removeItem(at: stagingDir)
            }
        }

        for relDir in relativeDirs {
            let localSubdir = stagingDir.appendingPathComponent(relDir, isDirectory: true)
            try FileManager.default.createDirectory(at: localSubdir, withIntermediateDirectories: true)
        }

        var completedBytes: Int64 = 0
        var completedFiles = 0
        let totalCount = remoteFiles.count
        var index = 0
        let largeFileThreshold: Int64 = 4 * 1024 * 1024

        while index < remoteFiles.count {
            try Task.checkCancellation()
            let item = remoteFiles[index]
            let destFile = stagingDir.appendingPathComponent(item.relativePath, isDirectory: false)
            try FileManager.default.createDirectory(
                at: destFile.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )

            if item.size >= largeFileThreshold {
                let baseCompleted = completedBytes
                let fileNameLabel = "\(folderName)/\(destFile.lastPathComponent)"
                let cmd = "get \(try quoteSFTPArgument(item.remotePath)) \(try quoteSFTPArgument(destFile.path))"
                if let progress {
                    let tracker = SFTPProgressTracker(
                        fileName: fileNameLabel,
                        knownTotalBytes: item.size,
                        localPartURL: destFile,
                        progressHandler: { fileProgress in
                            let aggBytes = baseCompleted + fileProgress.bytesTransferred
                            let frac = totalBytes > 0 ? min(1.0, Double(aggBytes) / Double(totalBytes)) : 1.0
                            progress(
                                SFTPTransferProgress(
                                    fileName: fileNameLabel,
                                    bytesTransferred: aggBytes,
                                    totalBytes: totalBytes,
                                    fractionCompleted: frac
                                )
                            )
                        }
                    )
                    _ = try await executeBatch(
                        config: config,
                        commands: ["progress", cmd],
                        timeout: nil,
                        onStdoutChunk: { tracker.consume($0) }
                    )
                } else {
                    _ = try await executeBatch(config: config, commands: [cmd], timeout: nil)
                }
                completedBytes += max(0, item.size)
                completedFiles += 1
                index += 1
                continue
            }

            var chunkCommands: [String] = []
            var chunkBytes: Int64 = 0
            var chunkFiles = 0
            while index < remoteFiles.count && chunkFiles < 25 && chunkBytes < 16 * 1024 * 1024 {
                let next = remoteFiles[index]
                if next.size >= largeFileThreshold && !chunkCommands.isEmpty {
                    break
                }
                let nextDest = stagingDir.appendingPathComponent(next.relativePath, isDirectory: false)
                try FileManager.default.createDirectory(
                    at: nextDest.deletingLastPathComponent(),
                    withIntermediateDirectories: true
                )
                chunkCommands.append("get \(try quoteSFTPArgument(next.remotePath)) \(try quoteSFTPArgument(nextDest.path))")
                chunkBytes += max(0, next.size)
                chunkFiles += 1
                index += 1
            }

            _ = try await executeBatch(config: config, commands: chunkCommands, timeout: nil)
            completedBytes += chunkBytes
            completedFiles += chunkFiles

            let fraction: Double
            if totalBytes > 0 {
                fraction = min(0.99, Double(completedBytes) / Double(totalBytes))
            } else if totalCount > 0 {
                fraction = min(0.99, Double(completedFiles) / Double(totalCount))
            } else {
                fraction = 1.0
            }
            progress?(
                SFTPTransferProgress(
                    fileName: folderName,
                    bytesTransferred: completedBytes,
                    totalBytes: totalBytes,
                    fractionCompleted: fraction
                )
            )
        }

        // Replace destination safely (preserve backup until move succeeds).
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: stagingDir.path)
        let fm = FileManager.default
        if fm.fileExists(atPath: localURL.path) {
            let backupURL = parentDir.appendingPathComponent(".tf-dl-backup-\(UUID().uuidString)", isDirectory: true)
            try fm.moveItem(at: localURL, to: backupURL)
            do {
                try fm.moveItem(at: stagingDir, to: localURL)
                finalized = true
                try? fm.removeItem(at: backupURL)
            } catch {
                try? fm.moveItem(at: backupURL, to: localURL)
                throw error
            }
        } else {
            try fm.moveItem(at: stagingDir, to: localURL)
            finalized = true
        }

        progress?(
            SFTPTransferProgress(
                fileName: folderName,
                bytesTransferred: totalBytes,
                totalBytes: totalBytes,
                fractionCompleted: 1.0
            )
        )
    }

    public func makeDirectory(config: SSHResolvedConfig, remotePath: String) async throws {
        let cmd = "mkdir \(try quoteSFTPArgument(remotePath))"
        _ = try await executeBatch(config: config, commands: [cmd])
    }

    public func rename(config: SSHResolvedConfig, oldPath: String, newPath: String) async throws {
        let cmd = "rename \(try quoteSFTPArgument(oldPath)) \(try quoteSFTPArgument(newPath))"
        _ = try await executeBatch(config: config, commands: [cmd])
    }

    public func remove(config: SSHResolvedConfig, remotePath: String, isDirectory: Bool) async throws {
        let target = normalizeRemotePath(remotePath)
        if target == "/" || target == "." || target == ".." || target.hasSuffix("/.") || target.hasSuffix("/..") {
            throw TermFlowEngineError.invalidConfiguration("Refusing to remove protected or relative path: \(remotePath)")
        }

        if isDirectory {
            let rootRmdir = "rmdir \(try quoteSFTPArgument(target))"
            do {
                _ = try await executeBatch(config: config, commands: [rootRmdir])
            } catch let initialError {
                // Verify target is not a symlink before recursively traversing and deleting contents.
                let nsTarget = target as NSString
                let rawParent = nsTarget.deletingLastPathComponent
                let targetName = nsTarget.lastPathComponent
                let parentPath = rawParent.isEmpty ? "." : normalizeRemotePath(rawParent)
                if let parentEntries = try? await listDirectoryInternal(config: config, remotePath: parentPath, strict: false),
                   let matching = parentEntries.first(where: { $0.name == targetName }) {
                    if matching.isSymlink {
                        throw TermFlowEngineError.sftpError("Refusing recursive delete on symlink: \(target)")
                    }
                    if !matching.isDirectory {
                        throw initialError
                    }
                }

                // Collect subtree recursively, then remove files and directories bottom-up in batches.
                var filesToDelete: [String] = []
                var dirsBottomUp: [String] = []
                try await collectSubtreeBottomUp(
                    config: config,
                    directoryPath: target,
                    files: &filesToDelete,
                    dirsBottomUp: &dirsBottomUp
                )
                if filesToDelete.isEmpty && dirsBottomUp.count <= 1 {
                    throw initialError
                }

                var commands: [String] = []
                commands.reserveCapacity(filesToDelete.count + dirsBottomUp.count)
                for filePath in filesToDelete {
                    commands.append("rm \(try quoteSFTPArgument(filePath))")
                }
                for dirPath in dirsBottomUp {
                    commands.append("rmdir \(try quoteSFTPArgument(dirPath))")
                }

                let chunkSize = 200
                var start = 0
                while start < commands.count {
                    let end = min(start + chunkSize, commands.count)
                    let batch = Array(commands[start..<end])
                    _ = try await executeBatch(config: config, commands: batch, timeout: 120)
                    start = end
                }
            }
        } else {
            let cmd = "rm \(try quoteSFTPArgument(target))"
            _ = try await executeBatch(config: config, commands: [cmd])
        }
    }

    public func chmod(config: SSHResolvedConfig, remotePath: String, octalPermissions: String) async throws {
        let trimmed = octalPermissions.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              trimmed.count >= 3,
              trimmed.count <= 4,
              trimmed.allSatisfy({ $0 >= "0" && $0 <= "7" })
        else {
            throw TermFlowEngineError.invalidConfiguration("Invalid octal permissions: \(octalPermissions)")
        }

        let cmd = "chmod \(trimmed) \(try quoteSFTPArgument(remotePath))"
        _ = try await executeBatch(config: config, commands: [cmd])
    }

    public func readTextFile(config: SSHResolvedConfig, remotePath: String, maxBytes: Int) async throws -> String {
        // Strictly enforce remote size pre-check before downloading so huge files cannot fill /tmp.
        if maxBytes > 0 {
            try await verifyRemoteFileSize(config: config, remotePath: remotePath, maxBytes: maxBytes, remainingHops: 4)
        }

        let tempDir = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("tf-sftp-read-dir-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: tempDir,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let tempURL = tempDir.appendingPathComponent("payload", isDirectory: false)

        try await download(config: config, remotePath: remotePath, localURL: tempURL, progress: nil)

        // Check on-disk size before loading file bytes into RAM.
        if maxBytes > 0 {
            let attrs = try FileManager.default.attributesOfItem(atPath: tempURL.path)
            let diskSize = (attrs[.size] as? NSNumber)?.int64Value ?? 0
            if diskSize > Int64(maxBytes) {
                throw TermFlowEngineError.fileTooLarge(limit: maxBytes)
            }
        }

        let data = try Data(contentsOf: tempURL)
        if maxBytes > 0 && data.count > maxBytes {
            throw TermFlowEngineError.fileTooLarge(limit: maxBytes)
        }
        if data.contains(0) {
            throw TermFlowEngineError.sftpError(
                "File contains NUL bytes and cannot be edited as text. Only UTF-8 text files without NUL bytes are supported; please download the file to inspect it."
            )
        }
        guard let utf8 = String(data: data, encoding: .utf8) else {
            throw TermFlowEngineError.sftpError(
                "File is not valid UTF-8 text. Only UTF-8 text files without NUL bytes are supported; please download the file to inspect it."
            )
        }
        return utf8
    }

    public func writeTextFile(config: SSHResolvedConfig, remotePath: String, content: String) async throws {
        let tempURL = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("tf-sftp-write-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tempURL) }

        let created = FileManager.default.createFile(
            atPath: tempURL.path,
            contents: Data(content.utf8),
            attributes: [.posixPermissions: 0o600]
        )
        guard created else {
            throw TermFlowEngineError.sftpError("Failed to create temporary file for SFTP upload")
        }

        try await upload(config: config, localURL: tempURL, remotePath: remotePath, progress: nil)
    }

    // MARK: - Internal Helpers

    private func collectSubtreeBottomUp(
        config: SSHResolvedConfig,
        directoryPath: String,
        files: inout [String],
        dirsBottomUp: inout [String]
    ) async throws {
        let children = try await listDirectoryInternal(config: config, remotePath: directoryPath, strict: true)
        for child in children {
            if child.isDirectory && !child.isSymlink {
                try await collectSubtreeBottomUp(
                    config: config,
                    directoryPath: child.fullPath,
                    files: &files,
                    dirsBottomUp: &dirsBottomUp
                )
            } else {
                files.append(child.fullPath)
            }
        }
        dirsBottomUp.append(directoryPath)
    }

    private func collectSubtreeTopDown(
        config: SSHResolvedConfig,
        directoryPath: String,
        relativePrefix: String,
        relativeDirs: inout [String],
        files: inout [(remotePath: String, relativePath: String, size: Int64)]
    ) async throws {
        try Task.checkCancellation()
        let children = try await listDirectoryInternal(config: config, remotePath: directoryPath, strict: true)
        for child in children {
            if child.isSymlink {
                continue
            }
            guard !child.name.isEmpty,
                  child.name != ".",
                  child.name != "..",
                  !child.name.contains("/") else {
                continue
            }
            let relPath = relativePrefix.isEmpty ? child.name : "\(relativePrefix)/\(child.name)"
            if child.isDirectory {
                relativeDirs.append(relPath)
                try await collectSubtreeTopDown(
                    config: config,
                    directoryPath: child.fullPath,
                    relativePrefix: relPath,
                    relativeDirs: &relativeDirs,
                    files: &files
                )
            } else {
                files.append((remotePath: child.fullPath, relativePath: relPath, size: child.size))
            }
        }
    }

    private func verifyRemoteFileSize(
        config: SSHResolvedConfig,
        remotePath: String,
        maxBytes: Int,
        remainingHops: Int,
        visited: Set<String> = []
    ) async throws {
        let normalized = normalizeRemotePath(remotePath)
        if normalized == "." || normalized == "/" || normalized == ".." || normalized.hasSuffix("/.") || normalized.hasSuffix("/..") {
            throw TermFlowEngineError.sftpError("Cannot read directory as text file: \(remotePath)")
        }
        if visited.contains(normalized) {
            throw TermFlowEngineError.sftpError("Symlink cycle detected while inspecting: \(remotePath)")
        }

        let quoted = try quoteSFTPArgument(normalized)
        let lsCmd = "ls -lna \(quoted)"
        let lsOutput = try await executeBatch(config: config, commands: [lsCmd])

        let parsed = try parseListingWithSymlinkTargets(output: lsOutput, basePath: "", strict: false)
        if parsed.isEmpty {
            // Non-OpenSSH SFTP servers may omit `.` and `..` for empty 0-child directories.
            if (try? await executeBatch(config: config, commands: ["cd \(quoted)"])) != nil {
                throw TermFlowEngineError.sftpError("Cannot read directory as text file: \(remotePath)")
            }
            throw TermFlowEngineError.sftpError("Unable to inspect remote file size for \(remotePath)")
        }
        if parsed.count > 1 || parsed[0].entry.isDirectory {
            throw TermFlowEngineError.sftpError("Cannot read directory as text file: \(remotePath)")
        }

        let item = parsed[0]
        let listedName = item.entry.name
        if listedName.hasPrefix("\(normalized)/") || listedName.hasSuffix("/.") || listedName.hasSuffix("/..") {
            throw TermFlowEngineError.sftpError("Cannot read directory as text file: \(remotePath)")
        }
        let strippedLeadingDot = normalized.hasPrefix("./") ? String(normalized.dropFirst(2)) : normalized
        if listedName != normalized && listedName != strippedLeadingDot && !item.entry.isSymlink {
            // Non-OpenSSH SFTP server may strip parent prefix on a 1-child directory listing.
            if (try? await executeBatch(config: config, commands: ["cd \(quoted)"])) != nil {
                throw TermFlowEngineError.sftpError("Cannot read directory as text file: \(remotePath)")
            }
        }

        if item.entry.isSymlink {
            guard remainingHops > 0, let rawTarget = item.symlinkTarget, !rawTarget.isEmpty else {
                throw TermFlowEngineError.sftpError("Cannot safely verify target size of symlink: \(remotePath)")
            }
            let resolvedTarget: String
            if rawTarget.hasPrefix("/") {
                resolvedTarget = rawTarget
            } else {
                let parent = (normalized as NSString).deletingLastPathComponent
                resolvedTarget = parent.isEmpty ? rawTarget : "\(parent)/\(rawTarget)"
            }
            var nextVisited = visited
            nextVisited.insert(normalized)
            try await verifyRemoteFileSize(
                config: config,
                remotePath: resolvedTarget,
                maxBytes: maxBytes,
                remainingHops: remainingHops - 1,
                visited: nextVisited
            )
            return
        }

        if item.entry.size > Int64(maxBytes) {
            throw TermFlowEngineError.fileTooLarge(limit: maxBytes)
        }
    }

    private func executeBatch(
        config: SSHResolvedConfig,
        commands: [String],
        timeout: TimeInterval? = 30,
        onStdoutChunk: (@Sendable (Data) -> Void)? = nil
    ) async throws -> String {
        let spec = try makeSFTPSpec(config: config)
        defer { launchBuilder.cleanup(spec) }

        let batchInput = commands.joined(separator: "\n") + "\n"
        let result = try await ProcessRunner.run(
            executablePath: spec.executablePath,
            arguments: spec.arguments,
            environment: spec.environment,
            stdinData: Data(batchInput.utf8),
            timeout: timeout,
            onStdoutChunk: onStdoutChunk
        )

        if result.exitCode != 0 {
            throw TermFlowEngineError.processFailed(
                command: "sftp",
                exitCode: result.exitCode,
                stderr: result.stderrString.isEmpty ? result.stdoutString : result.stderrString
            )
        }

        return result.stdoutString
    }

    private func makeSFTPSpec(config: SSHResolvedConfig) throws -> SSHLaunchSpec {
        if let concrete = launchBuilder as? SSHLaunchBuilder {
            return try concrete.buildSFTPLaunch(config: config, batchFilePath: "-")
        }
        // Fallback adapter for custom SSHLaunchBuilderProtocol implementations.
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

    func quoteSFTPArgument(_ path: String) throws -> String {
        guard !path.isEmpty else {
            throw TermFlowEngineError.invalidConfiguration("SFTP path cannot be empty")
        }
        for scalar in path.unicodeScalars {
            if scalar.value == 0 || scalar == "\n" || scalar == "\r" {
                throw TermFlowEngineError.invalidConfiguration("SFTP path cannot contain null or newline characters")
            }
        }

        // Guard relative paths starting with '-' so OpenSSH sftp never interprets them as command flags.
        // Note: OpenSSH sftp double-quoting automatically protects glob metacharacters (* ? [ ]) from
        // remote_glob expansion; only backslashes and double quotes need escaping inside "...".
        let safePath: String
        if !path.hasPrefix("/") && path.hasPrefix("-") {
            safePath = "./\(path)"
        } else {
            safePath = path
        }

        var escaped = ""
        escaped.reserveCapacity(safePath.count + 8)
        for ch in safePath {
            switch ch {
            case "\\":
                escaped.append("\\\\")
            case "\"":
                escaped.append("\\\"")
            default:
                escaped.append(ch)
            }
        }
        return "\"\(escaped)\""
    }

    func normalizeRemotePath(_ path: String) -> String {
        if path.isEmpty { return "." }
        if path == "/" { return "/" }
        var normalized = path
        while normalized.count > 1 && normalized.hasSuffix("/") {
            normalized.removeLast()
        }
        return normalized
    }

    func joinRemotePath(base: String, name: String) -> String {
        if base.isEmpty || base == "." {
            return name
        }
        if base == "/" || base.hasSuffix("/") {
            return "\(base)\(name)"
        }
        return "\(base)/\(name)"
    }

    // MARK: - ls -lna Parser

    func parseListing(output: String, basePath: String) -> [SFTPEntry] {
        (try? parseListingInternal(output: output, basePath: basePath, strict: false)) ?? []
    }

    func parseListingStrict(output: String, basePath: String) throws -> [SFTPEntry] {
        try parseListingInternal(output: output, basePath: basePath, strict: true)
    }

    private func parseListingInternal(output: String, basePath: String, strict: Bool) throws -> [SFTPEntry] {
        let parsed = try parseListingWithSymlinkTargets(output: output, basePath: basePath, strict: strict)
        return parsed.map(\.entry).sorted { lhs, rhs in
            if lhs.isDirectory != rhs.isDirectory {
                return lhs.isDirectory && !rhs.isDirectory
            }
            return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
        }
    }

    private struct ParsedListingItem {
        let entry: SFTPEntry
        let symlinkTarget: String?
    }

    private func parseListingWithSymlinkTargets(
        output: String,
        basePath: String,
        strict: Bool
    ) throws -> [ParsedListingItem] {
        var items: [ParsedListingItem] = []
        let lines = output.split(separator: "\n", omittingEmptySubsequences: false)

        for rawLine in lines {
            let lineSub = rawLine.hasSuffix("\r") ? rawLine.dropLast() : rawLine
            if lineSub.isEmpty { continue }
            if lineSub.hasPrefix("sftp>") || lineSub.hasPrefix("total ") { continue }

            guard let item = parseListingLine(lineSub, basePath: basePath, currentYear: nil) else {
                if strict {
                    throw TermFlowEngineError.sftpError(
                        "Unparseable SFTP directory listing line encountered during strict traversal: \(lineSub)"
                    )
                }
                continue
            }
            if item.entry.name == "." || item.entry.name == ".." {
                continue
            }
            items.append(item)
        }

        return items
    }

    private func parseListingLine(_ line: Substring, basePath: String, currentYear: Int?) -> ParsedListingItem? {
        guard let firstChar = line.first else { return nil }
        switch firstChar {
        case "-", "d", "l", "b", "c", "p", "s":
            break
        default:
            return nil
        }

        struct Token {
            let text: Substring
            let endIndex: Substring.Index
        }

        var cursor = line.startIndex
        let end = line.endIndex
        var tokens: [Token] = []
        tokens.reserveCapacity(12)

        func nextToken() -> Token? {
            while cursor < end && (line[cursor] == " " || line[cursor] == "\t") {
                cursor = line.index(after: cursor)
            }
            guard cursor < end else { return nil }
            let start = cursor
            while cursor < end && line[cursor] != " " && line[cursor] != "\t" {
                cursor = line.index(after: cursor)
            }
            return Token(text: line[start..<cursor], endIndex: cursor)
        }

        func ensureTokens(_ count: Int) -> Bool {
            while tokens.count < count {
                guard let tok = nextToken() else { return false }
                tokens.append(tok)
            }
            return true
        }

        // Minimum tokens: permissions (0), linkCount (1), owner (2), group (3), size (4), date (5, 6[, 7])
        guard ensureTokens(7) else { return nil }
        let permissions = tokens[0].text
        guard permissions.count >= 10 else { return nil }

        // Scan forward after skipping at least two fields (owner, group) to locate the
        // `(size: non-negative integer) + (ISO date/time or Traditional Month Day Time/Year)` anchor.
        var matchedSize: Int64?
        var matchedDate: Date?
        var dateEndIndex: Substring.Index?

        var sizeIdx = 4
        while ensureTokens(sizeIdx + 3) {
            let sizeSub = tokens[sizeIdx].text
            if !sizeSub.isEmpty,
               sizeSub.utf8.allSatisfy({ $0 >= 48 && $0 <= 57 }),
               let parsedSize = Int64(sizeSub),
               parsedSize >= 0 {
                // Option A: ISO date YYYY-MM-DD + HH:MM[:SS]
                if let isoDate = Self.parseISODate(date: tokens[sizeIdx + 1].text, time: tokens[sizeIdx + 2].text) {
                    let candidateEnd = tokens[sizeIdx + 2].endIndex
                    if candidateEnd < end && (line[candidateEnd] == " " || line[candidateEnd] == "\t") {
                        let nextIdx = line.index(after: candidateEnd)
                        if nextIdx < end {
                            matchedSize = parsedSize
                            matchedDate = isoDate
                            dateEndIndex = candidateEnd
                            break
                        }
                    }
                }

                // Option B: Traditional Month + Day (1..31) + HH:MM or YYYY
                if ensureTokens(sizeIdx + 4),
                   let tradDate = Self.parseTraditionalDate(
                       month: tokens[sizeIdx + 1].text,
                       day: tokens[sizeIdx + 2].text,
                       timeOrYear: tokens[sizeIdx + 3].text,
                       currentYear: currentYear
                   ) {
                    let candidateEnd = tokens[sizeIdx + 3].endIndex
                    if candidateEnd < end && (line[candidateEnd] == " " || line[candidateEnd] == "\t") {
                        let nextIdx = line.index(after: candidateEnd)
                        if nextIdx < end {
                            matchedSize = parsedSize
                            matchedDate = tradDate
                            dateEndIndex = candidateEnd
                            break
                        }
                    }
                }
            }
            sizeIdx += 1
        }

        guard let size = matchedSize, let endOfDate = dateEndIndex else {
            return nil
        }

        // Skip strictly ONE delimiter space/tab after date/time so leading & trailing spaces in filenames are preserved.
        let nameStart = line.index(after: endOfDate)
        guard nameStart < end else { return nil }

        let rawName = line[nameStart..<end]
        let isSymlink = firstChar == "l"
        let isDirectory = firstChar == "d"

        var name: String
        var symlinkTarget: String?
        if isSymlink, let arrowRange = rawName.range(of: " -> ") {
            name = String(rawName[..<arrowRange.lowerBound])
            symlinkTarget = String(rawName[arrowRange.upperBound...])
        } else {
            name = String(rawName)
        }

        // OpenSSH `ls -lna <dir>` prepends `<dir>/` to every entry; strip it if present.
        if !basePath.isEmpty && basePath != "." {
            let prefix = basePath == "/" ? "/" : "\(basePath)/"
            if name.hasPrefix(prefix) {
                name = String(name.dropFirst(prefix.count))
            }
        }

        guard !name.isEmpty else { return nil }

        let entry = SFTPEntry(
            name: name,
            fullPath: joinRemotePath(base: basePath, name: name),
            isDirectory: isDirectory,
            isSymlink: isSymlink,
            size: size,
            permissions: String(permissions),
            modifiedDate: matchedDate
        )
        return ParsedListingItem(entry: entry, symlinkTarget: symlinkTarget)
    }

    // MARK: - Zero-Allocation POSIX Date Parsing

    private static func currentLocalYear(for date: Date = Date()) -> Int {
        var now = time_t(date.timeIntervalSince1970)
        var localTM = tm()
        localtime_r(&now, &localTM)
        return Int(localTM.tm_year) + 1900
    }

    static func parseISODate(date: Substring, time: Substring) -> Date? {
        // Expected: YYYY-MM-DD and HH:MM or HH:MM:SS
        let dBytes = date.utf8
        guard dBytes.count == 10 else { return nil }
        let dIdx = dBytes.startIndex
        func dByte(_ offset: Int) -> UInt8 {
            dBytes[dBytes.index(dIdx, offsetBy: offset)]
        }
        guard dByte(4) == 45 && dByte(7) == 45 else { return nil } // '-'

        guard let year = parseDigits(dBytes, start: dIdx, count: 4),
              let month = parseDigits(dBytes, start: dBytes.index(dIdx, offsetBy: 5), count: 2),
              let day = parseDigits(dBytes, start: dBytes.index(dIdx, offsetBy: 8), count: 2)
        else {
            return nil
        }

        let tBytes = time.utf8
        guard tBytes.count == 5 || tBytes.count == 8 else { return nil }
        let tStart = tBytes.startIndex
        guard tBytes[tBytes.index(tStart, offsetBy: 2)] == 58 else { return nil } // ':'

        guard let hour = parseDigits(tBytes, start: tStart, count: 2),
              let minute = parseDigits(tBytes, start: tBytes.index(tStart, offsetBy: 3), count: 2)
        else {
            return nil
        }

        let second: Int
        if tBytes.count == 8 {
            guard tBytes[tBytes.index(tStart, offsetBy: 5)] == 58,
                  let sec = parseDigits(tBytes, start: tBytes.index(tStart, offsetBy: 6), count: 2)
            else {
                return nil
            }
            second = sec
        } else {
            second = 0
        }

        return makeLocalDate(year: year, month: month, day: day, hour: hour, minute: minute, second: second)
    }

    static func parseTraditionalDate(
        month: Substring,
        day: Substring,
        timeOrYear: Substring,
        currentYear: Int? = nil,
        referenceDate: Date? = nil
    ) -> Date? {
        guard let monthNum = parseMonthAbbreviation(month),
              let dayNum = parseSmallInt(day),
              dayNum >= 1 && dayNum <= 31
        else {
            return nil
        }

        let tyBytes = timeOrYear.utf8
        if let colonIndex = tyBytes.firstIndex(of: 58) { // ':'
            let hourSub = timeOrYear[..<colonIndex]
            let minSub = timeOrYear[tyBytes.index(after: colonIndex)...]
            guard (1...2).contains(hourSub.utf8.count),
                  minSub.utf8.count == 2,
                  let hour = parseSmallInt(hourSub),
                  let minute = parseSmallInt(minSub),
                  hour >= 0 && hour <= 23,
                  minute >= 0 && minute <= 59
            else {
                return nil
            }
            if let explicitYear = currentYear {
                return makeLocalDate(year: explicitYear, month: monthNum, day: dayNum, hour: hour, minute: minute, second: 0)
            }
            let now = referenceDate ?? Date()
            let localYear = currentLocalYear(for: now)
            if let candidate = makeLocalDate(year: localYear, month: monthNum, day: dayNum, hour: hour, minute: minute, second: 0) {
                if candidate.timeIntervalSince(now) > 172_800,
                   let rolledBack = makeLocalDate(year: localYear - 1, month: monthNum, day: dayNum, hour: hour, minute: minute, second: 0) {
                    return rolledBack
                }
                return candidate
            }
            return nil
        } else {
            guard tyBytes.count == 4,
                  let year = parseSmallInt(timeOrYear),
                  year >= 1970 && year <= 9999 else {
                return nil
            }
            return makeLocalDate(year: year, month: monthNum, day: dayNum, hour: 0, minute: 0, second: 0)
        }
    }

    private static func parseMonthAbbreviation(_ month: Substring) -> Int? {
        let bytes = month.utf8
        guard bytes.count == 3 else { return nil }
        let i0 = bytes.startIndex
        let i1 = bytes.index(after: i0)
        let i2 = bytes.index(after: i1)

        @inline(__always)
        func lower(_ b: UInt8) -> UInt8 {
            (b >= 65 && b <= 90) ? (b &+ 32) : b
        }

        let code = (UInt32(lower(bytes[i0])) << 16) | (UInt32(lower(bytes[i1])) << 8) | UInt32(lower(bytes[i2]))
        switch code {
        case 0x6A616E: return 1  // jan
        case 0x666562: return 2  // feb
        case 0x6D6172: return 3  // mar
        case 0x617072: return 4  // apr
        case 0x6D6179: return 5  // may
        case 0x6A756E: return 6  // jun
        case 0x6A756C: return 7  // jul
        case 0x617567: return 8  // aug
        case 0x736570: return 9  // sep
        case 0x6F6374: return 10 // oct
        case 0x6E6F76: return 11 // nov
        case 0x646563: return 12 // dec
        default: return nil
        }
    }

    private static func parseDigits(_ view: Substring.UTF8View, start: Substring.UTF8View.Index, count: Int) -> Int? {
        var value = 0
        var idx = start
        for _ in 0..<count {
            let b = view[idx]
            guard b >= 48 && b <= 57 else { return nil }
            value = value * 10 + Int(b - 48)
            idx = view.index(after: idx)
        }
        return value
    }

    private static func parseSmallInt(_ sub: Substring) -> Int? {
        let bytes = sub.utf8
        guard !bytes.isEmpty && bytes.count <= 4 else { return nil }
        var value = 0
        for b in bytes {
            guard b >= 48 && b <= 57 else { return nil }
            value = value * 10 + Int(b - 48)
        }
        return value
    }

    private static func makeLocalDate(year: Int, month: Int, day: Int, hour: Int, minute: Int, second: Int) -> Date? {
        guard (1970...9999).contains(year),
              (1...12).contains(month),
              (1...31).contains(day),
              (0...23).contains(hour),
              (0...59).contains(minute),
              (0...60).contains(second)
        else {
            return nil
        }
        var timeStruct = tm()
        timeStruct.tm_year = Int32(year - 1900)
        timeStruct.tm_mon = Int32(month - 1)
        timeStruct.tm_mday = Int32(day)
        timeStruct.tm_hour = Int32(hour)
        timeStruct.tm_min = Int32(minute)
        timeStruct.tm_sec = Int32(second)
        timeStruct.tm_isdst = -1
        let epoch = Darwin.mktime(&timeStruct)
        guard epoch != -1 else { return nil }
        return Date(timeIntervalSince1970: TimeInterval(epoch))
    }
}

private final class SFTPProgressTracker: @unchecked Sendable {
    private let lock = NSLock()
    private let fileName: String
    private let knownTotalBytes: Int64?
    private let localPartURL: URL?
    private let progressHandler: @Sendable (SFTPTransferProgress) -> Void
    private var tailBuffer = ""
    private var lastPercent = 0
    private var lastEmitTime: CFAbsoluteTime = 0

    init(
        fileName: String,
        knownTotalBytes: Int64?,
        localPartURL: URL?,
        progressHandler: @escaping @Sendable (SFTPTransferProgress) -> Void
    ) {
        self.fileName = fileName
        self.knownTotalBytes = knownTotalBytes
        self.localPartURL = localPartURL
        self.progressHandler = progressHandler
    }

    func consume(_ chunk: Data) {
        let text = String(decoding: chunk, as: UTF8.self)
        guard !text.isEmpty else { return }

        var eventToEmit: SFTPTransferProgress?
        lock.lock()
        tailBuffer.append(text)
        if tailBuffer.count > 2048 {
            tailBuffer.removeFirst(tailBuffer.count - 2048)
        }
        if let pct = Self.extractLatestPercent(in: tailBuffer), pct > lastPercent, pct < 100 {
            let now = CFAbsoluteTimeGetCurrent()
            if now - lastEmitTime >= 0.05 || pct - lastPercent >= 5 {
                lastPercent = pct
                lastEmitTime = now
                let fraction = Double(pct) / 100.0
                let transferred: Int64
                let total: Int64
                if let knownTotalBytes, knownTotalBytes > 0 {
                    total = knownTotalBytes
                    transferred = Int64((Double(knownTotalBytes) * fraction).rounded())
                } else if let localPartURL,
                          let attrs = try? FileManager.default.attributesOfItem(atPath: localPartURL.path),
                          let partSize = (attrs[.size] as? NSNumber)?.int64Value,
                          partSize > 0 {
                    transferred = partSize
                    total = max(partSize, Int64((Double(partSize) / fraction).rounded()))
                } else {
                    transferred = 0
                    total = 0
                }
                eventToEmit = SFTPTransferProgress(
                    fileName: fileName,
                    bytesTransferred: transferred,
                    totalBytes: total,
                    fractionCompleted: fraction
                )
            }
        }
        lock.unlock()

        if let eventToEmit {
            progressHandler(eventToEmit)
        }
    }

    private static func extractLatestPercent(in text: String) -> Int? {
        var latest: Int?
        var idx = text.startIndex
        while idx < text.endIndex {
            if text[idx] == "%" {
                var start = idx
                var digits = 0
                while start > text.startIndex && digits < 3 {
                    let prev = text.index(before: start)
                    if text[prev].isASCII && text[prev].isNumber {
                        start = prev
                        digits += 1
                    } else {
                        break
                    }
                }
                if digits > 0, let val = Int(text[start..<idx]), (0...100).contains(val) {
                    latest = val
                }
            }
            idx = text.index(after: idx)
        }
        return latest
    }
}
