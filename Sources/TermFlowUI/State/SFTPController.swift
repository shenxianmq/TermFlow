import Foundation
import SwiftUI
import TermFlowCore
import TermFlowEngine

public struct SFTPLocalFileItem: Identifiable, Sendable {
    public var id: String { url.path }
    public let url: URL
    public let name: String
    public let isDirectory: Bool
    public let size: Int64
    public let formattedSize: String

    public init(url: URL, name: String, isDirectory: Bool, size: Int64) {
        self.url = url
        self.name = name
        self.isDirectory = isDirectory
        self.size = size
        self.formattedSize = isDirectory ? "" : ByteCountFormatter.string(fromByteCount: size, countStyle: .file)
    }
}

public struct SFTPRemoteFileItem: Identifiable, Hashable, Sendable {
    public var id: String { entry.id }
    public let entry: SFTPEntry
    public let formattedSize: String

    public init(entry: SFTPEntry) {
        self.entry = entry
        self.formattedSize = entry.isDirectory ? "" : ByteCountFormatter.string(fromByteCount: entry.size, countStyle: .file)
    }
}

private final class OneShotTerminationGate: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Bool, Never>?
    private var resolvedResult: Bool?

    func install(_ cont: CheckedContinuation<Bool, Never>) {
        lock.lock()
        if let result = resolvedResult {
            lock.unlock()
            cont.resume(returning: result)
            return
        }
        continuation = cont
        lock.unlock()
    }

    func finish(completedInTime: Bool) {
        lock.lock()
        guard resolvedResult == nil else {
            lock.unlock()
            return
        }
        resolvedResult = completedInTime
        let cont = continuation
        continuation = nil
        lock.unlock()
        cont?.resume(returning: completedInTime)
    }
}

@MainActor
public final class SFTPController: ObservableObject {
    private let sftpService: any SFTPServiceProtocol
    private let knownHosts: KnownHostsManager
    private let hostResolver: @MainActor (UUID?) -> TermFlowCore.Host?
    private let configResolver: @MainActor (TermFlowCore.Host) -> SSHResolvedConfig
    private let onSelectedHostIdChanged: (@MainActor (UUID?) -> Void)?

    @Published public private(set) var selectedHostId: UUID?

    @Published public var localPath: URL = FileManager.default.homeDirectoryForCurrentUser
    @Published public var localEntries: [SFTPLocalFileItem] = []
    @Published public var selectedLocalId: String?

    @Published public var remotePath: String = "."
    @Published public var remoteEntries: [SFTPRemoteFileItem] = []
    @Published public var selectedRemoteId: String?

    @Published public var isRemoteConnected: Bool = false
    @Published public var isRemoteLoading: Bool = false
    @Published public private(set) var activeListingIdentity: SFTPEndpointIdentity?
    @Published public private(set) var isDeletingRemote: Bool = false
    @Published public private(set) var isMovingRemote: Bool = false
    @Published public var statusText: String?
    @Published public var errorText: String?
    @Published public var hostKeyMismatch: SSHHostKeyMismatch?
    @Published public var hostKeyMismatchErrorText: String?
    @Published public var isHostKeyMismatchPromptPresented: Bool = false
    @Published public var transferProgress: SFTPTransferProgress?
    @Published public private(set) var isTransferInFlight: Bool = false
    @Published public private(set) var pendingTransferCount: Int = 0

    // Modal sheets & dialogs
    @Published public var isNewFolderSheetPresented: Bool = false
    @Published public var newFolderTargetIsRemote: Bool = true
    @Published public var newFolderName: String = ""

    @Published public var renameTarget: SFTPEntry?
    @Published public var renameNewName: String = ""

    @Published public var moveTarget: SFTPEntry?
    @Published public var moveDestinationDirectory: String = ""

    @Published public var chmodTarget: SFTPEntry?
    @Published public var chmodOctal: String = "644"

    public struct EditorSession: Equatable {
        public let hostId: UUID
        public let config: SSHResolvedConfig
        public let entry: SFTPEntry

        public static func == (lhs: EditorSession, rhs: EditorSession) -> Bool {
            lhs.hostId == rhs.hostId &&
            lhs.entry == rhs.entry &&
            lhs.config.host == rhs.config.host &&
            lhs.config.jump == rhs.config.jump &&
            lhs.config.privateKeyPath == rhs.config.privateKeyPath &&
            lhs.config.password == rhs.config.password &&
            lhs.config.passphrase == rhs.config.passphrase &&
            lhs.config.extraSSHOptions == rhs.config.extraSSHOptions
        }
    }

    @Published public var editorTarget: SFTPEntry?
    @Published public var editorContent: String = ""
    @Published public private(set) var isReadingEditor: Bool = false
    @Published public var isSavingEditor: Bool = false
    @Published public var editorErrorText: String?

    @Published public var isModalSubmitting: Bool = false
    @Published public var modalErrorText: String?

    @Published public var deleteConfirmTarget: SFTPEntry?

    public private(set) var editorSession: EditorSession?
    private var editorLoadTask: Task<Void, Never>?
    private var editorLoadGeneration: UInt64 = 0
    private var inFlightEditorIdentity: SFTPEndpointIdentity?

    private var localLoadTask: Task<Void, Never>?
    private var localLoadGeneration: UInt64 = 0

    private var remoteLoadTask: Task<Void, Never>?
    private var remoteLoadGeneration: UInt64 = 0
    private var inFlightLoadIdentity: SFTPEndpointIdentity?

