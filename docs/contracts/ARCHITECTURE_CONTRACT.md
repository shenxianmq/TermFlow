# TermFlow — Architecture & Module Contract (Frozen)

## 1. Product Goal & Personal-Only Scope
**TermFlow** is a pure-native macOS personal SSH / Terminal / SFTP client (Swift 6.0 + SwiftUI + AppKit + SwiftTerm) inspired by Termius personal edition, stripped of all team/organization/cloud-subscription bloat, engineered for zero-lag 120Hz interaction and first-class **Inline Terminal Snippets Autocomplete**.

### Personal Feature Scope (Included)
1. **Hosts Vault & Groups**: Folders/groups, tags, favorites/recent, quick filter, per-host theme override, Jump Host (ProxyJump), startup command/snippet, KeepAlive, `~/.ssh/config` read-only import.
2. **Inline Terminal Snippets Autocomplete (Headline Feature)**:
   - Triggered live while typing in any SSH or Local Shell terminal (e.g. typing `pu` displays a floating popover anchored directly beneath the active cursor cell).
   - Fuzzy/substring/prefix match with exact character highlight ranges (e.g. `vi ~/.ssh/id_rsa.pub`, `docker pull ...`, `git pull origin main`, `docker push ...`).
   - Instant keyboard UX: `↑/↓` navigate, `Enter` inserts & executes (or insert-only per setting, showing `↵` badge on selected row), `Tab` inserts without newline for argument editing, `Esc` dismisses cleanly.
   - Smart buffer replacement: deletes the exact typed prefix/token via backspaces (`\u{7f}`) before injecting the snippet command.
   - Variable placeholder expansion (`{{var}}` or `{{var:default}}`): lightweight inline prompt when a selected snippet has variables.
   - Automatic safety suppression: NEVER pops up in alternate screen buffer (`vim`, `htop`, `less`, `tmux`, `nano`) or when password/passphrase prompt is detected.
3. **Snippets Manager**: Full CRUD, labels, folders/tags, usage frequency/recency boosting, quick run in active terminal, right-side collapsible drawer in terminal workspace.
4. **Multi-Tab & Split-Pane Native Terminal**: Integrated titlebar tab strip (`Vaults` | `SFTP` | active terminal tabs | `+` | Command Palette | Snippets Drawer), Local Shell (`zsh`) + SSH sessions, horizontal/vertical split panes, terminal search (`Cmd+F`), reconnect banner, clickable URLs, quick jump to SFTP for active host.
5. **Dual-Pane SFTP File Manager**: Local (left) ↔ Remote (right) file browser, upload/download with progress, mkdir, rename, delete, chmod, inline quick text editor for config files, drag & drop.
6. **Port Forwarding (SSH Tunnels)**: Local (`-L`), Remote (`-R`), Dynamic SOCKS5 (`-D`) rules tied to hosts with one-click start/stop, live state & error reporting, auto-cleanup on exit.
7. **Secrets Store, SSH Keys & Known Hosts**: Import existing SSH keys (`~/.ssh/` read-only reference or copy), generate new Ed25519/RSA keypairs, store passwords/passphrases by default in `LocalEncryptedSecretStore` (AES-256-GCM `secrets.enc` paired with `0600` `secrets.key` inside the data directory to avoid macOS Keychain authorization prompts across Ad-Hoc re-signed builds), while retaining `KeychainSecretStore` (`Security` framework) as an optional `SecretStore` implementation and `InMemorySecretStore` for tests; plain JSON vault exports exclude secret material; view & prune `~/.ssh/known_hosts` stale entries.
8. **Themes, Typography & Local Backup**: TermFlow Midnight (Termius-inspired deep slate dark default), Dracula, Tokyo Night, Catppuccin Mocha, Nord, Solarized Dark, Clean Light; JetBrains Mono/SF Mono/Menlo font & size controls; local JSON vault export/import (no forced cloud).
9. **Command Palette (`Cmd+K`)**: Instant fuzzy jump across Hosts, Snippets, SFTP, Local Shell, Port Forwards.

### Explicitly Excluded
- No teams, organizations, shared vaults, RBAC, audit logs, billing/paywalls, or mandatory cloud accounts.

---

