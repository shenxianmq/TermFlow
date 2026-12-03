import SwiftUI
import AppKit
import TermFlowCore

public struct KeychainView: View {
    @ObservedObject public var workspace: AppWorkspaceViewModel
    public let palette: AppChromePalette

    @State private var isGenerateSheetPresented: Bool = false
    @State private var statusMessage: String?
    @State private var errorMessage: String?

    public var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // Compact Termius top toolbar
            HStack(spacing: 10) {
                HStack(spacing: 8) {
                    Text("密钥管理")
                        .font(.system(size: 16, weight: .bold))
                        .foregroundStyle(palette.textPrimary)
                    if !workspace.vault.keys.isEmpty {
                        TermFlowBadge("\(workspace.vault.keys.count)", tint: palette.textSecondary)
                    }
                }

                Spacer(minLength: 12)

                TermFlowSecondaryButton("导入已有密钥", icon: "square.and.arrow.down", palette: palette) {
                    importExistingKey()
                }

                TermFlowPrimaryButton("生成密钥对", icon: "key.fill", palette: palette) {
                    isGenerateSheetPresented = true
                }
            }
            .padding(.horizontal, 20)
            .padding(.top, 16)
            .padding(.bottom, 12)

            if let statusMessage {
                HStack(spacing: 7) {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 12))
                        .foregroundStyle(palette.connectedAccent)
                    Text(statusMessage)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(palette.connectedAccent)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(palette.connectedSoft, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                .padding(.horizontal, 20)
                .padding(.bottom, 10)
            }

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

            if workspace.vault.keys.isEmpty {
                emptyState
            } else {
                ScrollView {
                    LazyVStack(spacing: 8) {
                        ForEach(workspace.vault.keys) { key in
                            KeychainRowView(
                                key: key,
                                palette: palette,
                                onCopyPublicKey: {
                                    let pb = NSPasteboard.general
                                    pb.clearContents()
                                    pb.setString(key.publicKeyContent, forType: .string)
                                    statusMessage = "已复制「\(key.label)」的公钥到剪贴板。"
                                    errorMessage = nil
                                },
                                onDelete: {
                                    workspace.vault.deleteKey(id: key.id)
                                }
                            )
                        }
                    }
                    .padding(20)
                }
            }
        }
        .background(palette.canvasBg)
        .sheet(isPresented: $isGenerateSheetPresented) {
            GenerateSSHKeySheet(workspace: workspace, palette: palette) { message in
                statusMessage = message
                errorMessage = nil
            }
            .dismissSheetOnOutsideClick()
        }
    }

    private var emptyState: some View {
        VStack(spacing: 14) {
            Spacer()
            ZStack {
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(palette.surfaceBg)
                    .frame(width: 56, height: 56)
                Image(systemName: "key.fill")
                    .font(.system(size: 22, weight: .medium))
                    .foregroundStyle(palette.textSecondary)
            }
            VStack(spacing: 4) {
                Text("暂无 SSH 密钥")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(palette.textPrimary)
                Text("导入本机 ~/.ssh 目录中的已有私钥，或直接生成新的 Ed25519 / RSA 密钥对")
                    .font(.system(size: 12.5))
                    .foregroundStyle(palette.textSecondary)
            }
            HStack(spacing: 10) {
                TermFlowSecondaryButton("导入已有密钥", icon: "square.and.arrow.down", palette: palette) {
                    importExistingKey()
                }
                TermFlowPrimaryButton("生成密钥对", icon: "key.fill", palette: palette) {
                    isGenerateSheetPresented = true
                }
            }
            .padding(.top, 4)
            Spacer()
        }
        .frame(maxWidth: .infinity)
    }

    private func importExistingKey() {
        let panel = NSOpenPanel()
        panel.title = "选择已有 SSH 私钥"
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.showsHiddenFiles = true
        panel.directoryURL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".ssh")
        guard panel.runModal() == .OK, let url = panel.url else { return }

        let path = url.path
        let label = url.lastPathComponent
        Task {
            do {
                let inspected = try await workspace.services.keyGenerator.inspectPublicKey(at: path)
                let entry = SSHKeyEntry(
                    label: label,
                    privateKeyPath: path,
                    publicKeyContent: inspected.publicKey,
                    keyType: inspected.keyType,
                    fingerprint: inspected.fingerprint
                )
                workspace.vault.upsertKey(entry)
                statusMessage = "已导入密钥「\(label)」（只读引用）。"
                errorMessage = nil
            } catch {
                let fallback = SSHKeyEntry(
                    label: label,
                    privateKeyPath: path,
                    publicKeyContent: "",
                    keyType: "ssh",
                    fingerprint: ""
                )
                workspace.vault.upsertKey(fallback)
                statusMessage = "已导入密钥引用「\(label)」。"
                errorMessage = nil
            }
        }
    }
}

