import SwiftUI
import TermFlowCore

public struct PortForwardingView: View {
    @ObservedObject public var workspace: AppWorkspaceViewModel
    public let palette: AppChromePalette

    @State private var isCreatingRule: Bool = false
    @State private var editingRule: PortForwardRule?

    private var runningCount: Int {
        workspace.vault.portForwards.reduce(0) { count, rule in
            if case .running = workspace.tunnelStatuses[rule.id] {
                return count + 1
            }
            return count
        }
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // Compact Termius top toolbar
            HStack(spacing: 10) {
                HStack(spacing: 8) {
                    Text("端口转发")
                        .font(.system(size: 16, weight: .bold))
                        .foregroundStyle(palette.textPrimary)
                    if runningCount > 0 {
                        TermFlowBadge("\(runningCount) 运行中", tint: palette.connectedAccent)
                    } else if !workspace.vault.portForwards.isEmpty {
                        TermFlowBadge("\(workspace.vault.portForwards.count)", tint: palette.textSecondary)
                    }
                }

                Spacer(minLength: 12)

                TermFlowPrimaryButton(
                    "新建隧道",
                    icon: "plus",
                    palette: palette,
                    isDisabled: workspace.vault.hosts.isEmpty
                ) {
                    isCreatingRule = true
                }
            }
            .padding(.horizontal, 20)
            .padding(.top, 16)
            .padding(.bottom, 12)

            Rectangle()
                .fill(palette.border)
                .frame(height: 1)

            if workspace.vault.portForwards.isEmpty {
                emptyState
            } else {
                ScrollView {
                    LazyVStack(spacing: 8) {
                        ForEach(workspace.vault.portForwards) { rule in
                            TunnelRowView(
                                rule: rule,
                                host: workspace.vault.hosts.first(where: { $0.id == rule.hostId }),
                                status: workspace.tunnelStatuses[rule.id] ?? .stopped,
                                palette: palette,
                                onToggle: { Task { await workspace.toggleTunnel(rule) } },
                                onEdit: { editingRule = rule },
                                onDelete: { Task { await workspace.deletePortForward(rule) } }
                            )
                        }
                    }
                    .padding(20)
                }
            }
        }
        .background(palette.canvasBg)
        .task {
            await workspace.refreshTunnelStatuses()
        }
        .sheet(isPresented: $isCreatingRule) {
            PortForwardEditorSheet(rule: nil, workspace: workspace, palette: palette)
                .dismissSheetOnOutsideClick()
        }
        .sheet(item: $editingRule) { rule in
            PortForwardEditorSheet(rule: rule, workspace: workspace, palette: palette)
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
                Image(systemName: "arrow.left.arrow.right")
                    .font(.system(size: 22, weight: .medium))
                    .foregroundStyle(palette.textSecondary)
            }
            VStack(spacing: 4) {
                Text("暂无端口转发规则")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(palette.textPrimary)
                Text(
                    workspace.vault.hosts.isEmpty
                        ? "请先在主机列表中添加 SSH 服务器，再创建本地、远程或 SOCKS5 隧道"
                        : "创建本地 (-L)、远程 (-R) 或动态 SOCKS5 (-D) 加密 SSH 隧道"
                )
                .font(.system(size: 12.5))
                .foregroundStyle(palette.textSecondary)
            }
            if !workspace.vault.hosts.isEmpty {
                TermFlowPrimaryButton("新建隧道", icon: "plus", palette: palette) {
                    isCreatingRule = true
                }
                .padding(.top, 4)
            }
            Spacer()
        }
        .frame(maxWidth: .infinity)
    }
}

// MARK: - Tunnel Row

private struct TunnelRowView: View {
    let rule: PortForwardRule
    let host: TermFlowCore.Host?
    let status: TunnelStatus
    let palette: AppChromePalette
    let onToggle: () -> Void
    let onEdit: () -> Void
    let onDelete: () -> Void

    @State private var isHovered: Bool = false
    @State private var isActionHovered: Bool = false

    private var isRunning: Bool {
        if case .running = status { return true }
        return false
    }

    private var isStarting: Bool {
        if case .starting = status { return true }
        return false
    }

    private var isFailed: Bool {
        if case .failed = status { return true }
        return false
    }

    private var badgeFill: Color {
        if isRunning { return palette.connectedAccent }
        if isStarting { return palette.warning }
        if isFailed { return palette.danger }
        return palette.inputBg
    }

    private var badgeForeground: Color {
        (isRunning || isStarting || isFailed) ? .white : palette.textSecondary
    }

