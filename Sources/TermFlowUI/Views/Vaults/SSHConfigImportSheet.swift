import SwiftUI
import TermFlowCore

public struct SSHConfigImportSheet: View {
    @ObservedObject public var workspace: AppWorkspaceViewModel
    public let palette: AppChromePalette
    @Environment(\.dismiss) private var dismiss

    @State private var importedItems: [ImportedSSHHost] = []
    @State private var selectedIds = Set<UUID>()
    @State private var errorMessage: String?
    @State private var configPath: String = "~/.ssh/config"

    public init(workspace: AppWorkspaceViewModel, palette: AppChromePalette) {
        self.workspace = workspace
        self.palette = palette
    }

    private var allSelected: Bool {
        !importedItems.isEmpty && selectedIds.count == importedItems.count
    }

    private var jumpDependencyAnalysis: (missingJumpItems: [ImportedSSHHost], resolvedJumpIdMap: [UUID: UUID]) {
        Self.analyzeJumpDependencies(
            importedItems: importedItems,
            selectedIds: selectedIds,
            existingHosts: workspace.vault.hosts
        )
    }

    public static func analyzeJumpDependencies(
        importedItems: [ImportedSSHHost],
        selectedIds: Set<UUID>,
        existingHosts: [TermFlowCore.Host]
    ) -> (missingJumpItems: [ImportedSSHHost], resolvedJumpIdMap: [UUID: UUID]) {
        let importedById = Dictionary(uniqueKeysWithValues: importedItems.map { ($0.id, $0) })
        var missingIds = Set<UUID>()
        var missingItems: [ImportedSSHHost] = []
        var resolvedMap: [UUID: UUID] = [:]

        for item in importedItems where selectedIds.contains(item.id) {
            guard let jid = item.host.jumpHostId,
                  !selectedIds.contains(jid),
                  let jumpItem = importedById[jid] else {
                continue
            }
            let targetHost = jumpItem.host.hostname.trimmingCharacters(in: .whitespacesAndNewlines)
            let targetUser = jumpItem.host.username.trimmingCharacters(in: .whitespacesAndNewlines)
            let matches = existingHosts.filter { existingHost in
                existingHost.hostname.trimmingCharacters(in: .whitespacesAndNewlines)
                    .caseInsensitiveCompare(targetHost) == .orderedSame &&
                existingHost.port == jumpItem.host.port &&
                existingHost.username.trimmingCharacters(in: .whitespacesAndNewlines) == targetUser
            }
            if matches.count == 1 {
                resolvedMap[jid] = matches[0].id
            } else if missingIds.insert(jid).inserted {
                missingItems.append(jumpItem)
            }
        }
        return (missingItems, resolvedMap)
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // Deep navy header
            HStack(spacing: 12) {
                ZStack {
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .fill(palette.accentSoft)
                        .frame(width: 34, height: 34)
                    Image(systemName: "square.and.arrow.down")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(palette.accent)
                }

                VStack(alignment: .leading, spacing: 2) {
                    Text("导入 ~/.ssh/config")
                        .font(.system(size: 15.5, weight: .bold))
                        .foregroundStyle(palette.textPrimary)
                    Text(verbatim: configPath)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(palette.textSecondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }

                Spacer()

                if !importedItems.isEmpty {
                    Button {
                        if allSelected {
                            selectedIds.removeAll()
                        } else {
                            selectedIds = Set(importedItems.map(\.id))
                        }
                    } label: {
                        Text(allSelected ? "取消全选" : "全选")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(palette.accent)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                    }
                    .buttonStyle(.termFlowFlat)
                }

                TermFlowIconButton(icon: "xmark", size: 28, iconSize: 11.5, palette: palette) {
                    dismiss()
                }
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 14)
            .background(palette.chromeBar)

            Rectangle().fill(palette.border).frame(height: 1)

            if let errorMessage {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(palette.danger)
                        Text(errorMessage)
                            .font(.system(size: 12.5))
                            .foregroundStyle(palette.danger)
                    }
                    .padding(14)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(palette.danger.opacity(0.12), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                }
                .padding(18)
                Spacer()
            } else if importedItems.isEmpty {
                VStack(spacing: 10) {
                    Spacer()
                    ZStack {
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .fill(palette.surfaceBg)
                            .frame(width: 50, height: 50)
                        Image(systemName: "doc.text.magnifyingglass")
                            .font(.system(size: 22, weight: .medium))
                            .foregroundStyle(palette.textSecondary)
                    }
                    Text("在 \(configPath) 中未找到 Host 配置")
                        .font(.system(size: 13))
                        .foregroundStyle(palette.textSecondary)
                    Spacer()
                }
                .frame(maxWidth: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 8) {
                        ForEach(importedItems) { item in
                            ImportHostRowView(
                                item: item,
                                isSelected: selectedIds.contains(item.id),
                                palette: palette
                            ) {
                                if selectedIds.contains(item.id) {
                                    selectedIds.remove(item.id)
                                } else {
                                    selectedIds.insert(item.id)
                                }
                            }
                        }
                    }
                    .padding(18)
                }
            }

            let jumpAnalysis = jumpDependencyAnalysis

            if !jumpAnalysis.missingJumpItems.isEmpty {
                Rectangle().fill(palette.border).frame(height: 1)
                HStack(spacing: 10) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(palette.warning)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("所选主机依赖未勾选的跳板机")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(palette.textPrimary)
                        Text("缺少：\(jumpAnalysis.missingJumpItems.map(\.host.label).joined(separator: "、"))")
                            .font(.system(size: 11.5))
                            .foregroundStyle(palette.textSecondary)
                            .lineLimit(2)
                    }
                    Spacer(minLength: 8)
                    TermFlowSecondaryButton("一并勾选所需跳板机", palette: palette) {
                        for item in jumpAnalysis.missingJumpItems {
                            selectedIds.insert(item.id)
                        }
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .background(palette.warning.opacity(0.12))
            }