    private var editorSaveTask: Task<Void, Never>?
    private var modalActionTask: Task<Void, Never>?
    private var moveActionTask: Task<Void, Never>?
    private var deleteActionTask: Task<Void, Never>?
    private var mutationGeneration: UInt64 = 0

    private enum TransferJob {
        case upload(localURL: URL, remoteDir: String, config: SSHResolvedConfig, identity: SFTPEndpointIdentity)
        case download(entry: SFTPEntry, localDir: URL, config: SSHResolvedConfig, identity: SFTPEndpointIdentity)
    }

    private var transferQueue: [TransferJob] = []
    private var transferWorkerTask: Task<Void, Never>?
    private var didInitialLocalLoad = false
    private var pendingHostKeyRetryAction: (@MainActor () -> Void)?

    public var isHostSwitchLocked: Bool {
        isTransferInFlight || isSavingEditor || isModalSubmitting || isMovingRemote || isDeletingRemote
    }

    public var isWriteLocked: Bool {
        isTransferInFlight || isSavingEditor || isModalSubmitting || isMovingRemote || isDeletingRemote
    }

    public var hasActiveRemoteTasks: Bool {
        remoteLoadTask != nil
            || editorLoadTask != nil
            || editorSaveTask != nil
            || modalActionTask != nil
            || moveActionTask != nil
            || deleteActionTask != nil
            || transferWorkerTask != nil
            || isRemoteLoading
            || isReadingEditor
            || isSavingEditor
            || isModalSubmitting
            || isMovingRemote
            || isDeletingRemote
            || isTransferInFlight
    }

    public var selectedHost: TermFlowCore.Host? {
        hostResolver(selectedHostId)
    }

    public init(
        sftpService: any SFTPServiceProtocol,
        knownHosts: KnownHostsManager = KnownHostsManager(),
        initialHostId: UUID? = nil,
        hostResolver: @escaping @MainActor (UUID?) -> TermFlowCore.Host?,
        configResolver: @escaping @MainActor (TermFlowCore.Host) -> SSHResolvedConfig,
        onSelectedHostIdChanged: (@MainActor (UUID?) -> Void)? = nil
    ) {
        self.sftpService = sftpService
        self.knownHosts = knownHosts
        self.selectedHostId = initialHostId
        self.hostResolver = hostResolver
        self.configResolver = configResolver
        self.onSelectedHostIdChanged = onSelectedHostIdChanged
    }

    public func clearHostKeyMismatch() {
        hostKeyMismatch = nil
        hostKeyMismatchErrorText = nil
        isHostKeyMismatchPromptPresented = false
        pendingHostKeyRetryAction = nil
    }

    @discardableResult
    public func resolveHostKeyMismatchAndRetry() -> Bool {
        guard let mismatch = hostKeyMismatch else { return false }
        let fallbackHost: String? = selectedHost.flatMap { host in
            let formatted = SSHHostKeyMismatch.formatHostIdentifier(hostname: host.hostname, port: host.port)
            return formatted.isEmpty ? nil : formatted
        }
        do {
            _ = try knownHosts.removeConflictingEntries(
                for: mismatch,
                fallbackHostIdentifier: fallbackHost
            )
            let retryAction = pendingHostKeyRetryAction
            clearHostKeyMismatch()
            errorText = nil
            if let retryAction {
                retryAction()
            } else {
                connectAndLoadRemote(path: remotePath)
            }
            return true
        } catch {
            hostKeyMismatchErrorText = "移除旧主机指纹失败：\(error.localizedDescription)"
            return false
        }
    }

    @discardableResult
    private func captureHostKeyMismatchIfNeeded(
        _ error: Error,
        presentPrompt: Bool = true,
        retryAction: (@MainActor () -> Void)? = nil
    ) -> Bool {
        let rawText: String
        if let engineError = error as? TermFlowEngineError,
           case .processFailed(_, _, let stderr) = engineError,
           !stderr.isEmpty {
            rawText = stderr
        } else {
            rawText = error.localizedDescription
        }
        guard let parsed = SSHHostKeyMismatchParser.parse(
            from: rawText,
            defaultKnownHostsPath: knownHosts.fileURL.path
        ) else {
            return false
        }
        let fallbackHost: String? = selectedHost.flatMap { host in
            let formatted = SSHHostKeyMismatch.formatHostIdentifier(hostname: host.hostname, port: host.port)
            return formatted.isEmpty ? nil : formatted
        }
        let resolved = parsed.withFallbackHostIdentifier(fallbackHost)
        hostKeyMismatch = resolved
        hostKeyMismatchErrorText = nil
        pendingHostKeyRetryAction = retryAction
        if presentPrompt {
            isHostKeyMismatchPromptPresented = true
        }
        errorText = "主机 \(resolved.displayHost) 的 SSH 指纹已变更，请更新指纹后重试"
        return true
    }

    // MARK: - Host Switching

    @discardableResult
    public func selectHost(_ newHostId: UUID?) -> Bool {
        if newHostId == selectedHostId {
            return true
        }
        guard !isHostSwitchLocked else {
            return false
        }

        remoteLoadTask?.cancel()
        remoteLoadTask = nil
        remoteLoadGeneration &+= 1

        editorLoadTask?.cancel()
        editorLoadTask = nil
        editorLoadGeneration &+= 1
        editorSession = nil
        isReadingEditor = false

        selectedHostId = newHostId
        onSelectedHostIdChanged?(newHostId)

        resetRemoteState()
        return true
    }

