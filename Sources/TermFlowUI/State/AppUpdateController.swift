import AppKit
import Combine
import Foundation
import TermFlowCore
import TermFlowEngine

public enum AppUpdateState: Equatable, Sendable {
    case idle
    case checking
    case upToDate(currentVersion: String)
    case available(AppReleaseInfo)
    case downloading(progress: Double, release: AppReleaseInfo)
    case readyToInstall(appURL: URL, release: AppReleaseInfo)
    case installing(AppReleaseInfo)
    case failed(String)

    public var isChecking: Bool {
        if case .checking = self { return true }
        return false
    }

    public var isBusy: Bool {
        switch self {
        case .checking, .downloading, .installing:
            return true
        case .idle, .upToDate, .available, .readyToInstall, .failed:
            return false
        }
    }

    public var release: AppReleaseInfo? {
        switch self {
        case .available(let release),
             .downloading(_, let release),
             .readyToInstall(_, let release),
             .installing(let release):
            return release
        case .idle, .checking, .upToDate, .failed:
            return nil
        }
    }
}

@MainActor
public final class AppUpdateController: ObservableObject {
    @Published public private(set) var state: AppUpdateState = .idle
    @Published public var isUpdateSheetPresented: Bool = false

    public let service: any AppUpdateServiceProtocol

    private weak var vault: VaultStore?
    private let automaticCheckDelayNanoseconds: UInt64
    private let automaticCheckThrottleInterval: TimeInterval
    private let terminationTimeoutNanoseconds: UInt64
    private let terminateApplication: @MainActor () -> Void

    private var didScheduleAutomaticCheck = false
    private var automaticCheckTask: Task<Void, Never>?
    private var checkTask: Task<Void, Never>?
    private var downloadTask: Task<Void, Never>?
    private var terminationFallbackTask: Task<Void, Never>?

    public init(
        vault: VaultStore,
        service: any AppUpdateServiceProtocol = AppUpdateService(),
        automaticCheckDelayNanoseconds: UInt64 = 2_500_000_000,
        automaticCheckThrottleInterval: TimeInterval = 24 * 60 * 60,
        terminationTimeoutNanoseconds: UInt64 = 8_000_000_000,
        terminateApplication: (@MainActor () -> Void)? = nil
    ) {
        self.vault = vault
        self.service = service
        self.automaticCheckDelayNanoseconds = automaticCheckDelayNanoseconds
        self.automaticCheckThrottleInterval = automaticCheckThrottleInterval
        self.terminationTimeoutNanoseconds = terminationTimeoutNanoseconds
        self.terminateApplication = terminateApplication ?? {
            Self.terminateForUpdate()
        }
    }

    /// Dismisses any AppKit attached sheets and active modal sessions before requesting termination.
    /// AppKit's `NSApp.terminate(_:)` silently aborts without calling `applicationShouldTerminate(_:)`
    /// while any window has an attached sheet (including SwiftUI `.sheet(...)`).
    public static func dismissPresentedSheetsAndModals(in app: NSApplication = .shared) {
        var dismissedAny = true
        var pass = 0
        while dismissedAny && pass < 8 {
            dismissedAny = false
            pass += 1
            for window in app.windows {
                if let sheet = window.attachedSheet {
                    window.endSheet(sheet)
                    sheet.orderOut(nil)
                    dismissedAny = true
                }
            }
        }
        if app.modalWindow != nil {
            app.abortModal()
        }
    }

    public static func terminateForUpdate(in app: NSApplication = .shared) {
        dismissPresentedSheetsAndModals(in: app)
        // Wait for the next main run-loop turn so SwiftUI/AppKit completes sheet teardown
        // before NSApp.terminate(_:) checks for attached sheets.
        DispatchQueue.main.async {
            dismissPresentedSheetsAndModals(in: app)
            app.terminate(nil)
        }
    }

    public var currentVersionString: String {
        service.currentVersionString
    }

    public var currentVersionDisplay: String {
        service.currentVersion.displayString
    }

    public var repositoryURL: URL {
        service.repositoryURL
    }

    public var isRunningInAppBundle: Bool {
        service.currentAppBundleURL != nil
    }

    public var lastCheckedAt: Date? {
        vault?.settings.lastUpdateCheckAt
    }

    // MARK: - Automatic Startup Check