            Rectangle().fill(palette.border).frame(height: 1)

            HStack(spacing: 10) {
                Text("已选择 \(selectedIds.count) / \(importedItems.count) 台主机")
                    .font(.system(size: 12))
                    .foregroundStyle(palette.textSecondary)
                Spacer()
                TermFlowSecondaryButton("取消", palette: palette) {
                    dismiss()
                }
                TermFlowPrimaryButton(
                    "导入所选",
                    icon: "square.and.arrow.down",
                    palette: palette,
                    isDisabled: selectedIds.isEmpty || !jumpAnalysis.missingJumpItems.isEmpty
                ) {
                    importSelectedHosts(resolvedJumpIdMap: jumpAnalysis.resolvedJumpIdMap)
                    dismiss()
                }
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 12)
            .background(palette.chromeBar)
        }
        .frame(width: 540, height: 480)
        .background(palette.canvasBg)
        .tint(palette.accent)
        .preferredColorScheme(palette.isDark ? .dark : .light)
        .onAppear(perform: loadConfig)
    }

    private func loadConfig() {
        let url = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".ssh", isDirectory: true)
            .appendingPathComponent("config", isDirectory: false)
        configPath = url.path
        guard FileManager.default.fileExists(atPath: url.path) else {
            importedItems = []
            return
        }
        do {
            let items = try SSHConfigImporter().importDetailedFromFile(at: url)
            importedItems = items
            selectedIds = Set(items.map(\.id))
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func importSelectedHosts(resolvedJumpIdMap: [UUID: UUID]) {
        var keyIdByPath: [String: UUID] = [:]
        for existing in workspace.vault.keys {
            let normalized = NSString(string: existing.privateKeyPath).expandingTildeInPath
            keyIdByPath[normalized] = existing.id
        }

        var newKeys: [SSHKeyEntry] = []
        var hostsToUpsert: [TermFlowCore.Host] = []

        for item in importedItems where selectedIds.contains(item.id) {
            var host = item.host
            if let jid = host.jumpHostId, let existingId = resolvedJumpIdMap[jid] {
                host.jumpHostId = existingId
            }
            if let rawPath = item.identityFilePath?.trimmingCharacters(in: .whitespacesAndNewlines),
               !rawPath.isEmpty {
                let expandedPath = NSString(string: rawPath).expandingTildeInPath
                if let existingKeyId = keyIdByPath[expandedPath] {
                    host.keyId = existingKeyId
                    host.authMethod = .privateKey
                } else {
                    let pubPath = expandedPath + ".pub"
                    let pubContent = (try? String(contentsOfFile: pubPath, encoding: .utf8))?
                        .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    let keyType = inferKeyType(fromPublicKey: pubContent, path: expandedPath)
                    let label = URL(fileURLWithPath: expandedPath).lastPathComponent
                    let entry = SSHKeyEntry(
                        label: label,
                        privateKeyPath: expandedPath,
                        publicKeyContent: pubContent,
                        keyType: keyType
                    )
                    keyIdByPath[expandedPath] = entry.id
                    newKeys.append(entry)
                    host.keyId = entry.id
                    host.authMethod = .privateKey
                }
            }
            hostsToUpsert.append(host)
        }

        workspace.vault.upsertHosts(hostsToUpsert, keys: newKeys)
    }

    private func inferKeyType(fromPublicKey pubContent: String, path: String) -> String {
        if pubContent.hasPrefix("ssh-ed25519") { return "ed25519" }
        if pubContent.hasPrefix("ssh-rsa") { return "rsa" }
        if pubContent.hasPrefix("ecdsa-") { return "ecdsa" }
        let lower = path.lowercased()
        if lower.contains("rsa") { return "rsa" }
        if lower.contains("ecdsa") { return "ecdsa" }
        return "ed25519"
    }
}

private struct ImportHostRowView: View {
    let item: ImportedSSHHost
    let isSelected: Bool
    let palette: AppChromePalette
    let onToggle: () -> Void

    @State private var isHovered: Bool = false

    var body: some View {
        let host = item.host
        Button(action: onToggle) {
            HStack(spacing: 11) {
                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                    .font(.system(size: 16, weight: .medium))
                    .foregroundStyle(isSelected ? palette.accent : palette.textTertiary)

                TermiusHostBadgeView(host: host, size: 32, cornerRadius: 8)

                VStack(alignment: .leading, spacing: 2) {
                    Text(host.label)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(palette.textPrimary)
                        .lineLimit(1)
                    Text(verbatim: TermFlowFormatting.hostSubtitle(host))
                        .font(.system(size: 11.5, design: .monospaced))
                        .foregroundStyle(palette.textSecondary)
                        .lineLimit(1)
                }

                Spacer()

                TermFlowBadge(
                    item.identityFilePath != nil || host.authMethod == .privateKey ? "私钥" : "SSH 代理",
                    tint: item.identityFilePath != nil || host.authMethod == .privateKey ? palette.connectedAccent : palette.accent
                )
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            .background(
                (isHovered ? palette.surfaceHover : palette.surfaceBg),
                in: RoundedRectangle(cornerRadius: 10, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(isSelected ? palette.accent.opacity(0.6) : Color.clear, lineWidth: 1)
            )
        }
        .buttonStyle(.termFlowFlat)
        .onHover { isHovered = $0 }
    }
}
