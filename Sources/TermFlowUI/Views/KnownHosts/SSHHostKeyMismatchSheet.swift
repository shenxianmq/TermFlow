import SwiftUI
import TermFlowCore

/// Confirmation sheet presented when OpenSSH rejects a connection due to a changed host key.
public struct SSHHostKeyMismatchSheet: View {
    public let mismatch: SSHHostKeyMismatch
    public let errorText: String?
    public let palette: AppChromePalette
    public let primaryActionTitle: String
    public let onCancel: () -> Void
    public let onConfirmReplace: () -> Void

    public init(
        mismatch: SSHHostKeyMismatch,
        errorText: String? = nil,
        palette: AppChromePalette,
        primaryActionTitle: String = "更新指纹并重连",
        onCancel: @escaping () -> Void,
        onConfirmReplace: @escaping () -> Void
    ) {
        self.mismatch = mismatch
        self.errorText = errorText
        self.palette = palette
        self.primaryActionTitle = primaryActionTitle
        self.onCancel = onCancel
        self.onConfirmReplace = onConfirmReplace
    }

    public var body: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 16) {
                HStack(alignment: .top, spacing: 12) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .fill(palette.warning.opacity(0.16))
                            .frame(width: 38, height: 38)
                        Image(systemName: "exclamationmark.shield.fill")
                            .font(.system(size: 18, weight: .semibold))
                            .foregroundStyle(palette.warning)
                    }

                    VStack(alignment: .leading, spacing: 4) {
                        Text("主机指纹已变更")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(palette.textPrimary)
                        Text("远程主机 \(mismatch.displayHost) 的 SSH 公钥与本机已保存的记录不一致。如该设备近期重装系统、刷机或更换了同地址设备，可替换旧指纹后继续连接。")
                            .font(.system(size: 12.5))
                            .foregroundStyle(palette.textSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }

                VStack(alignment: .leading, spacing: 10) {
                    detailRow(label: "主机", value: mismatch.displayHost, monospaced: true)

                    if let fingerprint = mismatch.fingerprint, !fingerprint.isEmpty {
                        let typeLabel = mismatch.keyType.map { "新指纹 (\($0))" } ?? "新指纹"
                        detailRow(label: typeLabel, value: fingerprint, monospaced: true)
                    }

                    let recordLocation: String = {
                        if let line = mismatch.offendingLineNumber {
                            return "\(mismatch.knownHostsPath)（第 \(line) 行）"
                        }
                        return mismatch.knownHostsPath
                    }()
                    detailRow(label: "冲突记录", value: recordLocation, monospaced: true)
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(palette.surfaceBg, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .strokeBorder(palette.border, lineWidth: 1)
                )

                if let errorText, !errorText.isEmpty {
                    HStack(spacing: 7) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.system(size: 12))
                            .foregroundStyle(palette.danger)
                        Text(errorText)
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(palette.danger)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(palette.danger.opacity(0.12), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                }
            }
            .padding(20)

            Rectangle().fill(palette.border).frame(height: 1)

            HStack(spacing: 10) {
                Spacer()
                TermFlowSecondaryButton("取消", palette: palette) {
                    onCancel()
                }
                TermFlowPrimaryButton(
                    primaryActionTitle,
                    icon: "checkmark.shield",
                    tint: palette.accent,
                    hoverTint: palette.accentHover,
                    palette: palette
                ) {
                    onConfirmReplace()
                }
            }
            .padding(.horizontal, 20)
            .padding(.top, 14)
            .padding(.bottom, 16)
            .background(palette.chromeBar)
        }
        .frame(width: 480)
        .background(palette.canvasBg)
        .tint(palette.accent)
        .preferredColorScheme(palette.isDark ? .dark : .light)
    }

    private func detailRow(label: String, value: String, monospaced: Bool) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(label)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(palette.textTertiary)
            Text(value)
                .font(monospaced ? .system(size: 12, design: .monospaced) : .system(size: 12.5))
                .foregroundStyle(palette.textPrimary)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}
