import CryptoKit
import Darwin
import Foundation
import Security

public protocol SecretStore: Sendable {
    func saveSecret(_ value: String, forKey key: String) throws
    func loadSecret(forKey key: String) throws -> String?
    func deleteSecret(forKey key: String) throws
}

public enum SecretStoreError: Error, LocalizedError, Sendable {
    case encodingFailed
    case decodingFailed
    case keychainFailure(status: OSStatus)
    case corruptKeyFile(String)

    public var errorDescription: String? {
        switch self {
        case .encodingFailed:
            return "Failed to encode secret as UTF-8."
        case .decodingFailed:
            return "Failed to decode secret as UTF-8."
        case .keychainFailure(let status):
            let message = (SecCopyErrorMessageString(status, nil) as String?) ?? "OSStatus \(status)"
            return "Keychain operation failed: \(message)"
        case .corruptKeyFile(let detail):
            return "Secret store key file is corrupt or unreadable: \(detail)"
        }
    }
}

public final class KeychainSecretStore: SecretStore {
    public let service: String

    public init(service: String = "com.termflow.secrets") {
        self.service = service
    }

    public func saveSecret(_ value: String, forKey key: String) throws {
        guard let data = value.data(using: .utf8) else {
            throw SecretStoreError.encodingFailed
        }

        let baseQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key
        ]

        let attributesToUpdate: [String: Any] = [
            kSecValueData as String: data
        ]

        let updateStatus = SecItemUpdate(baseQuery as CFDictionary, attributesToUpdate as CFDictionary)
        if updateStatus == errSecSuccess {
            return
        }

        if updateStatus == errSecItemNotFound {
            var addQuery = baseQuery
            addQuery[kSecValueData as String] = data
            addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            let addStatus = SecItemAdd(addQuery as CFDictionary, nil)
            if addStatus == errSecDuplicateItem {
                let retryStatus = SecItemUpdate(baseQuery as CFDictionary, attributesToUpdate as CFDictionary)
                if retryStatus == errSecSuccess {
                    return
                }
                throw SecretStoreError.keychainFailure(status: retryStatus)
            }
            if addStatus != errSecSuccess {
                throw SecretStoreError.keychainFailure(status: addStatus)
            }
            return
        }

        throw SecretStoreError.keychainFailure(status: updateStatus)
    }

    public func loadSecret(forKey key: String) throws -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]

        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecItemNotFound {
            return nil
        }
        guard status == errSecSuccess else {
            throw SecretStoreError.keychainFailure(status: status)
        }
        guard let data = item as? Data, let value = String(data: data, encoding: .utf8) else {
            throw SecretStoreError.decodingFailed
        }
        return value
    }

    public func deleteSecret(forKey key: String) throws {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key
        ]

        let status = SecItemDelete(query as CFDictionary)
        if status != errSecSuccess && status != errSecItemNotFound {
            throw SecretStoreError.keychainFailure(status: status)
        }
    }
}

public final class LocalEncryptedSecretStore: SecretStore, @unchecked Sendable {
    private let lock = NSLock()
    private let directory: URL
    private let keyFileURL: URL
    private let storeFileURL: URL

    public init(directory: URL) {
        self.directory = directory
        self.keyFileURL = directory.appendingPathComponent("secrets.key", isDirectory: false)
        self.storeFileURL = directory.appendingPathComponent("secrets.enc", isDirectory: false)
    }

    public func saveSecret(_ value: String, forKey key: String) throws {
        lock.lock()
        defer { lock.unlock() }
        var map = try loadMapLocked()
        map[key] = value
        try saveMapLocked(map)
    }

    public func loadSecret(forKey key: String) throws -> String? {
        lock.lock()
        defer { lock.unlock() }
        let map = try loadMapLocked()
        return map[key]
    }

    public func deleteSecret(forKey key: String) throws {
        lock.lock()
        defer { lock.unlock() }
        var map = try loadMapLocked()
        guard map.removeValue(forKey: key) != nil else { return }
        try saveMapLocked(map)
    }