## 2. Hard Constraints & Safety Boundaries
- **Read-Only `~/.ssh/`**: Importers NEVER modify `~/.ssh/config` or existing private key files. KnownHosts deletion only acts on the explicitly configured path (default `~/.ssh/known_hosts`, overrideable in tests via `KnownHostsManager(path:)`).
- **Isolated Data Directory**: `VaultStore` respects `ProcessInfo.processInfo.environment["TERMFLOW_DATA_DIR"]`, falling back to `~/Library/Application Support/TermFlow/`. All tests & E2E runs MUST set an isolated temporary directory.
- **No Secrets in CLI Args**: Passwords/passphrases are NEVER passed as command-line arguments to `ssh`/`sftp`. Password authentication uses an ephemeral `SSH_ASKPASS` helper pipe/script with `0700` permissions cleaned up immediately.
- **Main-Thread Smoothness**: Disk I/O, SSH/SFTP commands, and directory listings run off the main actor; `SnippetMatcher` completes 5,000-snippet matching in `< 5ms` p95.
- **Visual Rules**:
  - Default theme: Termius-inspired deep slate dark (`#1A1B26` / `#1E1E2E` canvas, `#252636` elevated panels, `#6366F1` / `#7C7CFF` accent). Clean Light option (`#F6F7F9` canvas, `#FFFFFF` cards, `#4F46E5` accent). NEVER yellowish cream + muddy green.
  - NO outer focus ring `box-shadow` / `.focusEffectDisabled()` violation when an input already shows accent border color.
  - Integrated macOS titlebar aligned with traffic lights, leaving `>= 96pt` continuous draggable empty space.
  - App icon (`Packaging/TermFlow.icns`): 1024×1024 canvas with ~9% safe transparent margin (~840×840 visible bounds matching macOS/Project Hub standard).

---

## 3. Module Ownership & Parallel Build Boundaries

| Module / Directory | Owner Worker | Allowed Write Paths | Forbidden Paths |
| :--- | :--- | :--- | :--- |
| `TermFlowCore` | `core-builder` | `Sources/TermFlowCore/**`, `Tests/TermFlowCoreTests/**` | `Sources/TermFlowEngine/**`, `Sources/TermFlowUI/**`, `Sources/TermFlow/**`, `Packaging/**`, `scripts/**` |
| `Packaging & E2E Harness` | `packaging-ops` | `Packaging/**`, `scripts/**` | `Sources/**`, `Tests/**`, `Package.swift` |
| `TermFlowEngine` | `engine-builder` | `Sources/TermFlowEngine/**`, `Tests/TermFlowEngineTests/**` | `Sources/TermFlowCore/**`, `Sources/TermFlowUI/**`, `Sources/TermFlow/**`, `Packaging/**` |
| `TermFlowUI & App` | `ui-architect` | `Sources/TermFlowUI/**`, `Sources/TermFlow/**`, `Tests/TermFlowUITests/**` | `Sources/TermFlowCore/**`, `Sources/TermFlowEngine/**`, `Packaging/**`, `scripts/**` |

> **Parallel SwiftPM Rule**: When building or testing while another worker may be active, ALWAYS pass `--scratch-path .build-<your-worker-name>` to `swift build` / `swift test` so `.build/` locks never collide. Remove temporary `.build-*` folders when done or leave cleanup to integration.

---

## 4. Frozen Public Swift API Contract (`TermFlowCore`)

All public model types MUST conform to `Sendable`, `Codable`, `Identifiable`, `Hashable` where appropriate (Swift 6 strict concurrency clean!).