    public func scheduleAutomaticCheckIfNeeded(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) {
        guard !didScheduleAutomaticCheck else { return }
        didScheduleAutomaticCheck = true

        // Avoid unsolicited network requests during automated tests or deterministic demo capture
        if environment["XCTestConfigurationFilePath"] != nil {
            return
        }
        if let initialView = environment["TERMFLOW_INITIAL_VIEW"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !initialView.isEmpty {
            return
        }

        guard let vault, vault.settings.automaticallyCheckForUpdates else {
            return
        }

        if let lastCheck = vault.settings.lastUpdateCheckAt,
           Date().timeIntervalSince(lastCheck) < automaticCheckThrottleInterval {
            return
        }

        let delay = automaticCheckDelayNanoseconds
        automaticCheckTask = Task { @MainActor [weak self] in
            if delay > 0 {
                try? await Task.sleep(nanoseconds: delay)
            }
            guard !Task.isCancelled, let self else { return }
            guard self.vault?.settings.automaticallyCheckForUpdates == true else { return }
            if let lastCheck = self.vault?.settings.lastUpdateCheckAt,
               Date().timeIntervalSince(lastCheck) < self.automaticCheckThrottleInterval {
                return
            }
            await self.performCheck(manual: false)
        }
    }

    // MARK: - Manual & Silent Check

    public func checkForUpdates(manual: Bool, presentSheetImmediately: Bool = false) {
        if manual {
            automaticCheckTask?.cancel()
            automaticCheckTask = nil
        }

        switch state {
        case .downloading, .installing:
            if manual {
                isUpdateSheetPresented = true
            }
            return
        case .checking:
            if manual && presentSheetImmediately {
                isUpdateSheetPresented = true
            }
            return
        case .idle, .upToDate, .available, .readyToInstall, .failed:
            break
        }

        if manual && presentSheetImmediately {
            isUpdateSheetPresented = true
        }

        checkTask?.cancel()
        checkTask = Task { @MainActor [weak self] in
            await self?.performCheck(manual: manual)
        }
    }

    private func performCheck(manual: Bool) async {
        if manual {
            state = .checking
        }

        do {
            let release = try await service.fetchLatestRelease()
            guard !Task.isCancelled else { return }

            let now = Date()
            if let vault {
                vault.settings.lastUpdateCheckAt = now
                vault.scheduleSave()
            }

            if release.version > service.currentVersion {
                if !manual && isVersionSkipped(release) {
                    // Respect skipped version silently without popping up the sheet
                    state = .idle
                    return
                }
                state = .available(release)
                isUpdateSheetPresented = true
            } else {
                state = .upToDate(currentVersion: service.currentVersionString)
            }
        } catch is CancellationError {
            return
        } catch {
            if manual {
                state = .failed(error.localizedDescription)
            } else {
                // Silent check: never interrupt the user on transient network failure
                if case .checking = state {
                    state = .idle
                }
            }
        }
    }

    private func isVersionSkipped(_ release: AppReleaseInfo) -> Bool {
        guard let skipped = vault?.settings.skippedUpdateVersion?.trimmingCharacters(in: .whitespacesAndNewlines),
              !skipped.isEmpty else {
            return false
        }
        if skipped == release.tagName
            || skipped == release.version.description
            || skipped == release.version.displayString {
            return true
        }
        if let skippedSemVer = SemanticVersion(skipped) {
            return skippedSemVer == release.version
        }
        return false
    }

    // MARK: - Download & Install

    public func startDownloadAndInstall(_ release: AppReleaseInfo) {
        guard release.canAutoInstall else {
            openReleaseInBrowser(release)
            return
        }

        switch state {
        case .downloading, .installing:
            return
        default:
            break
        }

        state = .downloading(progress: 0, release: release)
        downloadTask?.cancel()
        downloadTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let stagedAppURL = try await self.service.downloadAndPrepareUpdate(from: release) { [weak self] progress in
                    Task { @MainActor [weak self] in
                        guard let self else { return }
                        if case .downloading(_, let activeRelease) = self.state, activeRelease == release {
                            self.state = .downloading(progress: progress, release: release)
                        }
                    }
                }
                guard !Task.isCancelled else { return }

                self.state = .readyToInstall(appURL: stagedAppURL, release: release)

                if self.service.currentAppBundleURL != nil {
                    self.installAndRelaunch(appURL: stagedAppURL, release: release)
                }
            } catch is CancellationError {
                if case .downloading(_, let activeRelease) = self.state, activeRelease == release {
                    self.state = .available(release)
                }
            } catch {
                self.state = .failed(error.localizedDescription)
            }
        }
    }

    public func installAndRelaunch(appURL: URL, release: AppReleaseInfo) {
        terminationFallbackTask?.cancel()
        terminationFallbackTask = nil
        state = .installing(release)
        do {
            try service.launchUpdaterAndReplaceCurrentApp(stagedAppURL: appURL)
            vault?.flushPendingSaveSynchronously()
            // Dismiss the SwiftUI sheet binding before terminating so AppKit doesn't block NSApp.terminate(_:).
            isUpdateSheetPresented = false
            terminateApplication()
            scheduleTerminationFallbackIfNeeded(for: release)
        } catch AppUpdateError.notRunningFromAppBundle(let stagedURL) {
            state = .readyToInstall(appURL: stagedURL, release: release)
        } catch {
            state = .failed(error.localizedDescription)
        }
    }

    private func scheduleTerminationFallbackIfNeeded(for release: AppReleaseInfo) {
        guard terminationTimeoutNanoseconds > 0 else { return }
        let timeout = terminationTimeoutNanoseconds
        terminationFallbackTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: timeout)
            guard !Task.isCancelled, let self else { return }
            if case .installing(let activeRelease) = self.state, activeRelease == release {
                self.state = .failed("应用未能自动退出以完成更新，请手动退出 TermFlow 后重新打开，或前往 GitHub 手动下载。")
                self.isUpdateSheetPresented = true
            }
        }
    }

    public func cancelDownload() {
        let activeRelease = state.release
        downloadTask?.cancel()
        downloadTask = nil
        if let activeRelease {
            state = .available(activeRelease)
        } else {
            state = .idle
        }
    }

    // MARK: - User Actions

    public func skipVersion(_ release: AppReleaseInfo) {
        vault?.settings.skippedUpdateVersion = release.tagName
        vault?.scheduleSave()
        isUpdateSheetPresented = false
    }

    public func remindLater() {
        isUpdateSheetPresented = false
    }

    public func presentUpdateSheet() {
        isUpdateSheetPresented = true
    }

    public func openReleaseInBrowser(_ release: AppReleaseInfo) {
        NSWorkspace.shared.open(release.htmlURL)
    }

    public func openRepositoryInBrowser() {
        NSWorkspace.shared.open(service.repositoryURL)
    }

    public func revealInFinder(_ url: URL) {
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    public func cancelBackgroundTasks() {
        automaticCheckTask?.cancel()
        automaticCheckTask = nil
        checkTask?.cancel()
        checkTask = nil
        downloadTask?.cancel()
        downloadTask = nil
        terminationFallbackTask?.cancel()
        terminationFallbackTask = nil
    }
}
