import Foundation

public enum AuthMethod: String, Codable, Sendable, CaseIterable {
    case sshAgent
    case privateKey
    case password
}

public struct HostGroup: Identifiable, Codable, Hashable, Sendable {
    public var id: UUID
    public var name: String
    public var icon: String
    public var defaultUsername: String?
    public var defaultPort: Int?
    public var defaultKeyId: UUID?
    public var sortOrder: Int

    public init(
        id: UUID = UUID(),
        name: String,
        icon: String = "folder.fill",
        defaultUsername: String? = nil,
        defaultPort: Int? = nil,
        defaultKeyId: UUID? = nil,
        sortOrder: Int = 0
    ) {
        self.id = id
        self.name = name
        self.icon = icon
        self.defaultUsername = defaultUsername
        self.defaultPort = defaultPort
        self.defaultKeyId = defaultKeyId
        self.sortOrder = sortOrder
    }
}

public struct Host: Identifiable, Codable, Hashable, Sendable {
    public var id: UUID
    public var label: String
    public var hostname: String
    public var port: Int
    public var username: String
    public var authMethod: AuthMethod
    public var keyId: UUID?
    public var passwordSecretId: String?
    public var groupId: UUID?
    public var jumpHostId: UUID?
    public var tags: [String]
    public var startupSnippet: String?
    public var themeId: String?
    public var keepAliveSeconds: Int
    public var compression: Bool
    public var isFavorite: Bool
    public var sortOrder: Int?
    public var lastConnectedAt: Date?
    public var notes: String
    public var createdAt: Date
    public var updatedAt: Date

    public init(
        id: UUID = UUID(),
        label: String,
        hostname: String,
        port: Int = 22,
        username: String = "root",
        authMethod: AuthMethod = .sshAgent,
        keyId: UUID? = nil,
        passwordSecretId: String? = nil,
        groupId: UUID? = nil,
        jumpHostId: UUID? = nil,
        tags: [String] = [],
        startupSnippet: String? = nil,
        themeId: String? = nil,
        keepAliveSeconds: Int = 30,
        compression: Bool = false,
        isFavorite: Bool = false,
        sortOrder: Int? = nil,
        lastConnectedAt: Date? = nil,
        notes: String = "",
        createdAt: Date = Date(),
        updatedAt: Date = Date()
    ) {
        self.id = id
        self.label = label
        self.hostname = hostname
        self.port = port
        self.username = username
        self.authMethod = authMethod
        self.keyId = keyId
        self.passwordSecretId = passwordSecretId
        self.groupId = groupId
        self.jumpHostId = jumpHostId
        self.tags = tags
        self.startupSnippet = startupSnippet
        self.themeId = themeId
        self.keepAliveSeconds = keepAliveSeconds
        self.compression = compression
        self.isFavorite = isFavorite
        self.sortOrder = sortOrder
        self.lastConnectedAt = lastConnectedAt
        self.notes = notes
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }

    public static func displaySort(_ lhs: Host, _ rhs: Host) -> Bool {
        switch (lhs.sortOrder, rhs.sortOrder) {
        case let (lOrder?, rOrder?):
            if lOrder != rOrder { return lOrder < rOrder }
            return lhs.label.localizedCaseInsensitiveCompare(rhs.label) == .orderedAscending
        case (_?, nil):
            return true
        case (nil, _?):
            return false
        case (nil, nil):
            if lhs.isFavorite != rhs.isFavorite { return lhs.isFavorite && !rhs.isFavorite }
            let ld = lhs.lastConnectedAt ?? .distantPast
            let rd = rhs.lastConnectedAt ?? .distantPast
            if ld != rd { return ld > rd }
            return lhs.label.localizedCaseInsensitiveCompare(rhs.label) == .orderedAscending
        }
    }
}

public struct SSHKeyEntry: Identifiable, Codable, Hashable, Sendable {
    public var id: UUID
    public var label: String
    public var privateKeyPath: String
    public var publicKeyContent: String
    public var keyType: String
    public var fingerprint: String
    public var passphraseSecretId: String?
    public var createdAt: Date