### 4.1 Core Domain Models (`Sources/TermFlowCore/Models/`)
```swift
public enum AuthMethod: String, Codable, Sendable, CaseIterable {
    case sshAgent
    case privateKey
    case password
}

public struct HostGroup: Identifiable, Codable, Hashable, Sendable {
    public var id: UUID
    public var name: String
    public var icon: String // SF Symbol name
    public var defaultUsername: String?
    public var defaultPort: Int?
    public var defaultKeyId: UUID?
    public var sortOrder: Int
}

public struct Host: Identifiable, Codable, Hashable, Sendable {
    public var id: UUID
    public var label: String
    public var hostname: String
    public var port: Int // default 22
    public var username: String
    public var authMethod: AuthMethod
    public var keyId: UUID?
    public var passwordSecretId: String? // Keychain key reference
    public var groupId: UUID?
    public var jumpHostId: UUID? // ProxyJump target host ID
    public var tags: [String]
    public var startupSnippet: String?
    public var themeId: String?
    public var keepAliveSeconds: Int // default 30
    public var compression: Bool
    public var isFavorite: Bool
    public var lastConnectedAt: Date?
    public var notes: String
    public var createdAt: Date
    public var updatedAt: Date
}

public struct SSHKeyEntry: Identifiable, Codable, Hashable, Sendable {
    public var id: UUID
    public var label: String
    public var privateKeyPath: String
    public var publicKeyContent: String
    public var keyType: String // e.g. "ed25519", "rsa"
    public var fingerprint: String
    public var passphraseSecretId: String?
    public var createdAt: Date
}

public struct Snippet: Identifiable, Codable, Hashable, Sendable {
    public var id: UUID
    public var label: String
    public var command: String
    public var category: String
    public var tags: [String]
    public var autoExecute: Bool // default true on Enter
    public var usageCount: Int
    public var lastUsedAt: Date?
    public var createdAt: Date
    public var updatedAt: Date
}

public enum PortForwardDirection: String, Codable, Sendable, CaseIterable {
    case local   // -L bindHost:localPort:remoteHost:remotePort
    case remote  // -R bindHost:remotePort:localHost:localPort
    case dynamic // -D bindHost:localPort (SOCKS5)
}

public struct PortForwardRule: Identifiable, Codable, Hashable, Sendable {
    public var id: UUID
    public var label: String
    public var hostId: UUID
    public var direction: PortForwardDirection
    public var bindAddress: String // default "127.0.0.1"
    public var localPort: Int
    public var remoteHost: String // default "127.0.0.1"
    public var remotePort: Int
    public var autoStart: Bool
}

public struct KnownHostEntry: Identifiable, Codable, Hashable, Sendable {
    public var id: String // deterministic hash of line index + host
    public var hostPattern: String
    public var keyType: String
    public var keyPreview: String
    public var lineNumber: Int
}

public enum CursorStyle: String, Codable, Sendable, CaseIterable {
    case block, bar, underline
}

public enum SnippetEnterBehavior: String, Codable, Sendable, CaseIterable {
    case insertAndRun
    case insertOnly
}

public struct AppSettings: Codable, Hashable, Sendable {
    public var themeId: String // default "termflow-midnight"
    public var appearanceMode: String // "dark", "light", "system"
    public var fontFamily: String // default "Menlo" or "SF Mono"
    public var fontSize: Double // default 13.5
    public var lineHeight: Double // default 1.25
    public var cursorStyle: CursorStyle
    public var inlineSnippetsEnabled: Bool // default true
    public var inlineSnippetMinChars: Int // default 2
    public var inlineSnippetMaxResults: Int // default 8
    public var snippetEnterBehavior: SnippetEnterBehavior // default .insertAndRun
    public var defaultShell: String // default "/bin/zsh"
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
    public var ansiPaletteHex: [String] // exactly 16 hex strings
}

public struct VaultSnapshot: Codable, Sendable {
    public var schemaVersion: Int
    public var groups: [HostGroup]
    public var hosts: [Host]
    public var keys: [SSHKeyEntry]
    public var snippets: [Snippet]
    public var portForwards: [PortForwardRule]
    public var settings: AppSettings
}
```

### 4.2 Inline Snippet Engine (`Sources/TermFlowCore/Snippets/`)
```swift
public struct MatchRange: Codable, Hashable, Sendable {
    public var start: Int // UTF-16 offset in target string
    public var length: Int // UTF-16 length
}

public struct SnippetMatch: Identifiable, Hashable, Sendable {
    public var id: UUID { snippet.id }
    public var snippet: Snippet
    public var score: Double
    public var commandMatchRanges: [MatchRange]
    public var labelMatchRanges: [MatchRange]
}

public struct SnippetVariable: Hashable, Sendable {
    public var name: String
    public var defaultValue: String?
}

public final class SnippetMatcher: Sendable {
    public init()
    public func match(query: String, in snippets: [Snippet], limit: Int = 8) -> [SnippetMatch]
    public static func extractVariables(from command: String) -> [SnippetVariable]
    public static func expandVariables(in command: String, values: [String: String]) -> String
}

public struct TerminalInputState: Hashable, Sendable {
    public var currentLine: String
    public var isAlternateScreen: Bool
    public var isPasswordPrompt: Bool
    public var isDismissedForCurrentLine: Bool
    public var activeQuery: String { get } // trimmed or token query if eligible, else ""
    public var shouldShowPopup: Bool { get }
}

public final class TerminalInputTracker: @unchecked Sendable {
    public init(minQueryLength: Int = 2)
    public var minQueryLength: Int
    public var state: TerminalInputState { get }
    public func handleUserInputText(_ text: String)
    public func handleBackspace()
    public func handleWordBackspace()
    public func handleClearLine() // Ctrl+U / Ctrl+C
    public func handleEnter()
    public func handleNavigationInterrupt() // Left/Right/Home/End/Ctrl+A/Ctrl+E
    public func dismissCurrentLine()
    public func updateAlternateScreen(_ isAlternate: Bool)
    public func observeTerminalOutput(_ outputChunk: String) // detects password/passphrase prompts & prompt resets
    public func buildReplacementPayload(for command: String, execute: Bool) -> String
    public func reset()
}
```