    private func loadOrCreateKeyLocked() throws -> SymmetricKey {
        let fm = FileManager.default
        if fm.fileExists(atPath: keyFileURL.path) {
            do {
                let keyData = try Data(contentsOf: keyFileURL)
                if keyData.count == 32 {
                    return SymmetricKey(data: keyData)
                }
                let backupName = Self.backupCorruptKey(at: keyFileURL, in: directory)
                let backupInfo = backupName.map { "Backed up original key to \($0)." } ?? "Failed to create backup."
                throw SecretStoreError.corruptKeyFile("Invalid key length \(keyData.count) bytes (expected 32). \(backupInfo)")
            } catch let error as SecretStoreError {
                throw error
            } catch {
                let backupName = Self.backupCorruptKey(at: keyFileURL, in: directory)
                let backupInfo = backupName.map { "Backed up original key to \($0)." } ?? "Failed to create backup."
                throw SecretStoreError.corruptKeyFile("\(error.localizedDescription). \(backupInfo)")
            }
        }
        try fm.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let key = SymmetricKey(size: .bits256)
        let rawData = key.withUnsafeBytes { Data($0) }
        try Self.writeAtomicSecureFile(data: rawData, to: keyFileURL, mode: 0o600)
        return key
    }

    private func loadMapLocked() throws -> [String: String] {
        let fm = FileManager.default
        guard fm.fileExists(atPath: storeFileURL.path) else {
            return [:]
        }
        let combined = try Data(contentsOf: storeFileURL)
        guard !combined.isEmpty else { return [:] }
        if !fm.fileExists(atPath: keyFileURL.path) {
            throw SecretStoreError.corruptKeyFile("secrets.key is missing while secrets.enc exists.")
        }
        let key = try loadOrCreateKeyLocked()
        let sealedBox = try AES.GCM.SealedBox(combined: combined)
        let plaintext = try AES.GCM.open(sealedBox, using: key)
        return try JSONDecoder().decode([String: String].self, from: plaintext)
    }

    private func saveMapLocked(_ map: [String: String]) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let key = try loadOrCreateKeyLocked()
        let plaintext = try JSONEncoder().encode(map)
        let sealedBox = try AES.GCM.seal(plaintext, using: key)
        guard let combined = sealedBox.combined else {
            throw SecretStoreError.encodingFailed
        }
        try Self.writeAtomicSecureFile(data: combined, to: storeFileURL, mode: 0o600)
    }

    private static func backupCorruptKey(at keyURL: URL, in directory: URL) -> String? {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyyMMdd-HHmmss-SSS"
        let stamp = formatter.string(from: Date())
        let fm = FileManager.default
        var backupName = "secrets.key.corrupt-\(stamp)"
        var backupURL = directory.appendingPathComponent(backupName, isDirectory: false)
        if fm.fileExists(atPath: backupURL.path) {
            backupName = "secrets.key.corrupt-\(stamp)-\(UUID().uuidString.prefix(8))"
            backupURL = directory.appendingPathComponent(backupName, isDirectory: false)
        }
        do {
            if let data = try? Data(contentsOf: keyURL) {
                try writeAtomicSecureFile(data: data, to: backupURL, mode: 0o600)
            } else {
                try fm.copyItem(at: keyURL, to: backupURL)
                try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: backupURL.path)
            }
            return backupName
        } catch {
            return nil
        }
    }

    private static func writeAtomicSecureFile(data: Data, to destinationURL: URL, mode: mode_t = 0o600) throws {
        let dir = destinationURL.deletingLastPathComponent()
        let tempURL = dir.appendingPathComponent(".\(destinationURL.lastPathComponent).tmp-\(UUID().uuidString)")
        let fd = Darwin.open(tempURL.path, O_WRONLY | O_CREAT | O_EXCL, mode)
        guard fd >= 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        var succeeded = false
        defer {
            _ = Darwin.close(fd)
            if !succeeded {
                _ = Darwin.unlink(tempURL.path)
            }
        }
        _ = Darwin.fchmod(fd, mode)
        try data.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return }
            var offset = 0
            let total = rawBuf.count
            while offset < total {
                let written = Darwin.write(fd, base.advanced(by: offset), total - offset)
                if written < 0 {
                    if errno == EINTR { continue }
                    throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
                }
                offset += written
            }
        }
        _ = Darwin.fsync(fd)
        if Darwin.rename(tempURL.path, destinationURL.path) != 0 {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        succeeded = true
    }
}

public final class InMemorySecretStore: SecretStore, @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String: String] = [:]

    public init(initialSecrets: [String: String] = [:]) {
        self.storage = initialSecrets
    }

    public func saveSecret(_ value: String, forKey key: String) throws {
        lock.lock()
        defer { lock.unlock() }
        storage[key] = value
    }

    public func loadSecret(forKey key: String) throws -> String? {
        lock.lock()
        defer { lock.unlock() }
        return storage[key]
    }

    public func deleteSecret(forKey key: String) throws {
        lock.lock()
        defer { lock.unlock() }
        storage.removeValue(forKey: key)
    }
}