    public init(
        id: UUID = UUID(),
        label: String,
        privateKeyPath: String,
        publicKeyContent: String = "",
        keyType: String = "ed25519",
        fingerprint: String = "",
        passphraseSecretId: String? = nil,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.label = label
        self.privateKeyPath = privateKeyPath
        self.publicKeyContent = publicKeyContent
        self.keyType = keyType
        self.fingerprint = fingerprint
        self.passphraseSecretId = passphraseSecretId
        self.createdAt = createdAt
    }
}

public struct Snippet: Identifiable, Codable, Hashable, Sendable {
    public var id: UUID
    public var label: String
    public var command: String
    public var category: String
    public var subCategory: String?
    public var tags: [String]
    public var autoExecute: Bool
    public var scope: SnippetScope
    public var usageCount: Int
    public var lastUsedAt: Date?
    public var createdAt: Date
    public var updatedAt: Date

    public static func normalizeCategory(_ raw: String, fallback: String = "通用") -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? fallback : trimmed
    }

    public static func normalizeSubCategory(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    public var normalizedSubCategory: String? {
        Self.normalizeSubCategory(subCategory)
    }

    public var categoryDisplayPath: String {
        let primary = Self.normalizeCategory(category, fallback: "未分组")
        if let sub = normalizedSubCategory {
            return "\(primary) / \(sub)"
        }
        return primary
    }

    public init(
        id: UUID = UUID(),
        label: String,
        command: String,
        category: String = "General",
        subCategory: String? = nil,
        tags: [String] = [],
        autoExecute: Bool = true,
        scope: SnippetScope = .all,
        usageCount: Int = 0,
        lastUsedAt: Date? = nil,
        createdAt: Date = Date(),
        updatedAt: Date = Date()
    ) {
        self.id = id
        self.label = label
        self.command = command
        self.category = category
        self.subCategory = Self.normalizeSubCategory(subCategory)
        self.tags = tags
        self.autoExecute = autoExecute
        self.scope = scope
        self.usageCount = usageCount
        self.lastUsedAt = lastUsedAt
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }

    private enum CodingKeys: String, CodingKey {
        case id
        case label
        case command
        case category
        case subCategory
        case tags
        case autoExecute
        case scope
        case usageCount
        case lastUsedAt
        case createdAt
        case updatedAt
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try c.decode(UUID.self, forKey: .id)
        self.label = try c.decode(String.self, forKey: .label)
        self.command = try c.decode(String.self, forKey: .command)
        self.category = try c.decodeIfPresent(String.self, forKey: .category) ?? "General"
        self.subCategory = Self.normalizeSubCategory(try c.decodeIfPresent(String.self, forKey: .subCategory))
        self.tags = try c.decodeIfPresent([String].self, forKey: .tags) ?? []
        self.autoExecute = try c.decodeIfPresent(Bool.self, forKey: .autoExecute) ?? true
        self.scope = try c.decodeIfPresent(SnippetScope.self, forKey: .scope) ?? .all
        self.usageCount = try c.decodeIfPresent(Int.self, forKey: .usageCount) ?? 0
        self.lastUsedAt = try c.decodeIfPresent(Date.self, forKey: .lastUsedAt)
        self.createdAt = try c.decodeIfPresent(Date.self, forKey: .createdAt) ?? Date()
        self.updatedAt = try c.decodeIfPresent(Date.self, forKey: .updatedAt) ?? Date()
    }
}

public enum PortForwardDirection: String, Codable, Sendable, CaseIterable {
    case local
    case remote
    case dynamic
}

public struct PortForwardRule: Identifiable, Codable, Hashable, Sendable {
    public var id: UUID
    public var label: String
    public var hostId: UUID
    public var direction: PortForwardDirection
    public var bindAddress: String
    public var localPort: Int
    public var remoteHost: String
    public var remotePort: Int
    public var autoStart: Bool

    public init(
        id: UUID = UUID(),
        label: String,
        hostId: UUID,
        direction: PortForwardDirection = .local,
        bindAddress: String = "127.0.0.1",
        localPort: Int,
        remoteHost: String = "127.0.0.1",
        remotePort: Int = 0,
        autoStart: Bool = false
    ) {
        self.id = id
        self.label = label
        self.hostId = hostId
        self.direction = direction
        self.bindAddress = bindAddress
        self.localPort = localPort
        self.remoteHost = remoteHost
        self.remotePort = remotePort
        self.autoStart = autoStart
    }
}

