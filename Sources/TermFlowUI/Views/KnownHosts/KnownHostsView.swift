import SwiftUI
import TermFlowCore

public struct KnownHostsView: View {
    @ObservedObject public var workspace: AppWorkspaceViewModel
    public let palette: AppChromePalette

    @State private var entries: [KnownHostEntry] = []
    @State private var searchQuery: String = ""
    @State private var errorMessage: String?

    private var filteredEntries: [KnownHostEntry] {
        let trimmed = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmed.isEmpty else { return entries }
        return entries.filter {
            $0.hostPattern.lowercased().contains(trimmed)
                || $0.keyType.lowercased().contains(trimmed)
        }
    }

    public var body: some View {
        let filtered = filteredEntries

        VStack(alignment: .leading, spacing: 0) {
            // Compact Termius top toolbar
            HStack(spacing: 10) {
                TermFlowTextField(
                    "筛选主机或密钥类型…",
                    text: $searchQuery,
                    palette: palette,
                    leadingIcon: "magnifyingglass"
                )
                .frame(width: 280)

                HStack(spacing: 6) {
                    Image(systemName: "doc.text.fill")
                        .font(.system(size: 10.5))
                        .foregroundStyle(palette.textTertiary)
                    Text(workspace.services.knownHosts.fileURL.path)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(palette.textSecondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .textSelection(.enabled)
                }
                .padding(.horizontal, 10)
                .frame(height: 30)
                .background(palette.inputBg, in: RoundedRectangle(cornerRadius: 7, style: .continuous))

                Spacer(minLength: 12)

                TermFlowSecondaryButton("刷新", icon: "arrow.clockwise", palette: palette) {
                    reload()
                }
            }
            .padding(.horizontal, 20)
            .padding(.top, 16)
            .padding(.bottom, 12)

            if let errorMessage {
                HStack(spacing: 7) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 12))
                        .foregroundStyle(palette.danger)
                    Text(errorMessage)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(palette.danger)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(palette.danger.opacity(0.14), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                .padding(.horizontal, 20)
                .padding(.bottom, 10)
            }

            Rectangle()
                .fill(palette.border)
                .frame(height: 1)

            if filtered.isEmpty {
                emptyState
            } else {
                ScrollView {
                    LazyVStack(spacing: 8) {
                        ForEach(filtered) { entry in
                            KnownHostRowView(
                                entry: entry,
                                palette: palette,
                                onDelete: { deleteEntry(entry) }
                            )
                        }
                    }
                    .padding(20)
                }
            }
        }
        .background(palette.canvasBg)
        .onAppear(perform: reload)
    }

    private var emptyState: some View {
        let isSearching = !searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        return VStack(spacing: 14) {
            Spacer()
            ZStack {
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(palette.surfaceBg)
                    .frame(width: 56, height: 56)
                Image(systemName: isSearching ? "magnifyingglass" : "checkmark.shield")
                    .font(.system(size: 22, weight: .medium))
                    .foregroundStyle(palette.textSecondary)
            }
            VStack(spacing: 4) {
                Text(isSearching ? "未找到匹配的已知主机" : "暂无已知主机记录")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(palette.textPrimary)
                Text(isSearching ? "尝试更换搜索关键词" : "首次连接 SSH 主机后，其公钥指纹会自动保存在 known_hosts 文件中")
                    .font(.system(size: 12.5))
                    .foregroundStyle(palette.textSecondary)
            }
            Spacer()
        }
        .frame(maxWidth: .infinity)
    }

    private func reload() {
        let manager = workspace.services.knownHosts
        Task.detached(priority: .userInitiated) {
            do {
                let loaded = try manager.loadEntries()
                await MainActor.run {
                    entries = loaded
                    errorMessage = nil
                }
            } catch {
                await MainActor.run {
                    errorMessage = error.localizedDescription
                }
            }
        }
    }

    private func deleteEntry(_ entry: KnownHostEntry) {
        let manager = workspace.services.knownHosts
        Task.detached(priority: .userInitiated) {
            do {
                try manager.removeEntry(entry)
                let loaded = try manager.loadEntries()
                await MainActor.run {
                    entries = loaded
                    errorMessage = nil
                }
            } catch {
                await MainActor.run {
                    errorMessage = error.localizedDescription
                }
            }
        }
    }
}

// MARK: - Known Host Row

private struct KnownHostRowView: View {
    let entry: KnownHostEntry
    let palette: AppChromePalette
    let onDelete: () -> Void

    @State private var isHovered: Bool = false
    @State private var isDeleteHovered: Bool = false

    private var badgeColor: Color {
        entry.keyType.lowercased().contains("ed25519")
            ? Color(hex: "#21B568")
            : Color(hex: "#2091F6")
    }

    var body: some View {
        HStack(spacing: 14) {
            // 34pt rounded semantic badge (#21B568 / #2091F6)
            ZStack {
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .fill(badgeColor)
                    .frame(width: 34, height: 34)
                Image(systemName: "checkmark.shield.fill")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.white)
            }

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 7) {
                    Text(entry.hostPattern)
                        .font(.system(size: 13, weight: .semibold, design: .monospaced))
                        .foregroundStyle(palette.textPrimary)
                        .lineLimit(1)
                    Text(verbatim: "#\(entry.lineNumber)")
                        .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                        .foregroundStyle(palette.textTertiary)
                        .padding(.horizontal, 5.5)
                        .padding(.vertical, 1.5)
                        .background(palette.inputBg, in: RoundedRectangle(cornerRadius: 4, style: .continuous))
                }
                Text(entry.keyPreview)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(palette.textTertiary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }

            Spacer(minLength: 10)

            TermFlowBadge(entry.keyType, tint: badgeColor)

            Button(action: onDelete) {
                HStack(spacing: 4) {
                    Image(systemName: "trash")
                        .font(.system(size: 11, weight: .semibold))
                    Text("移除")
                        .font(.system(size: 11.5, weight: .semibold))
                }
                .foregroundStyle(palette.danger)
                .padding(.horizontal, 10)
                .frame(height: 28)
                .contentShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                .background(
                    palette.danger.opacity(isDeleteHovered ? 0.22 : 0.13),
                    in: RoundedRectangle(cornerRadius: 7, style: .continuous)
                )
            }
            .buttonStyle(.termFlowFlat)
            .onHover { isDeleteHovered = $0 }
            .help("从 known_hosts 移除此主机指纹")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 11)
        .background(
            (isHovered ? palette.surfaceHover : palette.surfaceBg),
            in: RoundedRectangle(cornerRadius: 12, style: .continuous)
        )
        .onHover { isHovered = $0 }
    }
}
