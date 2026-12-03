import SwiftUI
import AppKit
import UniformTypeIdentifiers
import TermFlowCore
import TermFlowEngine

public struct SettingsView: View {
    @ObservedObject public var workspace: AppWorkspaceViewModel
    public let palette: AppChromePalette

    @State private var backupMessage: String?
    @State private var backupWarning: String?
    @State private var backupError: String?
    @State private var pendingOverwriteURL: URL?
    @State private var isImportingBackup: Bool = false

    private let fontFamilies = ["SF Mono", "Menlo", "JetBrains Mono", "Monaco", "Courier New"]

    public var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                pageHeader
                appearanceSection
                typographySection
                inlineSnippetsSection
                backupSection
                updatesSection
            }
            .padding(24)
        }
        .background(palette.canvasBg)
        .tint(palette.accent)
        .preferredColorScheme(palette.isDark ? .dark : .light)
        .alert(
            "确认覆盖恢复本地数据？",
            isPresented: Binding(
                get: { pendingOverwriteURL != nil },
                set: { if !$0 { pendingOverwriteURL = nil } }
            ),
            presenting: pendingOverwriteURL
        ) { url in
            Button("取消", role: .cancel) {
                pendingOverwriteURL = nil
            }
            Button("覆盖恢复", role: .destructive) {
                pendingOverwriteURL = nil
                performBackupImport(url: url, merge: false)
            }
        } message: { url in
            Text("将停止所有运行中的端口转发，并使用「\(url.lastPathComponent)」完整覆盖当前主机、密钥、片段与转发规则。")
        }
    }

    private var pageHeader: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("设置与主题")
                .font(.system(size: 20, weight: .bold))
                .foregroundStyle(palette.textPrimary)
            Text("自定义终端外观、字体排版、行内补全、本地数据备份与应用更新")
                .font(.system(size: 12.5))
                .foregroundStyle(palette.textSecondary)
        }
    }

    // 1. Themes
    private var appearanceSection: some View {
        TermFlowSectionCard(title: "外观与终端主题", palette: palette, padding: 16) {
                    LazyVGrid(
                        columns: [GridItem(.adaptive(minimum: 175, maximum: 230), spacing: 12)],
                        spacing: 12
                    ) {
                        ForEach(ThemeCatalog.all) { theme in
                            ThemeSwatchCard(
                                theme: theme,
                                isSelected: workspace.vault.settings.themeId == theme.id,
                                palette: palette
                            ) {
                                workspace.vault.settings.themeId = theme.id
                                workspace.vault.settings.appearanceMode = theme.isDark ? "dark" : "light"
                                try? workspace.vault.saveNow()
                            }
                        }
                    }

                    Rectangle()
                        .fill(palette.border)
                        .frame(height: 1)

                    HStack(spacing: 12) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("主机卡片显示 IP 地址")
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(palette.textPrimary)
                            Text("默认仅显示 ssh, 用户名；开启后同时显示主机 IP 或域名")
                                .font(.system(size: 11.5))
                                .foregroundStyle(palette.textSecondary)
                        }
                        Spacer()
                        DarkToggleSwitch(
                            isOn: settingsBinding(\.showHostAddress),
                            palette: palette
                        )
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
                    .background(palette.inputBg, in: RoundedRectangle(cornerRadius: 9, style: .continuous))

                    HStack(spacing: 12) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("主机页显示本地终端")
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(palette.textPrimary)
                            Text("在主机列表顶部显示本机终端入口卡片（关闭后仍可通过 ⌘T 或顶栏 + 打开）")
                                .font(.system(size: 11.5))
                                .foregroundStyle(palette.textSecondary)
                        }
                        Spacer()
                        DarkToggleSwitch(
                            isOn: settingsBinding(\.showLocalTerminalCard),
                            palette: palette
                        )
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
                    .background(palette.inputBg, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
        }
    }

    // 2. Typography & Cursor
    private var typographySection: some View {
        TermFlowSectionCard(title: "字体与排版", palette: palette, padding: 16) {
                    HStack(alignment: .top, spacing: 16) {
                        labeledControl("终端字体") {
                            DarkFontMenu(
                                selection: settingsBinding(\.fontFamily),
                                options: fontFamilies,
                                palette: palette
                            )
                        }
                        .frame(width: 196)

                        labeledControl("字号", trailingValue: String(format: "%.1f pt", workspace.vault.settings.fontSize)) {
                            darkSliderBox {
                                Slider(value: settingsBinding(\.fontSize), in: 11...22, step: 0.5)
                                    .tint(palette.accent)
                            }
                        }

                        labeledControl("行高", trailingValue: String(format: "%.2f×", workspace.vault.settings.lineHeight)) {
                            darkSliderBox {
                                Slider(value: settingsBinding(\.lineHeight), in: 1.0...1.6, step: 0.05)
                                    .tint(palette.accent)
                            }
                        }
                    }

                    Rectangle()
                        .fill(palette.border)
                        .frame(height: 1)

                    HStack(alignment: .top, spacing: 20) {
                        labeledControl("光标样式") {
                            DarkSegmentedControl(
                                options: [
                                    (CursorStyle.block, "方块"),
                                    (CursorStyle.bar, "竖线"),
                                    (CursorStyle.underline, "下划线")
                                ],
                                selection: settingsBinding(\.cursorStyle),
                                palette: palette
                            )
                        }
                        .fixedSize(horizontal: true, vertical: false)

                        labeledControl("默认本地 Shell") {
                            TermFlowTextField(
                                "/bin/zsh",
                                text: settingsBinding(\.defaultShell),
                                palette: palette,
                                isMonospaced: true
                            )
                            .frame(width: 240)
                        }

                        Spacer(minLength: 0)
                    }

                    Rectangle()
                        .fill(palette.border)
                        .frame(height: 1)

                    HStack(spacing: 12) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("选中文本自动复制到剪贴板")
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(palette.textPrimary)
                            Text("在终端中拖选、双击或三击选中文本后自动写入系统剪贴板")
                                .font(.system(size: 11.5))
                                .foregroundStyle(palette.textSecondary)
                        }
                        Spacer()
                        DarkToggleSwitch(
                            isOn: settingsBinding(\.copyOnSelect),
                            palette: palette
                        )
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
                    .background(palette.inputBg, in: RoundedRectangle(cornerRadius: 9, style: .continuous))

                    HStack(spacing: 12) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("右键直接粘贴剪贴板内容")
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(palette.textPrimary)
                            Text("在终端内单击鼠标右键立即粘贴（TUI 鼠标模式下可按住 Shift + 右键粘贴）")
                                .font(.system(size: 11.5))
                                .foregroundStyle(palette.textSecondary)
                        }
                        Spacer()
                        DarkToggleSwitch(
                            isOn: settingsBinding(\.rightClickToPaste),
                            palette: palette
                        )
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
                    .background(palette.inputBg, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
        }
    }

    // 3. Inline Snippets Autocomplete
    private var inlineSnippetsSection: some View {
        TermFlowSectionCard(title: "行内代码片段补全", palette: palette, padding: 16) {
                    HStack(spacing: 12) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("在终端中启用行内代码片段补全")
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(palette.textPrimary)
                            Text("输入命令前缀时实时匹配已保存的代码片段候选")
                                .font(.system(size: 11.5))
                                .foregroundStyle(palette.textSecondary)
                        }

                        Spacer()

                        DarkToggleSwitch(
                            isOn: settingsBinding(\.inlineSnippetsEnabled),
                            palette: palette
                        )
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
                    .background(palette.inputBg, in: RoundedRectangle(cornerRadius: 9, style: .continuous))

                    HStack(alignment: .top, spacing: 20) {
                        labeledControl("回车键行为") {
                            DarkSegmentedControl(
                                options: [
                                    (SnippetEnterBehavior.insertAndRun, "填入并执行 (↵)"),
                                    (SnippetEnterBehavior.insertOnly, "仅填入")
                                ],
                                selection: settingsBinding(\.snippetEnterBehavior),
                                palette: palette
                            )
                        }
                        .fixedSize(horizontal: true, vertical: false)

                        labeledControl("最小触发字符") {
                            DarkCapsuleStepper(
                                value: settingsBinding(\.inlineSnippetMinChars),
                                range: 1...5,
                                unit: "字符",
                                palette: palette
                            )
                        }
                        .fixedSize(horizontal: true, vertical: false)

                        labeledControl("最大候选条数") {
                            DarkCapsuleStepper(
                                value: settingsBinding(\.inlineSnippetMaxResults),
                                range: 4...10,
                                unit: "条",
                                palette: palette
                            )
                        }
                        .fixedSize(horizontal: true, vertical: false)

                        Spacer(minLength: 0)
                    }
        }
    }

    // 4. Local Backup
    private var backupSection: some View {
        TermFlowSectionCard(title: "数据备份与迁移", palette: palette, padding: 16) {
                    HStack(spacing: 10) {
                        TermFlowPrimaryButton(
                            "导出本地备份",
                            icon: "square.and.arrow.up",
                            palette: palette,
                            isDisabled: isImportingBackup,
                            action: exportVaultJSON
                        )

                        TermFlowSecondaryButton(
                            "导入合并备份",
                            icon: "square.and.arrow.down",
                            palette: palette,
                            isDisabled: isImportingBackup
                        ) {
                            chooseBackupFile(merge: true)
                        }

                        TermFlowSecondaryButton(
                            "覆盖恢复备份",
                            icon: "arrow.counterclockwise",
                            palette: palette,
                            isDisabled: isImportingBackup
                        ) {
                            chooseBackupFile(merge: false)
                        }

                        TermFlowSecondaryButton(
                            "载入示例数据",
                            icon: "sparkles",
                            palette: palette,
                            isDisabled: isImportingBackup
                        ) {
                            loadSampleDataIntoVault()
                        }

                        Spacer(minLength: 12)

                        HStack(spacing: 6) {
                            Image(systemName: "folder.fill")
                                .font(.system(size: 11))
                                .foregroundStyle(palette.textTertiary)
                            Text(workspace.vault.dataDirectory.path)
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(palette.textSecondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .textSelection(.enabled)
                        }
                        .padding(.horizontal, 10)
                        .frame(height: 30)
                        .background(palette.inputBg, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                    }

                    if let backupMessage {
                        HStack(spacing: 7) {
                            Image(systemName: "checkmark.circle.fill")
                                .font(.system(size: 12))
                                .foregroundStyle(palette.connectedAccent)
                            Text(backupMessage)
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(palette.connectedAccent)
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(palette.connectedSoft, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                    }

                    if let backupWarning {
                        HStack(alignment: .top, spacing: 7) {
                            Image(systemName: "exclamationmark.circle.fill")
                                .font(.system(size: 12))
                                .foregroundStyle(palette.warning)
                                .padding(.top, 1)
                            Text(backupWarning)
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(palette.warning)
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 7)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(palette.warning.opacity(0.14), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                    }

                    if let backupError {
                        HStack(spacing: 7) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .font(.system(size: 12))
                                .foregroundStyle(palette.danger)
                            Text(backupError)
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(palette.danger)
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(palette.danger.opacity(0.14), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                    }
        }
    }

    // 5. App Updates & Version
    private var updatesSection: some View {
        TermFlowSectionCard(title: "应用更新与版本", palette: palette, padding: 16) {
                    HStack(spacing: 12) {
                        VStack(alignment: .leading, spacing: 4) {
                            HStack(spacing: 8) {
                                Text("TermFlow")
                                    .font(.system(size: 13.5, weight: .bold))
                                    .foregroundStyle(palette.textPrimary)
                                TermFlowBadge(workspace.updater.currentVersionDisplay, tint: palette.accent)
                            }
                            Text("原生 macOS SSH 终端、SFTP 文件管理与命令片段工作台")
                                .font(.system(size: 12))
                                .foregroundStyle(palette.textSecondary)
                            Text("作者：shenxianmq · 开源仓库：github.com/shenxianmq/TermFlow")
                                .font(.system(size: 11.5, design: .monospaced))
                                .foregroundStyle(palette.textSecondary)
                        }

                        Spacer()

                        TermFlowSecondaryButton(
                            "GitHub 仓库",
                            icon: "arrow.up.right.square",
                            palette: palette
                        ) {
                            workspace.updater.openRepositoryInBrowser()
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
                    .background(palette.inputBg, in: RoundedRectangle(cornerRadius: 9, style: .continuous))

                    HStack(spacing: 12) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("启动时自动检查更新")
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(palette.textPrimary)
                            Text("每日最多静默检查一次 GitHub Releases，仅在发现未跳过的新版本时提醒")
                                .font(.system(size: 11.5))
                                .foregroundStyle(palette.textSecondary)
                        }
                        Spacer()
                        DarkToggleSwitch(
                            isOn: settingsBinding(\.automaticallyCheckForUpdates),
                            palette: palette
                        )
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
                    .background(palette.inputBg, in: RoundedRectangle(cornerRadius: 9, style: .continuous))

                    HStack(spacing: 10) {
                        TermFlowPrimaryButton(
                            workspace.updater.state.isChecking ? "检查中…" : "检查更新",
                            icon: "arrow.triangle.2.circlepath",
                            palette: palette,
                            isDisabled: workspace.updater.state.isBusy
                        ) {
                            workspace.updater.checkForUpdates(manual: true)
                        }

                        if workspace.updater.state.release != nil {
                            TermFlowSecondaryButton(
                                "查看更新详情",
                                icon: "arrow.down.circle",
                                palette: palette
                            ) {
                                workspace.updater.presentUpdateSheet()
                            }
                        }

                        Spacer(minLength: 12)

                        if let lastCheckedAt = workspace.vault.settings.lastUpdateCheckAt {
                            HStack(spacing: 5) {
                                Image(systemName: "clock")
                                    .font(.system(size: 10.5))
                                    .foregroundStyle(palette.textTertiary)
                                Text(verbatim: "上次检查：\(Self.formatUpdateCheckTime(lastCheckedAt))")
                                    .font(.system(size: 11, design: .monospaced))
                                    .foregroundStyle(palette.textSecondary)
                            }
                            .padding(.horizontal, 10)
                            .frame(height: 28)
                            .background(palette.inputBg, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                        }
                    }

            updateStatusFeedbackView
        }
    }

    // MARK: - Update Status Feedback

    @ViewBuilder
    private var updateStatusFeedbackView: some View {
        switch workspace.updater.state {
        case .idle:
            EmptyView()

        case .checking:
            HStack(spacing: 8) {
                ProgressView()
                    .controlSize(.small)
                Text("正在连接 GitHub Releases 检查新版本…")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(palette.textSecondary)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(palette.inputBg, in: RoundedRectangle(cornerRadius: 7, style: .continuous))

        case .upToDate(let currentVersion):
            HStack(spacing: 7) {
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 12))
                    .foregroundStyle(palette.connectedAccent)
                Text("当前已是最新版本（v\(currentVersion)）。")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(palette.connectedAccent)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(palette.connectedSoft, in: RoundedRectangle(cornerRadius: 7, style: .continuous))

        case .available(let release):
            Button {
                workspace.updater.presentUpdateSheet()
            } label: {
                HStack(spacing: 7) {
                    Image(systemName: "arrow.down.circle.fill")
                        .font(.system(size: 12))
                        .foregroundStyle(palette.accent)
                    Text("发现新版本 \(release.version.displayString)，点击查看更新说明并安装")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(palette.accent)
                    Spacer(minLength: 4)
                    Image(systemName: "chevron.right")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(palette.accent)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                .background(palette.accentSoft, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
            }
            .buttonStyle(.termFlowFlat)

        case .downloading(let progress, let release):
            HStack(spacing: 8) {
                ProgressView()
                    .controlSize(.small)
                Text(verbatim: "正在下载 \(release.version.displayString)（\(Int((min(max(progress, 0), 1) * 100).rounded()))%）…")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(palette.accent)
                Spacer()
                Button("查看进度") {
                    workspace.updater.presentUpdateSheet()
                }
                .buttonStyle(.termFlowFlat)
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(palette.accent)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(palette.accentSoft, in: RoundedRectangle(cornerRadius: 7, style: .continuous))

        case .readyToInstall(_, let release):
            HStack(spacing: 7) {
                Image(systemName: "checkmark.seal.fill")
                    .font(.system(size: 12))
                    .foregroundStyle(palette.connectedAccent)
                Text("新版本 \(release.version.displayString) 已下载并校验通过。")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(palette.connectedAccent)
                Spacer()
                Button("查看详情") {
                    workspace.updater.presentUpdateSheet()
                }
                .buttonStyle(.termFlowFlat)
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(palette.accent)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(palette.connectedSoft, in: RoundedRectangle(cornerRadius: 7, style: .continuous))

        case .installing(let release):
            HStack(spacing: 8) {
                ProgressView()
                    .controlSize(.small)
                Text("正在安装 \(release.version.displayString) 并重启应用…")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(palette.accent)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(palette.accentSoft, in: RoundedRectangle(cornerRadius: 7, style: .continuous))

        case .failed(let errorMessage):
            HStack(alignment: .top, spacing: 7) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 12))
                    .foregroundStyle(palette.danger)
                    .padding(.top, 1)
                Text(errorMessage)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(palette.danger)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(palette.danger.opacity(0.14), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
        }
    }

    private static func formatUpdateCheckTime(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        return formatter.string(from: date)
    }

    // MARK: - Layout Helpers

    private func labeledControl<Content: View>(
        _ title: String,
        trailingValue: String? = nil,
        @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text(title)
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(palette.textSecondary)
                if let trailingValue {
                    Spacer(minLength: 4)
                    Text(verbatim: trailingValue)
                        .font(.system(size: 11, weight: .semibold, design: .monospaced))
                        .foregroundStyle(palette.textPrimary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1.5)
                        .background(palette.inputBg, in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                }
            }
            content()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func darkSliderBox<Content: View>(@ViewBuilder slider: () -> Content) -> some View {
        slider()
            .padding(.horizontal, 10)
            .frame(height: 32)
            .background(palette.inputBg, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    private func settingsBinding<Value>(_ keyPath: WritableKeyPath<AppSettings, Value>) -> Binding<Value> {
        Binding(
            get: { workspace.vault.settings[keyPath: keyPath] },
            set: { newValue in
                workspace.vault.settings[keyPath: keyPath] = newValue
                workspace.vault.scheduleSave()
            }
        )
    }

    // MARK: - Backup Actions

    private func exportVaultJSON() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.json]
        panel.nameFieldStringValue = "termflow-vault.json"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let data = try workspace.vault.exportSnapshotData()
            try data.write(to: url, options: .atomic)
            backupMessage = "已导出本地备份至 \(url.lastPathComponent)。"
            backupError = nil
        } catch {
            backupError = error.localizedDescription
        }
    }

    private func chooseBackupFile(merge: Bool) {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json]
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        if merge {
            performBackupImport(url: url, merge: true)
        } else {
            pendingOverwriteURL = url
        }
    }

    private func performBackupImport(url: URL, merge: Bool) {
        isImportingBackup = true
        backupMessage = nil
        backupWarning = nil
        backupError = nil

        Task {
            do {
                let data = try await Task.detached(priority: .userInitiated) {
                    try Data(contentsOf: url)
                }.value
                let report = try await workspace.importVaultBackup(data: data, merge: merge)
                isImportingBackup = false
                backupMessage = merge
                    ? "已从 \(url.lastPathComponent) 导入并合并数据。"
                    : "已从 \(url.lastPathComponent) 覆盖恢复本地数据。"

                var notices: [String] = []
                if report.missingSecretsCount > 0 {
                    notices.append("\(report.missingSecretsCount) 项密码或私钥口令需重新输入绑定（备份文件不包含敏感凭据）")
                }
                if report.missingKeyFilesCount > 0 {
                    notices.append("\(report.missingKeyFilesCount) 个引用的本地私钥文件在本机不存在，请检查路径或重新导入")
                }
                if report.repairedReferencesCount > 0 {
                    notices.append("已自动修复 \(report.repairedReferencesCount) 处失效的分组/跳板/密钥引用")
                }
                if report.removedOrphanRulesCount > 0 {
                    notices.append("已移除 \(report.removedOrphanRulesCount) 条指向不存在主机的端口转发规则")
                }
                if !notices.isEmpty {
                    backupWarning = notices.joined(separator: "；") + "。"
                }
            } catch {
                isImportingBackup = false
                backupError = error.localizedDescription
            }
        }
    }

    private func loadSampleDataIntoVault() {
        isImportingBackup = true
        backupMessage = nil
        backupWarning = nil
        backupError = nil

        Task {
            do {
                _ = try await workspace.loadSampleData()
                isImportingBackup = false
                backupMessage = "已载入示例主机、端口转发与常用代码片段。"
            } catch {
                isImportingBackup = false
                backupError = error.localizedDescription
            }
        }
    }
}

// MARK: - Theme Swatch Card

private struct ThemeSwatchCard: View {
    let theme: TerminalTheme
    let isSelected: Bool
    let palette: AppChromePalette
    let onSelect: () -> Void

    @State private var isHovered: Bool = false

    var body: some View {
        Button(action: onSelect) {
            VStack(alignment: .leading, spacing: 9) {
                // Mini terminal preview
                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 4) {
                        Circle().fill(Color(hex: theme.ansiPaletteHex[1])).frame(width: 6, height: 6)
                        Circle().fill(Color(hex: theme.ansiPaletteHex[3])).frame(width: 6, height: 6)
                        Circle().fill(Color(hex: theme.ansiPaletteHex[2])).frame(width: 6, height: 6)
                        Spacer()
                        Text(theme.isDark ? "DARK" : "LIGHT")
                            .font(.system(size: 8.5, weight: .bold, design: .monospaced))
                            .foregroundStyle(Color(hex: theme.foregroundHex).opacity(0.45))
                    }

                    HStack(spacing: 4) {
                        Text("$")
                            .foregroundStyle(Color(hex: theme.accentHex))
                        Text("docker ps -a")
                            .foregroundStyle(Color(hex: theme.foregroundHex))
                    }
                    .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                    .lineLimit(1)

                    HStack(spacing: 4) {
                        ForEach(1..<7, id: \.self) { idx in
                            RoundedRectangle(cornerRadius: 2, style: .continuous)
                                .fill(Color(hex: theme.ansiPaletteHex[idx]))
                                .frame(width: 15, height: 4.5)
                        }
                    }
                }
                .padding(9)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    Color(hex: theme.backgroundHex),
                    in: RoundedRectangle(cornerRadius: 7, style: .continuous)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .strokeBorder(Color.white.opacity(theme.isDark ? 0.06 : 0.14), lineWidth: 1)
                )

                HStack(spacing: 6) {
                    Text(theme.name)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(palette.textPrimary)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    if isSelected {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.system(size: 13.5))
                            .foregroundStyle(palette.accent)
                    }
                }
            }
            .padding(10)
            .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            .background(
                (isHovered ? palette.surfaceHover : palette.inputBg),
                in: RoundedRectangle(cornerRadius: 10, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(
                        isSelected ? palette.accent : Color.clear,
                        lineWidth: 1.5
                    )
            )
        }
        .buttonStyle(.termFlowFlat)
        .onHover { isHovered = $0 }
    }
}

// MARK: - Dark Segmented Control

private struct DarkSegmentedControl<T: Hashable>: View {
    let options: [(T, String)]
    @Binding var selection: T
    let palette: AppChromePalette

    @State private var hoveredIndex: Int?

    var body: some View {
        HStack(spacing: 3) {
            ForEach(Array(options.enumerated()), id: \.offset) { idx, option in
                let isSelected = selection == option.0
                let isHovered = hoveredIndex == idx
                Button {
                    selection = option.0
                } label: {
                    Text(verbatim: option.1)
                        .font(.system(size: 12, weight: isSelected ? .semibold : .medium))
                        .foregroundStyle(
                            isSelected
                                ? Color.white
                                : (isHovered ? palette.textPrimary : palette.textSecondary)
                        )
                        .padding(.horizontal, 12)
                        .frame(height: 26)
                        .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                        .background(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .fill(
                                    isSelected
                                        ? palette.accent
                                        : (isHovered ? palette.surfaceHover.opacity(0.65) : Color.clear)
                                )
                        )
                }
                .buttonStyle(.termFlowFlat)
                .onHover { hovering in
                    hoveredIndex = hovering ? idx : (hoveredIndex == idx ? nil : hoveredIndex)
                }
            }
        }
        .padding(3)
        .background(palette.inputBg, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }
}

// MARK: - Custom Dark Capsule Stepper (Replaces macOS Light-Gray Native Stepper)

private struct DarkCapsuleStepper: View {
    @Binding var value: Int
    let range: ClosedRange<Int>
    let unit: String
    let palette: AppChromePalette

    @State private var minusHovered: Bool = false
    @State private var plusHovered: Bool = false

    private var canDecrement: Bool { value > range.lowerBound }
    private var canIncrement: Bool { value < range.upperBound }

    var body: some View {
        HStack(spacing: 2) {
            Button {
                if canDecrement { value -= 1 }
            } label: {
                Image(systemName: "minus")
                    .font(.system(size: 10.5, weight: .bold))
                    .foregroundStyle(
                        canDecrement
                            ? (minusHovered ? palette.textPrimary : palette.textSecondary)
                            : palette.textTertiary.opacity(0.45)
                    )
                    .frame(width: 26, height: 26)
                    .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                    .background(
                        (minusHovered && canDecrement ? palette.surfaceHover : Color.clear),
                        in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                    )
            }
            .buttonStyle(.termFlowFlat)
            .disabled(!canDecrement)
            .onHover { minusHovered = $0 }

            Text(verbatim: "\(value) \(unit)")
                .font(.system(size: 12, weight: .semibold, design: .monospaced))
                .foregroundStyle(palette.textPrimary)
                .frame(minWidth: 58)
                .multilineTextAlignment(.center)

            Button {
                if canIncrement { value += 1 }
            } label: {
                Image(systemName: "plus")
                    .font(.system(size: 10.5, weight: .bold))
                    .foregroundStyle(
                        canIncrement
                            ? (plusHovered ? palette.textPrimary : palette.textSecondary)
                            : palette.textTertiary.opacity(0.45)
                    )
                    .frame(width: 26, height: 26)
                    .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                    .background(
                        (plusHovered && canIncrement ? palette.surfaceHover : Color.clear),
                        in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                    )
            }
            .buttonStyle(.termFlowFlat)
            .disabled(!canIncrement)
            .onHover { plusHovered = $0 }
        }
        .padding(3)
        .background(palette.inputBg, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }
}

// MARK: - Custom Full-Width Dark Font Menu (Zero Nested System Gray Chrome)

private struct DarkFontMenu: View {
    @Binding var selection: String
    let options: [String]
    let palette: AppChromePalette

    @State private var isHovered: Bool = false

    var body: some View {
        ZStack {
            HStack(spacing: 8) {
                Text(selection)
                    .font(.system(size: 12.5, weight: .medium, design: .monospaced))
                    .foregroundStyle(palette.textPrimary)
                    .lineLimit(1)
                Spacer(minLength: 4)
                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(isHovered ? palette.textPrimary : palette.textSecondary)
            }
            .padding(.horizontal, 11)
            .frame(maxWidth: .infinity)
            .frame(height: 32)
            .background(
                (isHovered ? palette.surfaceHover : palette.inputBg),
                in: RoundedRectangle(cornerRadius: 8, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(isHovered ? palette.borderStrong : palette.border, lineWidth: 1)
            )
            .allowsHitTesting(false)

            Menu {
                ForEach(options, id: \.self) { font in
                    Button {
                        selection = font
                    } label: {
                        if selection == font {
                            Label(font, systemImage: "checkmark")
                        } else {
                            Text(font)
                        }
                    }
                }
            } label: {
                Color.clear
                    .frame(maxWidth: .infinity)
                    .frame(height: 32)
                    .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .opacity(0.015)
        }
        .frame(height: 32)
        .onHover { isHovered = $0 }
    }
}

// MARK: - Custom Termius-Style Toggle Switch (Always Vivid Even When Window Unfocused)

private struct DarkToggleSwitch: View {
    @Binding var isOn: Bool
    let palette: AppChromePalette

    @State private var isHovered: Bool = false

    var body: some View {
        Button {
            withAnimation(.spring(response: 0.22, dampingFraction: 0.82)) {
                isOn.toggle()
            }
        } label: {
            ZStack(alignment: isOn ? .trailing : .leading) {
                Capsule(style: .continuous)
                    .fill(
                        isOn
                            ? (isHovered ? palette.connectedAccentBright : palette.connectedAccent)
                            : (isHovered ? palette.surfaceHover : palette.borderStrong)
                    )
                    .frame(width: 38, height: 22)

                Circle()
                    .fill(Color.white)
                    .frame(width: 18, height: 18)
                    .shadow(color: Color.black.opacity(0.22), radius: 1.5, x: 0, y: 1)
                    .padding(2)
            }
            .contentShape(Capsule(style: .continuous))
        }
        .buttonStyle(.termFlowFlat)
        .onHover { isHovered = $0 }
        .accessibilityAddTraits(.isButton)
        .accessibilityValue(isOn ? "已开启" : "已关闭")
    }
}
