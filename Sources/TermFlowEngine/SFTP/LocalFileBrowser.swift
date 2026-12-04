import Foundation
import TermFlowCore

public struct LocalFileBrowser: Sendable {
    public init() {}

    public func listDirectory(at url: URL) throws -> [SFTPEntry] {
        let fm = FileManager.default
        let keys: [URLResourceKey] = [
            .isDirectoryKey,
            .isSymbolicLinkKey,
            .fileSizeKey,
            .contentModificationDateKey
        ]

        let items = try fm.contentsOfDirectory(
            at: url,
            includingPropertiesForKeys: keys,
            options: []
        )

        let keySet = Set(keys)
        var entries: [SFTPEntry] = []
        entries.reserveCapacity(items.count)

        for itemURL in items {
            let name = itemURL.lastPathComponent
            if name == "." || name == ".." {
                continue
            }

            let values = try? itemURL.resourceValues(forKeys: keySet)
            let attrs = try? fm.attributesOfItem(atPath: itemURL.path)

            let isSymlink = values?.isSymbolicLink ?? ((attrs?[.type] as? FileAttributeType) == .typeSymbolicLink)
            var isDirectory = values?.isDirectory ?? ((attrs?[.type] as? FileAttributeType) == .typeDirectory)
            if isSymlink && !isDirectory {
                var dirFlag: ObjCBool = false
                if fm.fileExists(atPath: itemURL.path, isDirectory: &dirFlag) {
                    isDirectory = dirFlag.boolValue
                }
            }

            let size = Int64(values?.fileSize ?? (attrs?[.size] as? Int ?? 0))
            let modifiedDate = values?.contentModificationDate ?? (attrs?[.modificationDate] as? Date)
            let posixMode = (attrs?[.posixPermissions] as? Int) ?? (isDirectory ? 0o755 : 0o644)
            let permissions = formatPermissions(
                mode: posixMode,
                isDirectory: isDirectory,
                isSymlink: isSymlink,
                fileType: attrs?[.type] as? FileAttributeType
            )

            entries.append(
                SFTPEntry(
                    name: name,
                    fullPath: itemURL.path,
                    isDirectory: isDirectory,
                    isSymlink: isSymlink,
                    size: size,
                    permissions: permissions,
                    modifiedDate: modifiedDate
                )
            )
        }

        return entries.sorted { lhs, rhs in
            if lhs.isDirectory != rhs.isDirectory {
                return lhs.isDirectory && !rhs.isDirectory
            }
            return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
        }
    }

    private func formatPermissions(
        mode: Int,
        isDirectory: Bool,
        isSymlink: Bool,
        fileType: FileAttributeType?
    ) -> String {
        let prefix: Character
        if isSymlink {
            prefix = "l"
        } else if isDirectory {
            prefix = "d"
        } else if fileType == .typeSocket {
            prefix = "s"
        } else {
            prefix = "-"
        }
        let bits: [(Int, Character)] = [
            (0o400, "r"), (0o200, "w"), (0o100, "x"),
            (0o040, "r"), (0o020, "w"), (0o010, "x"),
            (0o004, "r"), (0o002, "w"), (0o001, "x")
        ]
        var result = String(prefix)
        for (mask, ch) in bits {
            result.append((mode & mask) != 0 ? ch : "-")
        }
        return result
    }
}
