import AppKit
import Foundation
import TermFlowCore
import TermFlowEngine
import XCTest
@testable import TermFlowUI

final class AppUpdateControllerTests: XCTestCase {

    @MainActor
    func testInstallAndRelaunchDismissesUpdateSheetBeforeTerminating() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("termflow-update-controller-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let vault = VaultStore(
            dataDirectory: tempDir,
            secrets: InMemorySecretStore(),
            seedSampleDataIfEmpty: false
        )
        let service = MockAppUpdateService()
        let release = Self.sampleRelease()
        let stagedAppURL = tempDir.appendingPathComponent("TermFlow.app", isDirectory: true)

        var sheetPresentedDuringTerminate: Bool?
        var terminateCount = 0
        var controllerRef: AppUpdateController?
        let controller = AppUpdateController(
            vault: vault,
            service: service,
            terminationTimeoutNanoseconds: 0
        ) {
            terminateCount += 1
            sheetPresentedDuringTerminate = controllerRef?.isUpdateSheetPresented
        }
        controllerRef = controller
        controller.isUpdateSheetPresented = true

        controller.installAndRelaunch(appURL: stagedAppURL, release: release)

        XCTAssertEqual(service.launchedStagedURLs, [stagedAppURL])
        XCTAssertEqual(terminateCount, 1)
        XCTAssertEqual(sheetPresentedDuringTerminate, false, "Update sheet must be dismissed before NSApp.terminate(_:) is called")
        XCTAssertFalse(controller.isUpdateSheetPresented)
        XCTAssertEqual(controller.state, AppUpdateState.installing(release))
    }

    @MainActor
    func testInstallAndRelaunchFailureKeepsSheetPresentedAndEntersFailedState() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("termflow-update-controller-fail-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let vault = VaultStore(
            dataDirectory: tempDir,
            secrets: InMemorySecretStore(),
            seedSampleDataIfEmpty: false
        )
        let service = MockAppUpdateService()
        service.launchError = AppUpdateError.targetNotWritable(path: "/Applications")
        let release = Self.sampleRelease()
        let stagedAppURL = tempDir.appendingPathComponent("TermFlow.app", isDirectory: true)

        var terminateCount = 0
        let controller = AppUpdateController(
            vault: vault,
            service: service,
            terminationTimeoutNanoseconds: 0
        ) {
            terminateCount += 1
        }
        controller.isUpdateSheetPresented = true

        controller.installAndRelaunch(appURL: stagedAppURL, release: release)

        XCTAssertEqual(terminateCount, 0)
        XCTAssertTrue(controller.isUpdateSheetPresented)
        if case .failed(let message) = controller.state {
            XCTAssertTrue(message.contains("/Applications"))
        } else {
            XCTFail("Expected .failed state, got \(controller.state)")
        }
    }

    @MainActor
    func testInstallAndRelaunchTerminationTimeoutRecoversToFailedState() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("termflow-update-controller-timeout-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let vault = VaultStore(
            dataDirectory: tempDir,
            secrets: InMemorySecretStore(),
            seedSampleDataIfEmpty: false
        )
        let service = MockAppUpdateService()
        let release = Self.sampleRelease()
        let stagedAppURL = tempDir.appendingPathComponent("TermFlow.app", isDirectory: true)

        let controller = AppUpdateController(
            vault: vault,
            service: service,
            terminationTimeoutNanoseconds: 50_000_000
        ) {
            // Simulate termination being blocked / ignored
        }
        controller.isUpdateSheetPresented = true

        controller.installAndRelaunch(appURL: stagedAppURL, release: release)
        XCTAssertFalse(controller.isUpdateSheetPresented)
        XCTAssertEqual(controller.state, AppUpdateState.installing(release))

        try await Task.sleep(nanoseconds: 150_000_000)

        XCTAssertTrue(controller.isUpdateSheetPresented, "Timed-out install should re-present sheet so user can recover")
        if case .failed(let message) = controller.state {
            XCTAssertTrue(message.contains("未能自动退出"))
        } else {
            XCTFail("Expected .failed state after timeout, got \(controller.state)")
        }
    }

    @MainActor
    func testDismissPresentedSheetsAndModalsDetachesAttachedSheet() {
        let app = NSApplication.shared
        let parentWindow = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 220),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        let sheetWindow = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 200, height: 120),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )

        parentWindow.orderFront(nil)
        parentWindow.beginSheet(sheetWindow) { _ in }
        XCTAssertNotNil(parentWindow.attachedSheet)

        AppUpdateController.dismissPresentedSheetsAndModals(in: app)

        XCTAssertNil(parentWindow.attachedSheet, "Attached sheet must be detached so NSApp.terminate(_:) is not silently ignored")
        parentWindow.orderOut(nil)
    }

    private static func sampleRelease() -> AppReleaseInfo {
        AppReleaseInfo(
            version: SemanticVersion(major: 1, minor: 1, patch: 4),
            tagName: "v1.1.4",
            title: "TermFlow v1.1.4",
            releaseNotes: "Fix auto-update termination",
            htmlURL: URL(string: "https://github.com/shenxianmq/TermFlow/releases/tag/v1.1.4")!,
            downloadAssetURL: URL(string: "https://github.com/shenxianmq/TermFlow/releases/download/v1.1.4/TermFlow-1.1.4-macOS.zip")!,
            downloadAssetName: "TermFlow-1.1.4-macOS.zip",
            downloadAssetSize: 5_600_000
        )
    }
}

private final class MockAppUpdateService: AppUpdateServiceProtocol, @unchecked Sendable {
    let repositoryURL = AppUpdateService.defaultRepositoryURL
    let currentVersionString = "1.1.3"
    let currentVersion = SemanticVersion(major: 1, minor: 1, patch: 3)
    let currentAppBundleURL: URL? = URL(fileURLWithPath: "/Applications/TermFlow.app", isDirectory: true)

    var launchError: Error?
    var launchedStagedURLs: [URL] = []

    func fetchLatestRelease() async throws -> AppReleaseInfo {
        throw AppUpdateError.noPublishedRelease
    }

    func downloadAndPrepareUpdate(
        from release: AppReleaseInfo,
        progress: (@Sendable (Double) -> Void)?
    ) async throws -> URL {
        throw AppUpdateError.missingAutoInstallAsset
    }

    func launchUpdaterAndReplaceCurrentApp(stagedAppURL: URL) throws {
        if let launchError {
            throw launchError
        }
        launchedStagedURLs.append(stagedAppURL)
    }
}
