import SwiftUI
import AppKit
import Darwin
import TermFlowCore
import TermFlowEngine
import TermFlowUI

@MainActor
final class TermFlowAppDelegate: NSObject, NSApplicationDelegate {
    static weak var sharedWorkspace: AppWorkspaceViewModel?
    weak var workspace: AppWorkspaceViewModel?

    private var sigtermSource: DispatchSourceSignal?
    private var isAwaitingAsyncTermination = false
    private var didCompleteShutdown = false

    private var activeWorkspace: AppWorkspaceViewModel? {
        workspace ?? Self.sharedWorkspace
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        (activeWorkspace?.services.launchBuilder ?? SSHLaunchBuilder()).cleanupOrphanAskPassDirectories()

        Darwin.signal(SIGTERM, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        source.setEventHandler {
            AppUpdateController.terminateForUpdate()
        }
        sigtermSource = source
        source.resume()
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if didCompleteShutdown {
            return .terminateNow
        }
        if isAwaitingAsyncTermination {
            return .terminateLater
        }
        guard let ws = activeWorkspace else {
            didCompleteShutdown = true
            return .terminateNow
        }
        if !ws.hasActiveAsyncShutdownWork {
            didCompleteShutdown = true
            ws.shutdownAllSessions()
            return .terminateNow
        }
        isAwaitingAsyncTermination = true
        Task { @MainActor [weak self] in
            await ws.shutdownAllSessionsAsync(timeoutNanoseconds: 1_500_000_000)
            self?.didCompleteShutdown = true
            self?.isAwaitingAsyncTermination = false
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    func applicationWillTerminate(_ notification: Notification) {
        sigtermSource?.cancel()
        sigtermSource = nil
        guard !didCompleteShutdown else { return }
        didCompleteShutdown = true
        activeWorkspace?.shutdownAllSessions()
    }
}

@main
struct TermFlowApp: App {
    @NSApplicationDelegateAdaptor(TermFlowAppDelegate.self) private var appDelegate
    @StateObject private var workspace: AppWorkspaceViewModel

    init() {
        let vault = VaultStore()
        let launchBuilder = SSHLaunchBuilder()
        let services = TermFlowServices(
            launchBuilder: launchBuilder,
            sftp: SFTPClient(launchBuilder: launchBuilder),
            portForwards: PortForwardManager(launchBuilder: launchBuilder),
            keyGenerator: SSHKeyGenerator(),
            knownHosts: KnownHostsManager()
        )
        let vm = AppWorkspaceViewModel(vault: vault, services: services)
        TermFlowAppDelegate.sharedWorkspace = vm
        _workspace = StateObject(wrappedValue: vm)
    }

    var body: some Scene {
        WindowGroup("TermFlow") {
            TermFlowRootView(workspace: workspace)
                .frame(
                    minWidth: WindowChromeMetrics.minWindowWidth,
                    minHeight: WindowChromeMetrics.minWindowHeight
                )
                .onAppear {
                    appDelegate.workspace = workspace
                }
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(
            width: WindowChromeMetrics.defaultWindowWidth,
            height: WindowChromeMetrics.defaultWindowHeight
        )
        .commands {
            CommandGroup(replacing: .appInfo) {
                Button("关于 TermFlow") {
                    NSApp.activate(ignoringOtherApps: true)
                    NSApp.orderFrontStandardAboutPanel(options: [
                        .credits: Self.makeAboutCredits()
                    ])
                }
            }

            CommandGroup(after: .appInfo) {
                Button("检查更新…") {
                    workspace.updater.checkForUpdates(manual: true, presentSheetImmediately: true)
                }
            }

            CommandGroup(replacing: .appSettings) {
                Button("设置…") {
                    workspace.destination = .vaults
                    workspace.selectedVaultSection = .settings
                }
                .keyboardShortcut(",", modifiers: .command)
            }

            CommandGroup(replacing: .newItem) {
                Button("新建本地终端") {
                    workspace.openLocalShell()
                }
                .keyboardShortcut("t", modifiers: .command)

                Button("关闭窗格 / 标签页") {
                    workspace.closeActivePaneOrTab()
                }
                .keyboardShortcut("w", modifiers: .command)
            }

            CommandMenu("终端") {
                Button("水平分屏") {
                    workspace.splitActivePane(axis: .horizontal)
                }
                .keyboardShortcut("d", modifiers: .command)

                Button("垂直分屏") {
                    workspace.splitActivePane(axis: .vertical)
                }
                .keyboardShortcut("d", modifiers: [.command, .shift])

                Divider()

                Button("终端内搜索") {
                    workspace.toggleFindInActiveTerminal()
                }
                .keyboardShortcut("f", modifiers: .command)

                Button("切换代码片段抽屉") {
                    workspace.isSnippetsDrawerOpen.toggle()
                }
                .keyboardShortcut("s", modifiers: [.command, .shift])
            }

            CommandMenu("导航") {
                Button("命令面板") {
                    workspace.isCommandPalettePresented.toggle()
                }
                .keyboardShortcut("k", modifiers: .command)

                Divider()

                Button("Vaults") {
                    workspace.destination = .vaults
                }
                .keyboardShortcut("1", modifiers: .command)

                Button("SFTP") {
                    workspace.destination = .sftp
                }
                .keyboardShortcut("2", modifiers: .command)
            }
        }
    }

    private static func makeAboutCredits() -> NSAttributedString {
        let paragraphStyle = NSMutableParagraphStyle()
        paragraphStyle.alignment = .center
        paragraphStyle.lineSpacing = 4

        let baseAttributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 11.5),
            .foregroundColor: NSColor.secondaryLabelColor,
            .paragraphStyle: paragraphStyle
        ]

        let credits = NSMutableAttributedString(
            string: "原生 macOS SSH 终端、SFTP 文件管理与命令片段工作台\n作者：shenxianmq\n开源仓库：",
            attributes: baseAttributes
        )

        let repoURLString = "https://github.com/shenxianmq/TermFlow"
        var linkAttributes = baseAttributes
        linkAttributes[.foregroundColor] = NSColor.linkColor
        if let url = URL(string: repoURLString) {
            linkAttributes[.link] = url
        }
        credits.append(NSAttributedString(string: repoURLString, attributes: linkAttributes))
        return credits
    }
}
