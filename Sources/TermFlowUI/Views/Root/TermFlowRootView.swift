import SwiftUI
import TermFlowCore

public struct TermFlowRootView: View {
    @ObservedObject public var workspace: AppWorkspaceViewModel

    public init(workspace: AppWorkspaceViewModel) {
        self.workspace = workspace
    }

    public var body: some View {
        let palette = workspace.palette

        ZStack {
            VStack(spacing: 0) {
                TopTabBarView(workspace: workspace, palette: palette)

                if workspace.vault.isCorruptVaultLocked {
                    HStack(spacing: 10) {
                        Image(systemName: "lock.trianglebadge.exclamationmark.fill")
                            .foregroundStyle(palette.danger)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("配置文件已损坏并备份，当前处于只读保护模式防止覆写")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(palette.textPrimary)
                            if let loadError = workspace.vault.lastLoadError, !loadError.isEmpty {
                                Text(loadError)
                                    .font(.system(size: 11))
                                    .foregroundStyle(palette.textSecondary)
                                    .lineLimit(2)
                            }
                        }
                        Spacer()
                        Button("确认从空库重置") {
                            workspace.vault.acknowledgeCorruptVaultAndReset()
                        }
                        .buttonStyle(.termFlowFlat)
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 11)
                        .padding(.vertical, 5)
                        .background(palette.danger, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .background(palette.danger.opacity(0.14))
                    Rectangle().fill(palette.border).frame(height: 1)
                } else if let loadError = workspace.vault.lastLoadError {
                    HStack(spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(palette.warning)
                        Text(loadError)
                            .font(.system(size: 12))
                            .foregroundStyle(palette.textPrimary)
                            .lineLimit(2)
                        Spacer()
                        Button("关闭") {
                            workspace.vault.lastLoadError = nil
                        }
                        .buttonStyle(.termFlowFlat)
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(palette.accent)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 7)
                    .background(palette.warning.opacity(0.14))
                    Rectangle().fill(palette.border).frame(height: 1)
                }

                if let saveError = workspace.vault.lastSaveError {
                    HStack(spacing: 8) {
                        Image(systemName: "exclamationmark.circle.fill")
                            .foregroundStyle(palette.danger)
                        Text("保存失败：\(saveError)")
                            .font(.system(size: 12))
                            .foregroundStyle(palette.danger)
                            .lineLimit(2)
                        Spacer()
                        Button("关闭") {
                            workspace.vault.lastSaveError = nil
                        }
                        .buttonStyle(.termFlowFlat)
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(palette.textSecondary)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 7)
                    .background(palette.danger.opacity(0.10))
                    Rectangle().fill(palette.border).frame(height: 1)
                }

                if let banner = workspace.statusBannerMessage, !banner.isEmpty {
                    HStack(spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(palette.warning)
                        Text(banner)
                            .font(.system(size: 12))
                            .foregroundStyle(palette.textPrimary)
                            .lineLimit(2)
                        Spacer()
                        Button("关闭") {
                            workspace.statusBannerMessage = nil
                        }
                        .buttonStyle(.termFlowFlat)
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(palette.accent)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 7)
                    .background(palette.warning.opacity(0.14))
                    Rectangle().fill(palette.border).frame(height: 1)
                }

                ZStack {
                    if workspace.destination == .vaults {
                        VaultsShellView(workspace: workspace, palette: palette)
                    }

                    if workspace.destination == .sftp {
                        SFTPWorkspaceView(workspace: workspace, palette: palette)
                    }

                    // Keep terminal tabs mounted in ZStack so switching to Vaults/SFTP
                    // never interrupts live PTY sessions or resets SwiftTerm buffers.
                    ForEach(workspace.tabs) { tab in
                        let isVisible = workspace.destination == .terminal(tabId: tab.id)
                        TerminalWorkspaceView(tab: tab, workspace: workspace, palette: palette, isTabVisible: isVisible)
                            .opacity(isVisible ? 1 : 0)
                            .allowsHitTesting(isVisible)
                            .zIndex(isVisible ? 1 : 0)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }

            if workspace.isCommandPalettePresented {
                CommandPaletteView(workspace: workspace, palette: palette)
                    .zIndex(100)
            }
        }
        .background(palette.canvasBg)
        .background(WindowChromeConfigurator(isDark: palette.isDark))
        .tint(palette.accent)
        .preferredColorScheme(palette.isDark ? .dark : .light)
        .ignoresSafeArea(.container, edges: .top)
        .sheet(
            isPresented: Binding(
                get: { workspace.updater.isUpdateSheetPresented },
                set: { workspace.updater.isUpdateSheetPresented = $0 }
            )
        ) {
            UpdateSheetView(updater: workspace.updater, palette: palette)
        }
        .onAppear {
            workspace.applyLaunchEnvironmentIfNeeded()
            workspace.updater.scheduleAutomaticCheckIfNeeded()
        }
    }
}