    var body: some View {
        HStack(spacing: 14) {
            // 36pt rounded semantic badge (Emerald when running, muted gray when stopped)
            ZStack {
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .fill(badgeFill)
                    .frame(width: 36, height: 36)
                Image(systemName: directionIcon(rule.direction))
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(badgeForeground)
            }

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 7) {
                    Text(rule.label)
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundStyle(palette.textPrimary)
                        .lineLimit(1)
                    TermFlowBadge(directionBadge(rule.direction), tint: palette.accent)
                    statusBadge(status)
                }

                HStack(spacing: 8) {
                    Text(verbatim: TermFlowFormatting.portMapping(rule))
                        .font(.system(size: 12, design: .monospaced))
                        .foregroundStyle(palette.textSecondary)
                        .lineLimit(1)
                    if let host {
                        Text("经由 \(host.label)")
                            .font(.system(size: 11.5))
                            .foregroundStyle(palette.textTertiary)
                            .lineLimit(1)
                    }
                }

                if case .failed(let message) = status {
                    Text(message)
                        .font(.system(size: 11))
                        .foregroundStyle(palette.danger)
                        .lineLimit(2)
                }
            }

            Spacer(minLength: 10)

            HStack(spacing: 6) {
                // Start / Stop button (Emerald green for Start)
                Button(action: onToggle) {
                    HStack(spacing: 5) {
                        if !isStarting {
                            Image(systemName: isRunning ? "stop.fill" : "play.fill")
                                .font(.system(size: 9.5, weight: .bold))
                        }
                        Text(isStarting ? "启动中…" : (isRunning ? "停止" : "启动"))
                            .font(.system(size: 12, weight: .semibold))
                    }
                    .foregroundStyle(
                        isStarting
                            ? palette.warning
                            : (isRunning ? palette.danger : Color.white)
                    )
                    .padding(.horizontal, 12)
                    .frame(height: 28)
                    .contentShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                    .background(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .fill(actionButtonFill)
                    )
                }
                .buttonStyle(.termFlowFlat)
                .disabled(isStarting)
                .onHover { isActionHovered = $0 }

                TermFlowIconButton(
                    icon: "pencil",
                    size: 28,
                    iconSize: 12,
                    foreground: (isRunning || isStarting) ? palette.textTertiary.opacity(0.45) : palette.textSecondary,
                    hoverForeground: (isRunning || isStarting) ? palette.textTertiary.opacity(0.45) : palette.textPrimary,
                    hoverBackground: (isRunning || isStarting) ? Color.clear : palette.canvasBg.opacity(0.65),
                    palette: palette,
                    help: isRunning ? "请先停止隧道后再修改" : (isStarting ? "隧道启动中，暂不可修改" : "编辑隧道")
                ) {
                    onEdit()
                }
                .disabled(isRunning || isStarting)

                TermFlowIconButton(
                    icon: "trash",
                    size: 28,
                    iconSize: 12,
                    foreground: isStarting ? palette.textTertiary.opacity(0.45) : palette.textSecondary,
                    hoverForeground: isStarting ? palette.textTertiary.opacity(0.45) : palette.danger,
                    hoverBackground: isStarting ? Color.clear : palette.danger.opacity(0.15),
                    palette: palette,
                    help: "删除隧道规则"
                ) {
                    onDelete()
                }
                .disabled(isStarting)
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

    private var actionButtonFill: Color {
        if isStarting {
            return palette.warning.opacity(0.16)
        }
        if isRunning {
            return palette.danger.opacity(isActionHovered ? 0.24 : 0.16)
        }
        return isActionHovered ? palette.connectedAccentBright : palette.connectedAccent
    }

    private func directionIcon(_ direction: PortForwardDirection) -> String {
        switch direction {
        case .local: return "arrow.right.circle.fill"
        case .remote: return "arrow.left.circle.fill"
        case .dynamic: return "network"
        }
    }

    private func directionBadge(_ direction: PortForwardDirection) -> String {
        switch direction {
        case .local: return "本地 -L"
        case .remote: return "远程 -R"
        case .dynamic: return "SOCKS5 -D"
        }
    }

    @ViewBuilder
    private func statusBadge(_ status: TunnelStatus) -> some View {
        switch status {
        case .stopped:
            TermFlowBadge("已停止", tint: palette.textSecondary)
        case .starting:
            TermFlowBadge("启动中", tint: palette.warning)
        case .running(let pid):
            TermFlowBadge("运行中 · PID \(pid)", tint: palette.connectedAccent)
        case .failed:
            TermFlowBadge("异常", tint: palette.danger)
        }
    }
}

// MARK: - Port Forward Editor Sheet (Deep Navy Termius Structure)

private struct PortForwardEditorSheet: View {
    let existingRule: PortForwardRule?
    @ObservedObject var workspace: AppWorkspaceViewModel
    let palette: AppChromePalette
    @Environment(\.dismiss) private var dismiss

    @State private var label: String = ""
    @State private var hostId: UUID?
    @State private var direction: PortForwardDirection = .local
    @State private var bindAddress: String = "127.0.0.1"
    @State private var localPortText: String = "15432"
    @State private var remoteHost: String = "127.0.0.1"
    @State private var remotePortText: String = "5432"

    init(rule: PortForwardRule?, workspace: AppWorkspaceViewModel, palette: AppChromePalette) {
        self.existingRule = rule
        self.workspace = workspace
        self.palette = palette
    }

