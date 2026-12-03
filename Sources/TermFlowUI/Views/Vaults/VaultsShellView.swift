import SwiftUI
import AppKit
import TermFlowCore

public struct VaultsShellView: View {
    @ObservedObject public var workspace: AppWorkspaceViewModel
    public let palette: AppChromePalette

    public init(workspace: AppWorkspaceViewModel, palette: AppChromePalette) {
        self.workspace = workspace
        self.palette = palette
    }

    public var body: some View {
        HStack(spacing: 0) {
            sidebar
            Rectangle()
                .fill(palette.border)
                .frame(width: 1)
            detailView
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(palette.canvasBg)
        }
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 5) {
            // Brand header using the real macOS application icon
            HStack(spacing: 9) {
                Image(nsImage: NSApp.applicationIconImage)
                    .resizable()
                    .interpolation(.high)
                    .aspectRatio(contentMode: .fit)
                    .frame(width: 34, height: 34)
                Text("TermFlow")
                    .font(.system(size: 15, weight: .bold))
                    .foregroundStyle(palette.textPrimary)
                Spacer()
            }
            .padding(.horizontal, 14)
            .padding(.top, 14)
            .padding(.bottom, 12)

            ForEach(VaultSidebarSection.allCases.filter { $0 != .settings }) { section in
                SidebarNavRowView(
                    section: section,
                    isSelected: workspace.selectedVaultSection == section,
                    palette: palette
                ) {
                    workspace.selectedVaultSection = section
                }
            }

            Spacer()
        }
        .frame(width: 224)
        .background(palette.sidebarBg)
    }

    @ViewBuilder
    private var detailView: some View {
        switch workspace.selectedVaultSection {
        case .hosts:
            HostsView(workspace: workspace, palette: palette)
        case .snippets:
            SnippetsManagerView(workspace: workspace, palette: palette)
        case .keychain:
            KeychainView(workspace: workspace, palette: palette)
        case .portForwarding:
            PortForwardingView(workspace: workspace, palette: palette)
        case .knownHosts:
            KnownHostsView(workspace: workspace, palette: palette)
        case .settings:
            SettingsView(workspace: workspace, palette: palette)
        }
    }
}

private struct SidebarNavRowView: View {
    let section: VaultSidebarSection
    let isSelected: Bool
    let palette: AppChromePalette
    let action: () -> Void

    @State private var isHovered: Bool = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 11) {
                Image(systemName: section.icon)
                    .font(.system(size: 14.5, weight: .medium))
                    .foregroundStyle(
                        isSelected
                            ? palette.accent
                            : (isHovered ? palette.textPrimary : palette.textSecondary)
                    )
                    .frame(width: 22)

                Text(section.title)
                    .font(.system(size: 14, weight: isSelected ? .semibold : .medium))
                    .foregroundStyle((isSelected || isHovered) ? palette.textPrimary : palette.textSecondary)

                Spacer()
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .contentShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
            .background(
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .fill(
                        isSelected
                            ? palette.surfaceBg
                            : (isHovered ? palette.surfaceBg.opacity(palette.isDark ? 0.55 : 0.7) : Color.clear)
                    )
            )
        }
        .buttonStyle(.termFlowFlat)
        .onHover { isHovered = $0 }
        .padding(.horizontal, 10)
    }
}