### 4.3 Storage, Secrets & SSH Config (`Sources/TermFlowCore/Storage/`)
> **Secret Storage & Backup Contract**: `VaultStore` defaults to `LocalEncryptedSecretStore` (AES-256-GCM encrypted `secrets.enc` + `0600` `secrets.key` in `dataDirectory`) to prevent repeated macOS Keychain authorization dialogs when rebuilding Ad-Hoc signed binaries. `KeychainSecretStore` remains available as an optional `SecretStore` implementation, and `InMemorySecretStore` is used for tests. Plain JSON vault export (`exportSnapshotData()`) NEVER bundles secret material (`secrets.enc` / `secrets.key`); importing a JSON snapshot validates references, strips missing secret references, and returns diagnostics via `VaultImportReport`.

```swift
public protocol SecretStore: Sendable {
    func saveSecret(_ value: String, forKey key: String) throws
    func loadSecret(forKey key: String) throws -> String?
    func deleteSecret(forKey key: String) throws
}

public final class LocalEncryptedSecretStore: SecretStore { ... } // Default: AES-256-GCM secrets.enc + 0600 secrets.key
public final class KeychainSecretStore: SecretStore { ... }       // Optional macOS Keychain implementation
public final class InMemorySecretStore: SecretStore { ... }

public struct VaultImportReport: Sendable, Equatable {
    public var repairedReferencesCount: Int
    public var removedOrphanRulesCount: Int
    public var missingSecretsCount: Int
    public var missingKeyFilesCount: Int
}

@MainActor
public final class VaultStore: ObservableObject {
    @Published public var groups: [HostGroup]
    @Published public var hosts: [Host]
    @Published public var keys: [SSHKeyEntry]
    @Published public var snippets: [Snippet]
    @Published public var portForwards: [PortForwardRule]
    @Published public var settings: AppSettings

    public let dataDirectory: URL
    public let secrets: any SecretStore

    public init(dataDirectory: URL? = nil, secrets: (any SecretStore)? = nil, seedSampleDataIfEmpty: Bool = true)
    public func saveNow() throws
    public func exportSnapshotData() throws -> Data // Plain JSON metadata only; excludes secret material
    public func importSnapshotData(_ data: Data, merge: Bool) throws
    public func importSnapshotWithReport(_ data: Data, merge: Bool) throws -> VaultImportReport
    public func upsertHost(_ host: Host)
    public func deleteHost(id: UUID)
    public func markHostConnected(id: UUID)
    public func upsertGroup(_ group: HostGroup)
    public func deleteGroup(id: UUID)
    public func upsertSnippet(_ snippet: Snippet)
    public func deleteSnippet(id: UUID)
    public func recordSnippetUsage(id: UUID)
    public func upsertKey(_ key: SSHKeyEntry)
    public func deleteKey(id: UUID)
    public func upsertPortForward(_ rule: PortForwardRule)
    public func deletePortForward(id: UUID)
}

public struct SSHConfigImporter: Sendable {
    public init()
    public func parse(configText: String) -> [Host]
    public func importFromFile(at url: URL) throws -> [Host]
}

public struct KnownHostsManager: Sendable {
    public let fileURL: URL
    public init(fileURL: URL? = nil)
    public func loadEntries() throws -> [KnownHostEntry]
    public func removeEntry(lineNumber: Int) throws
}

public enum ThemeCatalog {
    public static let all: [TerminalTheme]
    public static func theme(id: String) -> TerminalTheme
}

public enum SampleDataFactory {
    public static func defaultSnapshot() -> VaultSnapshot
}
```