// MARK: - Keychain Row

private struct KeychainRowView: View {
    let key: SSHKeyEntry
    let palette: AppChromePalette
    let onCopyPublicKey: () -> Void
    let onDelete: () -> Void

    @State private var isHovered: Bool = false
    @State private var isCopyHovered: Bool = false

    private var badgeColor: Color {
        key.keyType.lowercased().contains("ed25519")
            ? Color(hex: "#AF5FFF")
            : Color(hex: "#2091F6")
    }

    var body: some View {
        HStack(spacing: 14) {
            // 36pt rounded semantic badge (#AF5FFF / #2091F6)
            ZStack {
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .fill(badgeColor)
                    .frame(width: 36, height: 36)
                Image(systemName: "key.fill")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(.white)
            }

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 7) {
                    Text(key.label)
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundStyle(palette.textPrimary)
                        .lineLimit(1)
                    TermFlowBadge(key.keyType.uppercased(), tint: badgeColor)
                }
                Text(key.privateKeyPath)
                    .font(.system(size: 11.5, design: .monospaced))
                    .foregroundStyle(palette.textSecondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                if !key.fingerprint.isEmpty {
                    Text(key.fingerprint)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(palette.textTertiary)
                        .lineLimit(1)
                }
            }

            Spacer(minLength: 10)

            HStack(spacing: 6) {
                if !key.publicKeyContent.isEmpty {
                    Button(action: onCopyPublicKey) {
                        HStack(spacing: 5) {
                            Image(systemName: "doc.on.doc")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(isCopyHovered ? palette.textPrimary : palette.textSecondary)
                            Text("复制公钥")
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(palette.textPrimary)
                        }
                        .padding(.horizontal, 10)
                        .frame(height: 28)
                        .contentShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                        .background(
                            (isCopyHovered ? palette.canvasBg : palette.inputBg),
                            in: RoundedRectangle(cornerRadius: 7, style: .continuous)
                        )
                    }
                    .buttonStyle(.termFlowFlat)
                    .onHover { isCopyHovered = $0 }
                }

                TermFlowIconButton(
                    icon: "trash",
                    size: 28,
                    iconSize: 12,
                    foreground: palette.textSecondary,
                    hoverForeground: palette.danger,
                    hoverBackground: palette.danger.opacity(0.15),
                    palette: palette,
                    help: "从 TermFlow 资产库移除（不会删除磁盘上的原始密钥文件）"
                ) {
                    onDelete()
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .background(
            (isHovered ? palette.surfaceHover : palette.surfaceBg),
            in: RoundedRectangle(cornerRadius: 12, style: .continuous)
        )
        .onHover { isHovered = $0 }
    }
}

// MARK: - Generate SSH Key Sheet (Deep Navy Termius Structure)

private struct GenerateSSHKeySheet: View {
    @ObservedObject var workspace: AppWorkspaceViewModel
    let palette: AppChromePalette
    let onGenerated: (String) -> Void
    @Environment(\.dismiss) private var dismiss

    @State private var label: String = "termflow_ed25519"
    @State private var keyType: String = "ed25519"
    @State private var passphrase: String = ""
    @State private var isGenerating: Bool = false
    @State private var errorMessage: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // Deep navy header
            HStack(spacing: 12) {
                ZStack {
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .fill(Color(hex: "#AF5FFF"))
                        .frame(width: 36, height: 36)
                    Image(systemName: "key.fill")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(.white)
                }

                VStack(alignment: .leading, spacing: 2) {
                    Text("生成 SSH 密钥对")
                        .font(.system(size: 15.5, weight: .bold))
                        .foregroundStyle(palette.textPrimary)
                    Text("在本地安全生成新的公私钥并自动纳入资产库")
                        .font(.system(size: 11.5))
                        .foregroundStyle(palette.textSecondary)
                        .lineLimit(1)
                }

                Spacer()

                TermFlowIconButton(icon: "xmark", size: 28, iconSize: 11.5, palette: palette) {
                    dismiss()
                }
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 14)
            .background(palette.chromeBar)

            Rectangle().fill(palette.border).frame(height: 1)

            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    TermFlowSectionCard(title: "密钥参数", palette: palette) {
                        labeledField("密钥名称") {
                            TermFlowTextField("termflow_ed25519", text: $label, palette: palette, isMonospaced: true)
                        }

                        labeledField("加密算法") {
                            HStack(spacing: 4) {
                                algorithmOption("ed25519", title: "Ed25519（推荐）", icon: "bolt.shield.fill")
                                algorithmOption("rsa", title: "RSA 4096", icon: "lock.shield.fill")
                            }
                            .padding(3)
                            .background(palette.inputBg, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                        }

                        labeledField("密钥口令（可选，本地 AES-256 加密保存）") {
                            TermFlowTextField("留空表示无口令", text: $passphrase, palette: palette, isSecure: true)
                        }
                    }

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
                        .padding(.vertical, 7)
                        .background(palette.danger.opacity(0.14), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    }
                }
                .padding(18)
            }

            Rectangle().fill(palette.border).frame(height: 1)

            // Deep navy footer
            HStack(spacing: 10) {
                Spacer()
                TermFlowSecondaryButton("取消", palette: palette) {
                    dismiss()
                }
                TermFlowPrimaryButton(
                    isGenerating ? "生成中…" : "生成",
                    icon: "key.fill",
                    palette: palette,
                    isDisabled: isGenerating || label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ) {
                    generate()
                }
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 12)
            .background(palette.chromeBar)
        }
        .frame(width: 480, height: 420)
        .background(palette.canvasBg)
        .tint(palette.accent)
        .preferredColorScheme(palette.isDark ? .dark : .light)
    }

    private func algorithmOption(_ value: String, title: String, icon: String) -> some View {
        let isSelected = keyType == value
        return Button {
            keyType = value
        } label: {
            HStack(spacing: 6) {
                Image(systemName: icon)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(isSelected ? palette.accent : palette.textSecondary)
                Text(title)
                    .font(.system(size: 12, weight: isSelected ? .semibold : .medium))
                    .foregroundStyle(isSelected ? palette.textPrimary : palette.textSecondary)
            }
            .frame(maxWidth: .infinity)
            .frame(height: 28)
            .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
            .background(
                (isSelected ? palette.surfaceHover : Color.clear),
                in: RoundedRectangle(cornerRadius: 6, style: .continuous)
            )
        }
        .buttonStyle(.termFlowFlat)
    }

    private func labeledField<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(palette.textSecondary)
            content()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func generate() {
        isGenerating = true
        errorMessage = nil
        let cleanLabel = label.trimmingCharacters(in: .whitespacesAndNewlines)
        let destination = workspace.vault.dataDirectory.appendingPathComponent("keys", isDirectory: true)
        let pass = passphrase.isEmpty ? nil : passphrase

        Task {
            var generatedPrivateKeyPath: String?
            do {
                var entry = try await workspace.services.keyGenerator.generateKeyPair(
                    label: cleanLabel,
                    type: keyType,
                    destinationDirectory: destination,
                    passphrase: pass
                )
                generatedPrivateKeyPath = entry.privateKeyPath
                if let pass {
                    let secretId = "key-passphrase-\(entry.id.uuidString)"
                    try workspace.vault.secrets.saveSecret(pass, forKey: secretId)
                    entry.passphraseSecretId = secretId
                }
                workspace.vault.upsertKey(entry)
                isGenerating = false
                onGenerated("已生成 \(keyType.uppercased()) 密钥对「\(cleanLabel)」。")
                dismiss()
            } catch {
                if let privPath = generatedPrivateKeyPath {
                    try? FileManager.default.removeItem(atPath: privPath)
                    try? FileManager.default.removeItem(atPath: privPath + ".pub")
                }
                isGenerating = false
                errorMessage = "密钥生成或口令保存失败：\(error.localizedDescription)"
            }
        }
    }
}
