import SwiftUI
import TermFlowCore
import TermFlowEngine

public struct UpdateSheetView: View {
    @ObservedObject public var updater: AppUpdateController
    public let palette: AppChromePalette
    @Environment(\.dismiss) private var dismiss

    public init(updater: AppUpdateController, palette: AppChromePalette) {
        self.updater = updater
        self.palette = palette
    }

    private var canDismiss: Bool {
        if case .installing = updater.state {
            return false
        }
        return true
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            headerBar
            Rectangle().fill(palette.border).frame(height: 1)

            contentBody
                .frame(maxWidth: .infinity)
                .background(palette.canvasBg)

            Rectangle().fill(palette.border).frame(height: 1)
            footerBar
        }
        .frame(width: 540)
        .background(palette.canvasBg)
        .tint(palette.accent)
        .preferredColorScheme(palette.isDark ? .dark : .light)
        .interactiveDismissDisabled(!canDismiss)
    }

    // MARK: - Header

    private var headerBar: some View {
        HStack(spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(headerBadgeTint)
                    .frame(width: 38, height: 38)
                Image(systemName: headerIcon)
                    .font(.system(size: 16.5, weight: .semibold))
                    .foregroundStyle(.white)
            }

            VStack(alignment: .leading, spacing: 2) {
                Text(headerTitle)
                    .font(.system(size: 15.5, weight: .bold))
                    .foregroundStyle(palette.textPrimary)
                Text(verbatim: headerSubtitle)
                    .font(.system(size: 11.5, design: .monospaced))
                    .foregroundStyle(palette.textSecondary)
                    .lineLimit(1)
            }

            Spacer()

            if canDismiss {
                TermFlowIconButton(
                    icon: "xmark",
                    size: 28,
                    iconSize: 11.5,
                    palette: palette,
                    help: "关闭"
                ) {
                    updater.remindLater()
                    dismiss()
                }
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 14)
        .background(palette.chromeBar)
    }

    private var headerBadgeTint: Color {
        switch updater.state {
        case .upToDate:
            return palette.connectedAccent
        case .failed:
            return palette.danger
        case .idle, .checking, .available, .downloading, .readyToInstall, .installing:
            return palette.accent
        }
    }

    private var headerIcon: String {
        switch updater.state {
        case .upToDate:
            return "checkmark.seal.fill"
        case .failed:
            return "exclamationmark.triangle.fill"
        case .checking:
            return "arrow.triangle.2.circlepath"
        case .idle, .available, .downloading, .readyToInstall, .installing:
            return "arrow.down.app.fill"
        }
    }

    private var headerTitle: String {
        switch updater.state {
        case .idle, .checking:
            return "检查应用更新"
        case .upToDate:
            return "已是最新版本"
        case .available(let release):
            return "发现新版本 \(release.version.displayString)"
        case .downloading(_, let release):
            return "正在下载 \(release.version.displayString)"
        case .readyToInstall(_, let release):
            return "新版本 \(release.version.displayString) 已就绪"
        case .installing(let release):
            return "正在安装 \(release.version.displayString)"
        case .failed:
            return "检查或更新失败"
        }
    }

    private var headerSubtitle: String {
        if let release = updater.state.release {
            return "\(updater.currentVersionDisplay) → \(release.version.displayString)"
        }
        return "当前版本 \(updater.currentVersionDisplay)"
    }

    // MARK: - Content Body

    @ViewBuilder
    private var contentBody: some View {
        switch updater.state {
        case .idle, .checking:
            VStack(spacing: 12) {
                ProgressView()
                    .controlSize(.regular)
                Text("正在连接 GitHub Releases 检查最新版本…")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(palette.textPrimary)
                Text("仓库：github.com/shenxianmq/TermFlow")
                    .font(.system(size: 11.5, design: .monospaced))
                    .foregroundStyle(palette.textSecondary)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 44)
            .padding(.horizontal, 24)

        case .upToDate(let currentVersion):
            VStack(spacing: 12) {
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 34))
                    .foregroundStyle(palette.connectedAccent)
                Text("TermFlow v\(currentVersion) 已是最新版本")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(palette.textPrimary)
                Text("你正在使用最新的稳定版本，无需更新。")
                    .font(.system(size: 12))
                    .foregroundStyle(palette.textSecondary)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 36)
            .padding(.horizontal, 24)

        case .failed(let message):
            VStack(alignment: .leading, spacing: 12) {
                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 16))
                        .foregroundStyle(palette.danger)
                        .padding(.top, 1)
                    VStack(alignment: .leading, spacing: 4) {
                        Text("无法完成更新操作")
                            .font(.system(size: 13.5, weight: .semibold))
                            .foregroundStyle(palette.textPrimary)
                        Text(message)
                            .font(.system(size: 12))
                            .foregroundStyle(palette.textSecondary)
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(14)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(palette.danger.opacity(0.12), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(palette.danger.opacity(0.28), lineWidth: 1)
                )

                Text("你可以稍后重试，或直接前往 GitHub Releases 页面手动下载最新版本。")
                    .font(.system(size: 11.5))
                    .foregroundStyle(palette.textSecondary)
            }
            .padding(20)

        case .available(let release):
            releaseDetailsBody(release: release, downloadProgress: nil, stagedAppURL: nil, isInstalling: false)

        case .downloading(let progress, let release):
            releaseDetailsBody(release: release, downloadProgress: progress, stagedAppURL: nil, isInstalling: false)

        case .readyToInstall(let appURL, let release):
            releaseDetailsBody(release: release, downloadProgress: nil, stagedAppURL: appURL, isInstalling: false)

        case .installing(let release):
            releaseDetailsBody(release: release, downloadProgress: nil, stagedAppURL: nil, isInstalling: true)
        }
    }

    private func releaseDetailsBody(
        release: AppReleaseInfo,
        downloadProgress: Double?,
        stagedAppURL: URL?,
        isInstalling: Bool
    ) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            // Version & Metadata Summary Bar
            HStack(spacing: 10) {
                HStack(spacing: 6) {
                    TermFlowBadge(updater.currentVersionDisplay, tint: palette.textSecondary)
                    Image(systemName: "arrow.right")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(palette.textTertiary)
                    TermFlowBadge(release.version.displayString, tint: palette.accent)
                }

                Spacer()

                if let publishedAt = release.publishedAt {
                    Label(Self.formatDate(publishedAt), systemImage: "calendar")
                        .font(.system(size: 11.5))
                        .foregroundStyle(palette.textSecondary)
                }

                if let size = release.downloadAssetSize, size > 0 {
                    Label(Self.formatByteCount(size), systemImage: "doc.zipper")
                        .font(.system(size: 11.5, design: .monospaced))
                        .foregroundStyle(palette.textSecondary)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .background(palette.surfaceBg, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .strokeBorder(palette.border, lineWidth: 1)
            )

            // Release Notes
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text(release.title.isEmpty ? "更新说明" : release.title)
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(palette.textPrimary)
                        .lineLimit(1)
                    Spacer()
                    Text("Release Notes")
                        .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                        .foregroundStyle(palette.textTertiary)
                }

                ScrollView {
                    releaseNotesView(release.releaseNotes)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(12)
                }
                .frame(minHeight: 150, maxHeight: 220)
                .background(palette.surfaceBg, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(palette.border, lineWidth: 1)
                )
            }

            // Progress or Status Section
            if let progress = downloadProgress {
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text(progress >= 0.995 ? "下载完成，正在解压并校验签名…" : "正在下载更新包…")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(palette.textPrimary)
                        Spacer()
                        Text(verbatim: "\(Int((min(max(progress, 0), 1) * 100).rounded()))%")
                            .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                            .foregroundStyle(palette.accent)
                    }

                    GeometryReader { geo in
                        ZStack(alignment: .leading) {
                            Capsule(style: .continuous)
                                .fill(palette.inputBg)
                            Capsule(style: .continuous)
                                .fill(palette.accent)
                                .frame(width: max(6, geo.size.width * CGFloat(min(max(progress, 0), 1))))
                                .animation(.easeOut(duration: 0.15), value: progress)
                        }
                    }
                    .frame(height: 7)

                    if let assetName = release.downloadAssetName {
                        Text(verbatim: assetName)
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(palette.textTertiary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }
                .padding(12)
                .background(palette.surfaceBg, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .strokeBorder(palette.border, lineWidth: 1)
                )
            } else if isInstalling {
                HStack(spacing: 10) {
                    ProgressView()
                        .controlSize(.small)
                    Text("正在原子替换应用并重启 TermFlow，请稍候…")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(palette.textPrimary)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(palette.accentSoft, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
            } else if stagedAppURL != nil && !updater.isRunningInAppBundle {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "info.circle.fill")
                        .font(.system(size: 13))
                        .foregroundStyle(palette.warning)
                        .padding(.top, 1)
                    Text("新版本已下载并通过签名校验。当前为开发态运行（非 .app 应用包），无法原地自动替换，请在 Finder 中查看已解压的 TermFlow.app，或前往 GitHub 手动下载。")
                        .font(.system(size: 11.5))
                        .foregroundStyle(palette.textPrimary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(11)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(palette.warning.opacity(0.14), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
            } else if !release.canAutoInstall {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "arrow.up.right.circle.fill")
                        .font(.system(size: 13))
                        .foregroundStyle(palette.accent)
                        .padding(.top, 1)
                    Text("该版本未提供可自动替换的 .zip 安装包，请点击下方「前往 GitHub 下载」手动获取最新版本。")
                        .font(.system(size: 11.5))
                        .foregroundStyle(palette.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(palette.accentSoft, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
            }
        }
        .padding(18)
    }

    @ViewBuilder
    private func releaseNotesView(_ rawNotes: String) -> some View {
        let trimmed = rawNotes.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            Text("此版本未附带更新说明，可前往 GitHub Release 页面查看完整变更记录。")
                .font(.system(size: 12))
                .foregroundStyle(palette.textSecondary)
        } else {
            let lines = trimmed.components(separatedBy: .newlines)
            VStack(alignment: .leading, spacing: 5) {
                ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                    let stripped = line.trimmingCharacters(in: .whitespaces)
                    if stripped.isEmpty {
                        Spacer().frame(height: 3)
                    } else if stripped.hasPrefix("### ") {
                        Text(String(stripped.dropFirst(4)))
                            .font(.system(size: 12.5, weight: .semibold))
                            .foregroundStyle(palette.textPrimary)
                            .padding(.top, 4)
                    } else if stripped.hasPrefix("## ") {
                        Text(String(stripped.dropFirst(3)))
                            .font(.system(size: 13, weight: .bold))
                            .foregroundStyle(palette.textPrimary)
                            .padding(.top, 5)
                    } else if stripped.hasPrefix("# ") {
                        Text(String(stripped.dropFirst(2)))
                            .font(.system(size: 13.5, weight: .bold))
                            .foregroundStyle(palette.textPrimary)
                            .padding(.top, 5)
                    } else if stripped.hasPrefix("- ") || stripped.hasPrefix("* ") {
                        HStack(alignment: .top, spacing: 6) {
                            Text("•")
                                .font(.system(size: 12, weight: .bold))
                                .foregroundStyle(palette.accent)
                            Text(String(stripped.dropFirst(2)))
                                .font(.system(size: 12))
                                .foregroundStyle(palette.textPrimary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    } else {
                        Text(stripped)
                            .font(.system(size: 12))
                            .foregroundStyle(palette.textPrimary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            .textSelection(.enabled)
        }
    }

    // MARK: - Footer

    @ViewBuilder
    private var footerBar: some View {
        HStack(spacing: 8) {
            switch updater.state {
            case .available(let release):
                TermFlowSecondaryButton("跳过此版本", palette: palette) {
                    updater.skipVersion(release)
                    dismiss()
                }
                TermFlowSecondaryButton("稍后提醒", palette: palette) {
                    updater.remindLater()
                    dismiss()
                }

                Spacer()

                if release.canAutoInstall {
                    TermFlowSecondaryButton("前往 GitHub 下载", icon: "arrow.up.right.square", palette: palette) {
                        updater.openReleaseInBrowser(release)
                    }
                    TermFlowPrimaryButton(
                        "立即更新并重启",
                        icon: "arrow.down.circle.fill",
                        tint: palette.accent,
                        hoverTint: palette.accentHover,
                        palette: palette
                    ) {
                        updater.startDownloadAndInstall(release)
                    }
                } else {
                    TermFlowPrimaryButton(
                        "前往 GitHub 下载",
                        icon: "arrow.up.right.square",
                        tint: palette.accent,
                        hoverTint: palette.accentHover,
                        palette: palette
                    ) {
                        updater.openReleaseInBrowser(release)
                    }
                }

            case .downloading(_, let release):
                TermFlowSecondaryButton("取消下载", palette: palette) {
                    updater.cancelDownload()
                }
                Spacer()
                TermFlowSecondaryButton("前往 GitHub 下载", icon: "arrow.up.right.square", palette: palette) {
                    updater.openReleaseInBrowser(release)
                }

            case .readyToInstall(let appURL, let release):
                TermFlowSecondaryButton("关闭", palette: palette) {
                    updater.remindLater()
                    dismiss()
                }
                Spacer()
                TermFlowSecondaryButton("前往 GitHub 下载", icon: "arrow.up.right.square", palette: palette) {
                    updater.openReleaseInBrowser(release)
                }
                if updater.isRunningInAppBundle {
                    TermFlowPrimaryButton(
                        "立即重启并安装",
                        icon: "arrow.clockwise",
                        tint: palette.accent,
                        hoverTint: palette.accentHover,
                        palette: palette
                    ) {
                        updater.installAndRelaunch(appURL: appURL, release: release)
                    }
                } else {
                    TermFlowPrimaryButton(
                        "在 Finder 中显示",
                        icon: "folder.fill",
                        tint: palette.accent,
                        hoverTint: palette.accentHover,
                        palette: palette
                    ) {
                        updater.revealInFinder(appURL)
                    }
                }

            case .installing:
                Spacer()
                Text("正在完成更新，请勿强行退出…")
                    .font(.system(size: 11.5))
                    .foregroundStyle(palette.textSecondary)

            case .failed:
                TermFlowSecondaryButton("前往 GitHub", icon: "arrow.up.right.square", palette: palette) {
                    updater.openRepositoryInBrowser()
                }
                Spacer()
                TermFlowSecondaryButton("关闭", palette: palette) {
                    updater.remindLater()
                    dismiss()
                }
                TermFlowPrimaryButton(
                    "重新检查",
                    icon: "arrow.clockwise",
                    tint: palette.accent,
                    hoverTint: palette.accentHover,
                    palette: palette
                ) {
                    updater.checkForUpdates(manual: true, presentSheetImmediately: true)
                }

            case .idle, .checking, .upToDate:
                TermFlowSecondaryButton("前往 GitHub", icon: "arrow.up.right.square", palette: palette) {
                    updater.openRepositoryInBrowser()
                }
                Spacer()
                TermFlowPrimaryButton(
                    "完成",
                    tint: palette.accent,
                    hoverTint: palette.accentHover,
                    palette: palette
                ) {
                    updater.remindLater()
                    dismiss()
                }
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 12)
        .background(palette.chromeBar)
    }

    // MARK: - Formatting Helpers

    private static func formatDate(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.string(from: date)
    }

    private static func formatByteCount(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
}