### 4.4 Engine Protocols (`Sources/TermFlowCore/Protocols/EngineProtocols.swift`)
Defined in `TermFlowCore` so `TermFlowEngine` and `TermFlowUI` can compile and test in parallel!
```swift
public struct SSHResolvedConfig: Sendable {
    public var host: Host
    public var jumpHost: Host?
    public var privateKeyPath: String?
    public var password: String?
    public var passphrase: String?
    public var extraSSHOptions: [String: String]
}

public struct SSHLaunchSpec: Sendable {
    public var executablePath: String
    public var arguments: [String]
    public var environment: [String: String]
    public var askPassCleanupPath: String?
}

public struct SFTPEntry: Identifiable, Hashable, Sendable {
    public var id: String { fullPath }
    public var name: String
    public var fullPath: String
    public var isDirectory: Bool
    public var isSymlink: Bool
    public var size: Int64
    public var permissions: String
    public var modifiedDate: Date?
}

public struct SFTPTransferProgress: Sendable {
    public var fileName: String
    public var bytesTransferred: Int64
    public var totalBytes: Int64
    public var fractionCompleted: Double
}

public enum TunnelStatus: Equatable, Sendable {
    case stopped
    case starting
    case running(pid: Int32)
    case failed(String)
}

public protocol SFTPServiceProtocol: Sendable {
    func listDirectory(config: SSHResolvedConfig, remotePath: String) async throws -> [SFTPEntry]
    func upload(config: SSHResolvedConfig, localURL: URL, remotePath: String, progress: (@Sendable (SFTPTransferProgress) -> Void)?) async throws
    func download(config: SSHResolvedConfig, remotePath: String, localURL: URL, progress: (@Sendable (SFTPTransferProgress) -> Void)?) async throws
    func makeDirectory(config: SSHResolvedConfig, remotePath: String) async throws
    func rename(config: SSHResolvedConfig, oldPath: String, newPath: String) async throws
    func remove(config: SSHResolvedConfig, remotePath: String, isDirectory: Bool) async throws
    func chmod(config: SSHResolvedConfig, remotePath: String, octalPermissions: String) async throws
    func readTextFile(config: SSHResolvedConfig, remotePath: String, maxBytes: Int) async throws -> String
    func writeTextFile(config: SSHResolvedConfig, remotePath: String, content: String) async throws
}

public protocol PortForwardServiceProtocol: Sendable {
    func start(rule: PortForwardRule, config: SSHResolvedConfig) async throws -> TunnelStatus
    func stop(ruleId: UUID) async
    func stopAll() async
    func status(for ruleId: UUID) async -> TunnelStatus
    func allStatuses() async -> [UUID: TunnelStatus]
}

public protocol SSHLaunchBuilderProtocol: Sendable {
    func buildSSHLaunch(config: SSHResolvedConfig) throws -> SSHLaunchSpec
    func buildLocalShellLaunch(shellPath: String, workingDirectory: String?) -> SSHLaunchSpec
    func cleanup(_ spec: SSHLaunchSpec)
}

public protocol SSHKeyGeneratorProtocol: Sendable {
    func generateKeyPair(label: String, type: String, destinationDirectory: URL, passphrase: String?) async throws -> SSHKeyEntry
    func inspectPublicKey(at privateKeyPath: String) async throws -> (publicKey: String, fingerprint: String, keyType: String)
}
```

---

## 5. Verification Baseline & Real Sample Definition
- **Screenshot Parity Sample**: `SampleDataFactory.defaultSnapshot()` MUST include the Demo Cloud VPS host and core workflow snippets including `vi ~/.ssh/id_rsa.pub`, `docker pull python:3.12-slim`, `git pull origin main`, `git pull upstream develop`, `docker push ghcr.io/example/app:latest`, plus 25+ practical DevOps/Docker/Systemd/Git/Linux commands (including `{{variable}}` templates).
- **Real Ephemeral SSHD Sample**: `scripts/ephemeral-sshd-fixture.sh` starts an isolated `/usr/sbin/sshd` on `127.0.0.1:<random-port>` with generated Ed25519 keys, used by Engine tests & E2E verification for real SSH PTY, real SFTP file ops, and real `-L` port forwarding.
- **Performance Benchmark**: `SnippetMatcher` across 5,000 snippets for queries `["pu", "dock", "gitp", "id_rsa", "sync"]` MUST achieve p95 < 5.0ms.