public struct KnownHostEntry: Identifiable, Codable, Hashable, Sendable {
    public var id: String
    public var hostPattern: String
    public var keyType: String
    public var keyPreview: String
    public var lineNumber: Int

    public init(
        id: String,
        hostPattern: String,
        keyType: String,
        keyPreview: String,
        lineNumber: Int
    ) {
        self.id = id
        self.hostPattern = hostPattern
        self.keyType = keyType
        self.keyPreview = keyPreview
        self.lineNumber = lineNumber
    }
}

public enum CursorStyle: String, Codable, Sendable, CaseIterable {
    case block
    case bar
    case underline
}

public enum SnippetEnterBehavior: String, Codable, Sendable, CaseIterable {
    case insertAndRun
    case insertOnly
}

public enum VaultDisplayItemID: Hashable, Sendable {
    case localTerminal
    case host(UUID)

    public var dragPayload: String {
        switch self {
        case .localTerminal:
            return "local-terminal"
        case .host(let id):
            return id.uuidString
        }
    }

    public init?(dragPayload: String) {
        if dragPayload == "local-terminal" {
            self = .localTerminal
        } else if let uuid = UUID(uuidString: dragPayload) {
            self = .host(uuid)
        } else {
            return nil
        }
    }
}

public enum VaultDisplayEntry: Identifiable, Hashable, Sendable {
    case localTerminal
    case host(Host)

    public var id: VaultDisplayItemID {
        switch self {
        case .localTerminal:
            return .localTerminal
        case .host(let host):
            return .host(host.id)
        }
    }
}

public struct AppSettings: Codable, Hashable, Sendable {
    public var themeId: String
    public var appearanceMode: String
    public var fontFamily: String
    public var fontSize: Double
    public var lineHeight: Double
    public var cursorStyle: CursorStyle
    public var copyOnSelect: Bool
    public var rightClickToPaste: Bool
    public var inlineSnippetsEnabled: Bool
    public var inlineSnippetMinChars: Int
    public var inlineSnippetMaxResults: Int
    public var snippetEnterBehavior: SnippetEnterBehavior
    public var defaultShell: String
    public var showHostAddress: Bool
    public var showLocalTerminalCard: Bool
    public var localTerminalSortOrder: Int?
    public var automaticallyCheckForUpdates: Bool
    public var lastUpdateCheckAt: Date?
    public var skippedUpdateVersion: String?