    public func ensureInitialLoad(defaultHostId: UUID?) {
        if !didInitialLocalLoad {
            didInitialLocalLoad = true
            loadLocalDirectory()
        }
        if selectedHostId == nil, let defaultHostId {
            selectHost(defaultHostId)
        }
    }

    @discardableResult
    public func cancelAndAwaitRemoteTasks(timeoutNanoseconds: UInt64 = 1_500_000_000) async -> Bool {
        let remoteTasks: [Task<Void, Never>] = [
            remoteLoadTask,
            editorLoadTask,
            editorSaveTask,
            modalActionTask,
            moveActionTask,
            deleteActionTask,
            transferWorkerTask
        ].compactMap { $0 }

        cancelAllTasks()

        guard !remoteTasks.isEmpty else { return true }

        let gate = OneShotTerminationGate()
        Task.detached(priority: .userInitiated) {
            for task in remoteTasks {
                _ = await task.value
            }
            gate.finish(completedInTime: true)
        }
        let clampedNanos = Int(min(timeoutNanoseconds, UInt64(Int.max)))
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + .nanoseconds(clampedNanos)) {
            gate.finish(completedInTime: false)
        }
        return await withCheckedContinuation { continuation in
            gate.install(continuation)
        }
    }

    public func cancelAllTasks() {
        localLoadTask?.cancel()
        localLoadTask = nil
        localLoadGeneration &+= 1

        remoteLoadTask?.cancel()
        remoteLoadTask = nil
        remoteLoadGeneration &+= 1
        inFlightLoadIdentity = nil

        editorLoadTask?.cancel()
        editorLoadTask = nil
        editorLoadGeneration &+= 1
        inFlightEditorIdentity = nil
        editorSession = nil
        isReadingEditor = false

        mutationGeneration &+= 1
        editorSaveTask?.cancel()
        editorSaveTask = nil
        modalActionTask?.cancel()
        modalActionTask = nil
        moveActionTask?.cancel()
        moveActionTask = nil
        deleteActionTask?.cancel()
        deleteActionTask = nil
        isSavingEditor = false
        isModalSubmitting = false
        isMovingRemote = false
        isDeletingRemote = false

        transferWorkerTask?.cancel()
        transferWorkerTask = nil
        transferQueue.removeAll()
        pendingTransferCount = 0
        isTransferInFlight = false
        transferProgress = nil
        isRemoteLoading = false
    }

    public func reconcileWithVault() {
        guard selectedHostId != nil else { return }

        if let host = selectedHost {
            let currentIdentity = configResolver(host).endpointIdentity
            let listingChanged = activeListingIdentity != nil && activeListingIdentity != currentIdentity
            let loadChanged = inFlightLoadIdentity != nil && inFlightLoadIdentity != currentIdentity
            let editorLoadChanged = inFlightEditorIdentity != nil && inFlightEditorIdentity != currentIdentity
            guard listingChanged || loadChanged || editorLoadChanged else { return }
            invalidateStaleRemoteListing(statusMessage: "主机连接地址已变更，请重新连接刷新目录")
        } else {
            let hasRemoteState = isRemoteConnected || isRemoteLoading || activeListingIdentity != nil || inFlightLoadIdentity != nil || inFlightEditorIdentity != nil || !remoteEntries.isEmpty || deleteConfirmTarget != nil || renameTarget != nil || moveTarget != nil || chmodTarget != nil || (isNewFolderSheetPresented && newFolderTargetIsRemote)
            guard hasRemoteState else { return }
            invalidateStaleRemoteListing(statusMessage: "主机已不存在，请重新选择主机")
        }
    }

    private func invalidateStaleRemoteListing(statusMessage: String) {
        remoteLoadTask?.cancel()
        remoteLoadTask = nil
        remoteLoadGeneration &+= 1
        inFlightLoadIdentity = nil

        editorLoadTask?.cancel()
        editorLoadTask = nil
        editorLoadGeneration &+= 1
        inFlightEditorIdentity = nil
        isReadingEditor = false

        // Preserve any already-opened editorSession / editorTarget / editorContent
        activeListingIdentity = nil
        isRemoteConnected = false
        isRemoteLoading = false
        remoteEntries = []
        selectedRemoteId = nil

        deleteConfirmTarget = nil
        renameTarget = nil
        moveTarget = nil
        moveDestinationDirectory = ""
        chmodTarget = nil
        if newFolderTargetIsRemote {
            isNewFolderSheetPresented = false
        }
        modalErrorText = nil

        transferQueue.removeAll()
        pendingTransferCount = 0

        statusText = statusMessage
    }

    private func verifiedRemoteOperationConfig() -> (config: SSHResolvedConfig, identity: SFTPEndpointIdentity)? {
        guard isRemoteConnected,
              let listingIdentity = activeListingIdentity,
              let host = selectedHost else {
            reconcileWithVault()
            errorText = "主机连接配置已变更，请重新加载远端目录后再操作"
            return nil
        }
        let config = configResolver(host)
        guard config.endpointIdentity == listingIdentity else {
            reconcileWithVault()
            errorText = "主机连接配置已变更，请重新加载远端目录后再操作"
            return nil
        }
        return (config, listingIdentity)
    }

    private func resetRemoteState() {
        editorLoadTask?.cancel()
        editorLoadTask = nil
        editorLoadGeneration &+= 1
        inFlightEditorIdentity = nil
        inFlightLoadIdentity = nil
        activeListingIdentity = nil
        editorSession = nil
        isReadingEditor = false
        isRemoteConnected = false
        isRemoteLoading = false
        remotePath = "."
        remoteEntries = []
        selectedRemoteId = nil
        renameTarget = nil
        moveTarget = nil
        moveDestinationDirectory = ""
        chmodTarget = nil
        editorTarget = nil
        deleteConfirmTarget = nil
        isNewFolderSheetPresented = false
        modalErrorText = nil
        editorErrorText = nil
        errorText = nil
        statusText = nil
        clearHostKeyMismatch()
    }

    // MARK: - Local Directory

    public func navigateLocal(to url: URL) {
        localPath = url
        selectedLocalId = nil
        loadLocalDirectory()
    }

    public func loadLocalDirectory() {
        localLoadTask?.cancel()
        localLoadGeneration &+= 1
        let gen = localLoadGeneration
        let dir = localPath

        localLoadTask = Task.detached(priority: .userInitiated) { [weak self] in
            let fm = FileManager.default
            let keys: [URLResourceKey] = [.isDirectoryKey, .fileSizeKey, .contentModificationDateKey]
            do {
                let urls = try fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles])
                if Task.isCancelled { return }

                let items: [SFTPLocalFileItem] = urls.compactMap { url in
                    let values = try? url.resourceValues(forKeys: Set(keys))
                    return SFTPLocalFileItem(
                        url: url,
                        name: url.lastPathComponent,
                        isDirectory: values?.isDirectory ?? false,
                        size: Int64(values?.fileSize ?? 0)
                    )
                }.sorted { lhs, rhs in
                    if lhs.isDirectory != rhs.isDirectory { return lhs.isDirectory && !rhs.isDirectory }
                    return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
                }

                if Task.isCancelled { return }
                await MainActor.run {
                    guard let self, self.localLoadGeneration == gen else { return }
                    self.localEntries = items
                    if self.errorText?.hasPrefix("本地目录读取失败：") == true {
                        self.errorText = nil
                    }
                }
            } catch {
                if Task.isCancelled { return }
                let message = "本地目录读取失败：\(error.localizedDescription)"
                await MainActor.run {
                    guard let self, self.localLoadGeneration == gen else { return }
                    self.localEntries = []
                    self.errorText = message
                }
            }
        }
    }

    // MARK: - Remote Directory

    public func connectAndLoadRemote(path: String) {
        guard let host = selectedHost else { return }
        remoteLoadTask?.cancel()
        remoteLoadGeneration &+= 1
        let gen = remoteLoadGeneration
        let expectedHostId = host.id
        let config = configResolver(host)
        let expectedIdentity = config.endpointIdentity
        let service = sftpService

        inFlightLoadIdentity = expectedIdentity
        isRemoteLoading = true
        errorText = nil
        clearHostKeyMismatch()

        remoteLoadTask = Task { [weak self] in
            defer {
                if let self, self.remoteLoadGeneration == gen {
                    self.remoteLoadTask = nil
                }
            }
            do {
                let entries = try await service.listDirectory(config: config, remotePath: path)
                if Task.isCancelled { return }
                let wrapped = entries.map { SFTPRemoteFileItem(entry: $0) }
                guard let self,
                      self.remoteLoadGeneration == gen,
                      self.selectedHostId == expectedHostId,
                      let currentHost = self.selectedHost,
                      self.configResolver(currentHost).endpointIdentity == expectedIdentity else {
                    return
                }
                self.inFlightLoadIdentity = nil
                self.activeListingIdentity = expectedIdentity
                self.remotePath = path
                self.remoteEntries = wrapped
                self.isRemoteConnected = true
                self.statusText = "\(wrapped.count) 项 · \(path)"
                self.isRemoteLoading = false
            } catch is CancellationError {
                guard let self, self.remoteLoadGeneration == gen else { return }
                self.inFlightLoadIdentity = nil
                self.isRemoteLoading = false
            } catch {
                guard let self,
                      self.remoteLoadGeneration == gen,
                      self.selectedHostId == expectedHostId,
                      let currentHost = self.selectedHost,
                      self.configResolver(currentHost).endpointIdentity == expectedIdentity else {
                    return
                }
                self.inFlightLoadIdentity = nil
                self.isRemoteLoading = false
                if !self.captureHostKeyMismatchIfNeeded(error, retryAction: { [weak self] in
                    self?.connectAndLoadRemote(path: path)
                }) {
                    self.errorText = error.localizedDescription
                }
            }
        }
    }

    // MARK: - Serial Transfer Queue (Upload / Download)

    public func uploadSelectedLocal() {
        guard !isWriteLocked,
              isRemoteConnected,
              let id = selectedLocalId,
              let item = localEntries.first(where: { $0.id == id }) else { return }
        enqueueUploads([item.url], expectedIdentity: activeListingIdentity, targetRemoteDir: remotePath)
    }

    public func uploadLocalItem(_ item: SFTPLocalFileItem) {
        guard !isWriteLocked, isRemoteConnected else { return }
        selectedLocalId = item.id
        enqueueUploads([item.url], expectedIdentity: activeListingIdentity, targetRemoteDir: remotePath)
    }

    public func enqueueUploads(
        _ urls: [URL],
        expectedIdentity: SFTPEndpointIdentity? = nil,
        targetRemoteDir: String? = nil
    ) {
        guard !urls.isEmpty else { return }
        guard let verified = verifiedRemoteOperationConfig() else { return }
        if let expectedIdentity, expectedIdentity != verified.identity {
            errorText = "主机连接配置已变更，请重新加载远端目录后再上传"
            return
        }
        let targetDir = targetRemoteDir ?? remotePath
        for url in urls {
            transferQueue.append(.upload(localURL: url, remoteDir: targetDir, config: verified.config, identity: verified.identity))
        }
        pendingTransferCount = transferQueue.count
        startTransferWorkerIfNeeded()
    }

    public func downloadSelectedRemote() {
        guard !isWriteLocked,
              isRemoteConnected,
              let id = selectedRemoteId,
              let item = remoteEntries.first(where: { $0.id == id }) else { return }
        enqueueDownload(item.entry)
    }

    public func enqueueDownload(_ entry: SFTPEntry) {
        guard let verified = verifiedRemoteOperationConfig() else { return }
        transferQueue.append(.download(entry: entry, localDir: localPath, config: verified.config, identity: verified.identity))
        pendingTransferCount = transferQueue.count
        startTransferWorkerIfNeeded()
    }

    private func startTransferWorkerIfNeeded() {
        guard transferWorkerTask == nil, !transferQueue.isEmpty else { return }
        let service = sftpService
        isTransferInFlight = true
        errorText = nil

        transferWorkerTask = Task { [weak self] in
            var didUpload = false
            var lastUploadIdentity: SFTPEndpointIdentity?
            var didDownload = false

            while let self, !Task.isCancelled, !self.transferQueue.isEmpty {
                let job = self.transferQueue.removeFirst()
                self.pendingTransferCount = self.transferQueue.count

                switch job {
                case .upload(let localURL, let remoteDir, let config, let identity):
                    let targetPath = Self.joinRemotePath(remoteDir, localURL.lastPathComponent)
                    do {
                        try await service.upload(config: config, localURL: localURL, remotePath: targetPath) { [weak self] progress in
                            Task { @MainActor in
                                self?.transferProgress = progress
                            }
                        }
                        if Task.isCancelled { break }
                        didUpload = true
                        lastUploadIdentity = identity
                        self.statusText = "已上传 \(localURL.lastPathComponent)"
                    } catch is CancellationError {
                        break
                    } catch {
                        if Task.isCancelled { break }
                        if !self.captureHostKeyMismatchIfNeeded(error, retryAction: { [weak self] in
                            self?.enqueueUploads([localURL])
                        }) {
                            self.errorText = error.localizedDescription
                        }
                    }

                case .download(let entry, let localDir, let config, _):
                    let destination = localDir.appendingPathComponent(entry.name)
                    do {
                        if entry.isDirectory {
                            try await service.downloadDirectory(config: config, remotePath: entry.fullPath, localURL: destination) { [weak self] progress in
                                Task { @MainActor in
                                    self?.transferProgress = progress
                                }
                            }
                        } else {
                            try await service.download(config: config, remotePath: entry.fullPath, localURL: destination) { [weak self] progress in
                                Task { @MainActor in
                                    self?.transferProgress = progress
                                }
                            }
                        }
                        if Task.isCancelled { break }
                        didDownload = true
                        self.statusText = "已下载 \(entry.name)"
                    } catch is CancellationError {
                        break
                    } catch {
                        if Task.isCancelled { break }
                        if !self.captureHostKeyMismatchIfNeeded(error, retryAction: { [weak self] in
                            self?.enqueueDownload(entry)
                        }) {
                            self.errorText = error.localizedDescription
                        }
                    }
                }
            }

            guard let self else { return }
            self.transferProgress = nil
            self.isTransferInFlight = false
            self.pendingTransferCount = 0
            self.transferWorkerTask = nil

            guard !Task.isCancelled else { return }

            if didUpload, let lastUploadIdentity, self.activeListingIdentity == lastUploadIdentity {
                self.connectAndLoadRemote(path: self.remotePath)
            }
            if didDownload {
                self.loadLocalDirectory()
            }
        }
    }

    // MARK: - Modal Operations (In-Flight Locked, Error Displayed, Close on Success)

    public func presentNewFolder(isRemote: Bool) {
        guard !isWriteLocked else { return }
        newFolderTargetIsRemote = isRemote
        newFolderName = ""
        modalErrorText = nil
        isNewFolderSheetPresented = true
    }

    public func submitNewFolder() {
        let clean = newFolderName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty, !isModalSubmitting else { return }

        if newFolderTargetIsRemote {
            guard let verified = verifiedRemoteOperationConfig() else { return }
            let full = Self.joinRemotePath(remotePath, clean)
            let service = sftpService
            let gen = mutationGeneration
            isModalSubmitting = true
            modalErrorText = nil

            modalActionTask?.cancel()
            modalActionTask = Task { [weak self] in
                do {
                    try await service.makeDirectory(config: verified.config, remotePath: full)
                    guard let self, !Task.isCancelled, self.mutationGeneration == gen else { return }
                    self.modalActionTask = nil
                    self.isModalSubmitting = false
                    self.isNewFolderSheetPresented = false
                    if self.activeListingIdentity == verified.identity {
                        self.connectAndLoadRemote(path: self.remotePath)
                    }
                } catch is CancellationError {
                    guard let self, self.mutationGeneration == gen else { return }
                    self.modalActionTask = nil
                    self.isModalSubmitting = false
                } catch {
                    guard let self, !Task.isCancelled, self.mutationGeneration == gen else { return }
                    self.modalActionTask = nil
                    self.isModalSubmitting = false
                    if self.captureHostKeyMismatchIfNeeded(error, presentPrompt: false) {
                        self.modalErrorText = "主机指纹已变更，请先关闭此弹窗并在 SFTP 主界面更新指纹"
                    } else {
                        self.modalErrorText = error.localizedDescription
                    }
                }
            }
        } else {
            isModalSubmitting = true
            modalErrorText = nil
            do {
                try FileManager.default.createDirectory(
                    at: localPath.appendingPathComponent(clean),
                    withIntermediateDirectories: true
                )
                isModalSubmitting = false
                isNewFolderSheetPresented = false
                loadLocalDirectory()
            } catch {
                isModalSubmitting = false
                modalErrorText = error.localizedDescription
            }
        }
    }

    public func presentRename(for entry: SFTPEntry) {
        guard !isWriteLocked else { return }
        renameNewName = entry.name
        modalErrorText = nil
        renameTarget = entry
    }

    public func submitRename() {
        guard let entry = renameTarget, !isModalSubmitting else { return }
        let clean = renameNewName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return }
        guard let verified = verifiedRemoteOperationConfig() else { return }

        let newPath = Self.joinRemotePath(Self.parentRemotePath(of: entry.fullPath), clean)
        let service = sftpService
        let gen = mutationGeneration
        isModalSubmitting = true
        modalErrorText = nil

        modalActionTask?.cancel()
        modalActionTask = Task { [weak self] in
            do {
                try await service.rename(config: verified.config, oldPath: entry.fullPath, newPath: newPath)
                guard let self, !Task.isCancelled, self.mutationGeneration == gen else { return }
                self.modalActionTask = nil
                self.isModalSubmitting = false
                self.renameTarget = nil
                if self.activeListingIdentity == verified.identity {
                    self.connectAndLoadRemote(path: self.remotePath)
                }
            } catch is CancellationError {
                guard let self, self.mutationGeneration == gen else { return }
                self.modalActionTask = nil
                self.isModalSubmitting = false
            } catch {
                guard let self, !Task.isCancelled, self.mutationGeneration == gen else { return }
                self.modalActionTask = nil
                self.isModalSubmitting = false
                self.modalErrorText = error.localizedDescription
            }
        }
    }

    public func presentMove(for entry: SFTPEntry) {
        guard !isWriteLocked else { return }
        let parentDir = Self.parentRemotePath(of: entry.fullPath)
        moveDestinationDirectory = parentDir == "." ? remotePath : parentDir
        modalErrorText = nil
        moveTarget = entry
    }

    public func submitMove() {
        guard let entry = moveTarget, !isModalSubmitting else { return }
        let rawDir = moveDestinationDirectory.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !rawDir.isEmpty else { return }
        guard let verified = verifiedRemoteOperationConfig() else { return }

        let newPath: String
        do {
            newPath = try Self.resolveMoveDestinationPath(
                entry: entry,
                destinationDirectory: rawDir,
                currentRemotePath: remotePath
            )
        } catch {
            modalErrorText = error.localizedDescription
            return
        }

        let service = sftpService
        let gen = mutationGeneration
        isModalSubmitting = true
        modalErrorText = nil

        modalActionTask?.cancel()
        modalActionTask = Task { [weak self] in
            do {
                try await service.rename(config: verified.config, oldPath: entry.fullPath, newPath: newPath)
                guard let self, !Task.isCancelled, self.mutationGeneration == gen else { return }
                self.modalActionTask = nil
                self.isModalSubmitting = false
                self.moveTarget = nil
                self.moveDestinationDirectory = ""
                self.statusText = "已移动 \(entry.name)"
                if self.activeListingIdentity == verified.identity {
                    self.connectAndLoadRemote(path: self.remotePath)
                }
            } catch is CancellationError {
                guard let self, self.mutationGeneration == gen else { return }
                self.modalActionTask = nil
                self.isModalSubmitting = false
            } catch {
                guard let self, !Task.isCancelled, self.mutationGeneration == gen else { return }
                self.modalActionTask = nil
                self.isModalSubmitting = false
                if self.captureHostKeyMismatchIfNeeded(error, presentPrompt: false) {
                    self.modalErrorText = "主机指纹已变更，请先关闭此弹窗并在 SFTP 主界面更新指纹"
                } else {
                    self.modalErrorText = error.localizedDescription
                }
            }
        }
    }

    public func moveRemoteEntry(_ entry: SFTPEntry, toDirectory destinationDir: String) {
        guard !isWriteLocked else { return }
        guard let verified = verifiedRemoteOperationConfig() else { return }

        let newPath: String
        do {
            newPath = try Self.resolveMoveDestinationPath(
                entry: entry,
                destinationDirectory: destinationDir,
                currentRemotePath: remotePath
            )
        } catch {
            errorText = error.localizedDescription
            return
        }

        let service = sftpService
        let gen = mutationGeneration
        isMovingRemote = true
        errorText = nil

        moveActionTask?.cancel()
        moveActionTask = Task { [weak self] in
            do {
                try await service.rename(config: verified.config, oldPath: entry.fullPath, newPath: newPath)
                guard let self, !Task.isCancelled, self.mutationGeneration == gen else { return }
                self.moveActionTask = nil
                self.isMovingRemote = false
                self.statusText = "已移动 \(entry.name)"
                if self.activeListingIdentity == verified.identity {
                    self.connectAndLoadRemote(path: self.remotePath)
                }
            } catch is CancellationError {
                guard let self, self.mutationGeneration == gen else { return }
                self.moveActionTask = nil
                self.isMovingRemote = false
            } catch {
                guard let self, !Task.isCancelled, self.mutationGeneration == gen else { return }
                self.moveActionTask = nil
                self.isMovingRemote = false
                if !self.captureHostKeyMismatchIfNeeded(error, retryAction: { [weak self] in
                    self?.moveRemoteEntry(entry, toDirectory: destinationDir)
                }) {
                    self.errorText = error.localizedDescription
                }
            }
        }
    }

    public func remoteEntry(withFullPath path: String) -> SFTPEntry? {
        remoteEntries.first(where: { $0.entry.fullPath == path })?.entry
    }

    public func presentChmod(for entry: SFTPEntry) {
        guard !isWriteLocked else { return }
        chmodOctal = "644"
        modalErrorText = nil
        chmodTarget = entry
    }

    public func submitChmod() {
        guard let entry = chmodTarget, !isModalSubmitting else { return }
        let octal = chmodOctal.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !octal.isEmpty else { return }
        guard let verified = verifiedRemoteOperationConfig() else { return }

        let service = sftpService
        let gen = mutationGeneration
        isModalSubmitting = true
        modalErrorText = nil

        modalActionTask?.cancel()
        modalActionTask = Task { [weak self] in
            do {
                try await service.chmod(config: verified.config, remotePath: entry.fullPath, octalPermissions: octal)
                guard let self, !Task.isCancelled, self.mutationGeneration == gen else { return }
                self.modalActionTask = nil
                self.isModalSubmitting = false
                self.chmodTarget = nil
                if self.activeListingIdentity == verified.identity {
                    self.connectAndLoadRemote(path: self.remotePath)
                }
            } catch is CancellationError {
                guard let self, self.mutationGeneration == gen else { return }
                self.modalActionTask = nil
                self.isModalSubmitting = false
            } catch {
                guard let self, !Task.isCancelled, self.mutationGeneration == gen else { return }
                self.modalActionTask = nil
                self.isModalSubmitting = false
                self.modalErrorText = error.localizedDescription
            }
        }
    }

    // MARK: - Quick Editor & Remote Delete

    public func openQuickEditor(_ entry: SFTPEntry) {
        guard !isWriteLocked, let host = selectedHost else { return }
        let config: SSHResolvedConfig
        let expectedIdentity: SFTPEndpointIdentity
        if isRemoteConnected || activeListingIdentity != nil {
            guard let verified = verifiedRemoteOperationConfig() else { return }
            config = verified.config
            expectedIdentity = verified.identity
        } else {
            config = configResolver(host)
            expectedIdentity = config.endpointIdentity
        }

        editorLoadTask?.cancel()
        editorLoadGeneration &+= 1
        let gen = editorLoadGeneration
        let expectedHostId = host.id
        let service = sftpService
        inFlightEditorIdentity = expectedIdentity
        isReadingEditor = true
        errorText = nil
        editorErrorText = nil

        editorLoadTask = Task { [weak self] in
            defer {
                if let self, self.editorLoadGeneration == gen {
                    self.editorLoadTask = nil
                }
            }
            do {
                let text = try await service.readTextFile(config: config, remotePath: entry.fullPath, maxBytes: 512_000)
                guard !Task.isCancelled,
                      let self,
                      self.editorLoadGeneration == gen,
                      self.selectedHostId == expectedHostId,
                      let currentHost = self.selectedHost,
                      self.configResolver(currentHost).endpointIdentity == expectedIdentity else { return }
                self.inFlightEditorIdentity = nil
                self.isReadingEditor = false
                self.editorSession = EditorSession(hostId: expectedHostId, config: config, entry: entry)
                self.editorContent = text
                self.editorTarget = entry
            } catch is CancellationError {
                guard let self, self.editorLoadGeneration == gen else { return }
                self.inFlightEditorIdentity = nil
                self.isReadingEditor = false
            } catch {
                guard !Task.isCancelled,
                      let self,
                      self.editorLoadGeneration == gen,
                      self.selectedHostId == expectedHostId,
                      let currentHost = self.selectedHost,
                      self.configResolver(currentHost).endpointIdentity == expectedIdentity else { return }
                self.inFlightEditorIdentity = nil
                self.isReadingEditor = false
                if !self.captureHostKeyMismatchIfNeeded(error, retryAction: { [weak self] in
                    self?.openQuickEditor(entry)
                }) {
                    self.errorText = error.localizedDescription
                }
            }
        }
    }

    public func closeEditor() {
        guard !isSavingEditor else { return }
        editorTarget = nil
        editorSession = nil
        editorErrorText = nil
    }

    public func saveEditorContent() {
        guard let session = editorSession,
              let entry = editorTarget,
              entry.id == session.entry.id,
              !isSavingEditor else { return }
        let config = session.config
        let targetEntry = session.entry
        let content = editorContent
        let service = sftpService
        let gen = mutationGeneration
        isSavingEditor = true
        editorErrorText = nil

        editorSaveTask?.cancel()
        editorSaveTask = Task { [weak self] in
            do {
                try await service.writeTextFile(config: config, remotePath: targetEntry.fullPath, content: content)
                guard let self, !Task.isCancelled, self.mutationGeneration == gen else { return }
                self.editorSaveTask = nil
                self.isSavingEditor = false
                self.editorTarget = nil
                self.editorSession = nil
                self.statusText = "已保存 \(targetEntry.name)"
            } catch is CancellationError {
                guard let self, self.mutationGeneration == gen else { return }
                self.editorSaveTask = nil
                self.isSavingEditor = false
            } catch {
                guard let self, !Task.isCancelled, self.mutationGeneration == gen else { return }
                self.editorSaveTask = nil
                self.isSavingEditor = false
                if self.captureHostKeyMismatchIfNeeded(error, presentPrompt: false) {
                    self.editorErrorText = "主机指纹已变更，请先在 SFTP 主界面更新指纹后再保存"
                } else {
                    self.editorErrorText = error.localizedDescription
                }
            }
        }
    }

    public func confirmDeleteRemote() {
        guard let entry = deleteConfirmTarget, !isWriteLocked else { return }
        deleteConfirmTarget = nil
        guard let verified = verifiedRemoteOperationConfig() else { return }
        let service = sftpService
        let gen = mutationGeneration
        isDeletingRemote = true
        errorText = nil

        deleteActionTask?.cancel()
        deleteActionTask = Task { [weak self] in
            do {
                try await service.remove(config: verified.config, remotePath: entry.fullPath, isDirectory: entry.isDirectory)
                guard let self, !Task.isCancelled, self.mutationGeneration == gen else { return }
                self.deleteActionTask = nil
                self.isDeletingRemote = false
                self.statusText = "已删除 \(entry.name)"
                if self.activeListingIdentity == verified.identity {
                    self.connectAndLoadRemote(path: self.remotePath)
                }
            } catch is CancellationError {
                guard let self, self.mutationGeneration == gen else { return }
                self.deleteActionTask = nil
                self.isDeletingRemote = false
            } catch {
                guard let self, !Task.isCancelled, self.mutationGeneration == gen else { return }
                self.deleteActionTask = nil
                self.isDeletingRemote = false
                if !self.captureHostKeyMismatchIfNeeded(error, retryAction: { [weak self] in
                    self?.deleteConfirmTarget = entry
                }) {
                    self.errorText = error.localizedDescription
                }
            }
        }
    }

    // MARK: - Path Helpers

    public static func joinRemotePath(_ base: String, _ name: String) -> String {
        if base == "." || base.isEmpty { return name }
        if base.hasSuffix("/") { return base + name }
        return base + "/" + name
    }

    public static func parentRemotePath(of path: String) -> String {
        if path == "/" || path == "." || path.isEmpty { return "/" }
        let trimmed = path.hasSuffix("/") ? String(path.dropLast()) : path
        guard let slash = trimmed.lastIndex(of: "/") else { return "." }
        let prefix = String(trimmed[..<slash])
        return prefix.isEmpty ? "/" : prefix
    }

    public static func normalizeRemotePath(_ path: String) -> String {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty || trimmed == "." { return "." }
        let isAbsolute = trimmed.hasPrefix("/")
        var stack: [String] = []
        for part in trimmed.split(separator: "/") {
            let segment = String(part)
            if segment.isEmpty || segment == "." { continue }
            if segment == ".." {
                if let last = stack.last, last != ".." {
                    stack.removeLast()
                } else if !isAbsolute {
                    stack.append("..")
                }
            } else {
                stack.append(segment)
            }
        }
        if isAbsolute {
            return stack.isEmpty ? "/" : "/" + stack.joined(separator: "/")
        }
        return stack.isEmpty ? "." : stack.joined(separator: "/")
    }

    public static func resolveRemoteDirectoryPath(_ rawInput: String, relativeTo currentRemotePath: String) -> String {
        let clean = rawInput.trimmingCharacters(in: .whitespacesAndNewlines)
        if clean.isEmpty { return normalizeRemotePath(currentRemotePath) }
        if clean.hasPrefix("/") {
            return normalizeRemotePath(clean)
        }
        let base = normalizeRemotePath(currentRemotePath)
        if base == "." {
            return normalizeRemotePath(clean)
        }
        return normalizeRemotePath(joinRemotePath(base, clean))
    }

    public static func resolveMoveDestinationPath(
        entry: SFTPEntry,
        destinationDirectory rawInput: String,
        currentRemotePath: String
    ) throws -> String {
        let clean = rawInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else {
            throw NSError(
                domain: "TermFlow.SFTP",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "请输入目标目录路径"]
            )
        }
        let resolvedDir = resolveRemoteDirectoryPath(clean, relativeTo: currentRemotePath)
        let sourcePath = normalizeRemotePath(entry.fullPath)
        let targetPath = normalizeRemotePath(joinRemotePath(resolvedDir, entry.name))

        if targetPath == sourcePath {
            throw NSError(
                domain: "TermFlow.SFTP",
                code: 2,
                userInfo: [NSLocalizedDescriptionKey: "目标位置与当前位置相同"]
            )
        }
        if entry.isDirectory {
            let sourcePrefix = sourcePath == "/" ? "/" : sourcePath + "/"
            if resolvedDir == sourcePath || resolvedDir.hasPrefix(sourcePrefix) {
                throw NSError(
                    domain: "TermFlow.SFTP",
                    code: 3,
                    userInfo: [NSLocalizedDescriptionKey: "不能将文件夹移动到自身或其子目录中"]
                )
            }
        }
        return targetPath
    }
}