    private var previewMapping: String {
        let bind = bindAddress.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "127.0.0.1" : bindAddress
        let lPort = Int(localPortText) ?? 15432
        let rHost = remoteHost.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "127.0.0.1" : remoteHost
        let rPort = Int(remotePortText) ?? 5432
        switch direction {
        case .local:
            return "\(bind):\(lPort) → \(rHost):\(rPort)"
        case .remote:
            return "\(bind):\(rPort) ← \(rHost):\(lPort)"
        case .dynamic:
            return "SOCKS5 \(bind):\(lPort)"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // Deep navy header
            HStack(spacing: 12) {
                ZStack {
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .fill(palette.connectedAccent)
                        .frame(width: 36, height: 36)
                    Image(systemName: "arrow.left.arrow.right")
                        .font(.system(size: 14, weight: .bold))
                        .foregroundStyle(.white)
                }

                VStack(alignment: .leading, spacing: 2) {
                    Text(existingRule == nil ? "新建端口转发规则" : "编辑端口转发规则")
                        .font(.system(size: 15.5, weight: .bold))
                        .foregroundStyle(palette.textPrimary)
                    Text(verbatim: previewMapping)
                        .font(.system(size: 11.5, design: .monospaced))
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
                    TermFlowSectionCard(title: "基本配置", palette: palette) {
                        labeledField("规则名称") {
                            TermFlowTextField("Postgres 数据库隧道", text: $label, palette: palette)
                        }

                        labeledField("SSH 主机") {
                            darkMenuPicker {
                                Picker("", selection: $hostId) {
                                    ForEach(workspace.vault.hosts) { host in
                                        Text("\(host.label) (\(host.hostname))").tag(UUID?.some(host.id))
                                    }
                                }
                            }
                        }

                        labeledField("转发类型") {
                            HStack(spacing: 4) {
                                directionOption(.local, title: "本地 -L", icon: "arrow.right.circle.fill")
                                directionOption(.remote, title: "远程 -R", icon: "arrow.left.circle.fill")
                                directionOption(.dynamic, title: "SOCKS5 -D", icon: "network")
                            }
                            .padding(3)
                            .background(palette.inputBg, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                        }
                    }

                    TermFlowSectionCard(title: "监听与目标端点", palette: palette) {
                        HStack(spacing: 12) {
                            labeledField("本地监听地址") {
                                TermFlowTextField("127.0.0.1", text: $bindAddress, palette: palette, isMonospaced: true)
                            }
                            labeledField("本地端口") {
                                TermFlowTextField("15432", text: $localPortText, palette: palette, isMonospaced: true)
                            }
                            .frame(width: 120)
                        }

                        if direction != .dynamic {
                            HStack(spacing: 12) {
                                labeledField("目标主机") {
                                    TermFlowTextField("127.0.0.1", text: $remoteHost, palette: palette, isMonospaced: true)
                                }
                                labeledField("远程端口") {
                                    TermFlowTextField("5432", text: $remotePortText, palette: palette, isMonospaced: true)
                                }
                                .frame(width: 120)
                            }
                        }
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
                    "保存规则",
                    palette: palette,
                    isDisabled: hostId == nil
                ) {
                    save()
                }
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 12)
            .background(palette.chromeBar)
        }
        .frame(width: 520, height: direction == .dynamic ? 450 : 510)
        .background(palette.canvasBg)
        .tint(palette.accent)
        .preferredColorScheme(palette.isDark ? .dark : .light)
        .onAppear {
            if let existing = existingRule {
                label = existing.label
                hostId = existing.hostId
                direction = existing.direction
                bindAddress = existing.bindAddress
                localPortText = "\(existing.localPort)"
                remoteHost = existing.remoteHost
                remotePortText = "\(existing.remotePort)"
            } else {
                hostId = workspace.vault.hosts.first?.id
            }
        }
    }

    private func directionOption(_ mode: PortForwardDirection, title: String, icon: String) -> some View {
        let isSelected = direction == mode
        return Button {
            direction = mode
        } label: {
            HStack(spacing: 5) {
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

    private func darkMenuPicker<Content: View>(@ViewBuilder picker: () -> Content) -> some View {
        picker()
            .labelsHidden()
            .pickerStyle(.menu)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 8)
            .frame(height: 32)
            .background(palette.inputBg, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(palette.border, lineWidth: 1)
            )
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

    private func save() {
        guard let targetHostId = hostId else { return }
        let localPort = Int(localPortText) ?? 8080
        let remotePort = direction == .dynamic ? 0 : (Int(remotePortText) ?? 80)
        let cleanLabel = label.trimmingCharacters(in: .whitespacesAndNewlines)

        let rule = PortForwardRule(
            id: existingRule?.id ?? UUID(),
            label: cleanLabel.isEmpty ? "隧道 :\(localPort)" : cleanLabel,
            hostId: targetHostId,
            direction: direction,
            bindAddress: bindAddress.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "127.0.0.1" : bindAddress,
            localPort: localPort,
            remoteHost: remoteHost.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "127.0.0.1" : remoteHost,
            remotePort: remotePort,
            autoStart: existingRule?.autoStart ?? false
        )
        workspace.vault.upsertPortForward(rule)
        dismiss()
    }
}