    public init(
        themeId: String = "termflow-midnight",
        appearanceMode: String = "dark",
        fontFamily: String = "SF Mono",
        fontSize: Double = 13.5,
        lineHeight: Double = 1.25,
        cursorStyle: CursorStyle = .block,
        copyOnSelect: Bool = true,
        rightClickToPaste: Bool = true,
        inlineSnippetsEnabled: Bool = true,
        inlineSnippetMinChars: Int = 2,
        inlineSnippetMaxResults: Int = 8,
        snippetEnterBehavior: SnippetEnterBehavior = .insertAndRun,
        defaultShell: String = "/bin/zsh",
        showHostAddress: Bool = false,
        showLocalTerminalCard: Bool = true,
        localTerminalSortOrder: Int? = nil,
        automaticallyCheckForUpdates: Bool = true,
        lastUpdateCheckAt: Date? = nil,
        skippedUpdateVersion: String? = nil
    ) {
        self.themeId = themeId
        self.appearanceMode = appearanceMode
        self.fontFamily = fontFamily
        self.fontSize = fontSize
        self.lineHeight = lineHeight
        self.cursorStyle = cursorStyle
        self.copyOnSelect = copyOnSelect
        self.rightClickToPaste = rightClickToPaste
        self.inlineSnippetsEnabled = inlineSnippetsEnabled
        self.inlineSnippetMinChars = inlineSnippetMinChars
        self.inlineSnippetMaxResults = inlineSnippetMaxResults
        self.snippetEnterBehavior = snippetEnterBehavior
        self.defaultShell = defaultShell
        self.showHostAddress = showHostAddress
        self.showLocalTerminalCard = showLocalTerminalCard
        self.localTerminalSortOrder = localTerminalSortOrder
        self.automaticallyCheckForUpdates = automaticallyCheckForUpdates
        self.lastUpdateCheckAt = lastUpdateCheckAt
        self.skippedUpdateVersion = skippedUpdateVersion
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.themeId = try container.decodeIfPresent(String.self, forKey: .themeId) ?? "termflow-midnight"
        self.appearanceMode = try container.decodeIfPresent(String.self, forKey: .appearanceMode) ?? "dark"
        self.fontFamily = try container.decodeIfPresent(String.self, forKey: .fontFamily) ?? "SF Mono"
        self.fontSize = try container.decodeIfPresent(Double.self, forKey: .fontSize) ?? 13.5
        self.lineHeight = try container.decodeIfPresent(Double.self, forKey: .lineHeight) ?? 1.25
        self.cursorStyle = try container.decodeIfPresent(CursorStyle.self, forKey: .cursorStyle) ?? .block
        self.copyOnSelect = try container.decodeIfPresent(Bool.self, forKey: .copyOnSelect) ?? true
        self.rightClickToPaste = try container.decodeIfPresent(Bool.self, forKey: .rightClickToPaste) ?? true
        self.inlineSnippetsEnabled = try container.decodeIfPresent(Bool.self, forKey: .inlineSnippetsEnabled) ?? true
        self.inlineSnippetMinChars = try container.decodeIfPresent(Int.self, forKey: .inlineSnippetMinChars) ?? 2
        self.inlineSnippetMaxResults = try container.decodeIfPresent(Int.self, forKey: .inlineSnippetMaxResults) ?? 8
        self.snippetEnterBehavior = try container.decodeIfPresent(SnippetEnterBehavior.self, forKey: .snippetEnterBehavior) ?? .insertAndRun
        self.defaultShell = try container.decodeIfPresent(String.self, forKey: .defaultShell) ?? "/bin/zsh"
        self.showHostAddress = try container.decodeIfPresent(Bool.self, forKey: .showHostAddress) ?? false
        self.showLocalTerminalCard = try container.decodeIfPresent(Bool.self, forKey: .showLocalTerminalCard) ?? true
        self.localTerminalSortOrder = try container.decodeIfPresent(Int.self, forKey: .localTerminalSortOrder)
        self.automaticallyCheckForUpdates = try container.decodeIfPresent(Bool.self, forKey: .automaticallyCheckForUpdates) ?? true
        self.lastUpdateCheckAt = try container.decodeIfPresent(Date.self, forKey: .lastUpdateCheckAt)
        self.skippedUpdateVersion = try container.decodeIfPresent(String.self, forKey: .skippedUpdateVersion)
    }
}

public struct TerminalTheme: Identifiable, Codable, Hashable, Sendable {
    public var id: String
    public var name: String
    public var isDark: Bool
    public var backgroundHex: String
    public var foregroundHex: String
    public var cursorHex: String
    public var selectionHex: String
    public var accentHex: String
    public var ansiPaletteHex: [String]

    public init(
        id: String,
        name: String,
        isDark: Bool,
        backgroundHex: String,
        foregroundHex: String,
        cursorHex: String,
        selectionHex: String,
        accentHex: String,
        ansiPaletteHex: [String]
    ) {
        self.id = id
        self.name = name
        self.isDark = isDark
        self.backgroundHex = backgroundHex
        self.foregroundHex = foregroundHex
        self.cursorHex = cursorHex
        self.selectionHex = selectionHex
        self.accentHex = accentHex
        self.ansiPaletteHex = ansiPaletteHex
    }
}

public struct VaultSnapshot: Codable, Sendable {
    public var schemaVersion: Int
    public var groups: [HostGroup]
    public var hosts: [Host]
    public var keys: [SSHKeyEntry]
    public var snippets: [Snippet]
    public var portForwards: [PortForwardRule]
    public var settings: AppSettings

    public init(
        schemaVersion: Int = 1,
        groups: [HostGroup] = [],
        hosts: [Host] = [],
        keys: [SSHKeyEntry] = [],
        snippets: [Snippet] = [],
        portForwards: [PortForwardRule] = [],
        settings: AppSettings = AppSettings()
    ) {
        self.schemaVersion = schemaVersion
        self.groups = groups
        self.hosts = hosts
        self.keys = keys
        self.snippets = snippets
        self.portForwards = portForwards
        self.settings = settings
    }
}
