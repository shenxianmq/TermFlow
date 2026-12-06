import SwiftUI
import TermFlowCore

public enum HostEditorError: LocalizedError, Equatable {
    case emptyHostname
    case missingPassword
    case secretSaveFailed(String)

    public var errorDescription: String? {
        switch self {
        case .emptyHostname:
            return "请输入主机名或 IP 地址。"
        case .missingPassword:
            return "密码认证方式下必须输入连接密码。"
        case .secretSaveFailed(let detail):
            return "密码保存失败，已中止保存：\(detail)"
        }
    }
}

public struct HostEditorSheet: View {
    private let existingHost: TermFlowCore.Host?
    @ObservedObject public var workspace: AppWorkspaceViewModel
    public let palette: AppChromePalette
    @Environment(\.dismiss) private var dismiss

    @State private var label: String = ""
    @State private var hostname: String = ""
    @State private var portText: String = "22"
    @State private var username: String = "root"
    @State private var authMethod: AuthMethod = .sshAgent
    @State private var keyId: UUID?
    @State private var passwordInput: String = ""
    @State private var loadedStoredPassword: String?
    @State private var passwordLoadFailed: Bool = false
    @State private var groupId: UUID?
    @State private var jumpHostId: UUID?
    @State private var tagsText: String = ""
    @State private var startupSnippet: String = ""
    @State private var themeId: String = ""
    @State private var keepAliveText: String = "30"
    @State private var compression: Bool = false
    @State private var isFavorite: Bool = false
    private enum SnippetBindingFilter: Hashable {
        case all
        case enabled
        case dedicated
    }

    @State private var notes: String = ""
    @State private var errorMessage: String?
    @State private var draftHostId: UUID = UUID()
    @State private var snippetOverrides: [UUID: Bool] = [:]
    @State private var snippetFilterQuery: String = ""
    @State private var snippetFilterMode: SnippetBindingFilter = .all

    public enum LoadedPasswordState: Equatable {
        case none
        case loaded(String)
        case unavailable
    }

    private var passwordPlaceholder: String {
        if existingHost?.passwordSecretId != nil {
            return passwordLoadFailed
                ? "未能读取原密码，输入新密码覆盖或留空保持不变"
                : "留空则保持原密码"
        }
        return "输入连接密码（本地 AES-256 加密保存）"
    }

    public static func loadExistingPassword(
        for host: TermFlowCore.Host?,
        secrets: any SecretStore
    ) -> LoadedPasswordState {
        guard let host,
              host.authMethod == .password,
              let secretId = host.passwordSecretId,
              !secretId.isEmpty else {
            return .none
        }
        do {
            if let value = try secrets.loadSecret(forKey: secretId), !value.isEmpty {
                return .loaded(value)
            }
            return .unavailable
        } catch {
            return .unavailable
        }
    }

    public init(host: TermFlowCore.Host?, workspace: AppWorkspaceViewModel, palette: AppChromePalette) {
        self.existingHost = host
        self.workspace = workspace
        self.palette = palette
    }

    private var previewBadgeStyle: TermiusHostBadgeStyle {
        let parsedTags = tagsText
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        return TermiusHostBadgeResolver.resolve(label: label, hostname: hostname, tags: parsedTags)
    }

    private var subtitlePreview: String {
        let hostTrim = hostname.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !hostTrim.isEmpty else { return "配置 SSH 连接地址与认证信息" }
        let userTrim = username.trimmingCharacters(in: .whitespacesAndNewlines)
        let user = userTrim.isEmpty ? NSUserName() : userTrim
        let port = Int(portText) ?? 22
        return port == 22 ? "ssh · \(user)@\(hostTrim)" : "ssh · \(user)@\(hostTrim):\(port)"
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // Deep navy header with live semantic badge preview
            HStack(spacing: 12) {
                TermiusHostBadgeView(style: previewBadgeStyle, size: 36, cornerRadius: 9)

                VStack(alignment: .leading, spacing: 2) {
                    Text(existingHost == nil ? "新建 SSH 主机" : "编辑主机")
                        .font(.system(size: 15.5, weight: .bold))
                        .foregroundStyle(palette.textPrimary)
                    Text(verbatim: subtitlePreview)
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
                    // Section 1: Basic Connection Info
                    TermFlowSectionCard(title: "基本信息", palette: palette) {
                        HStack(spacing: 12) {
                            labeledField("名称") {
                                TermFlowTextField("Demo Cloud VPS", text: $label, palette: palette)
                            }
                            labeledField("分组") {
                                darkMenuPicker {
                                    Picker("", selection: $groupId) {
                                        Text("无分组").tag(UUID?.none)
                                        ForEach(workspace.vault.groups) { g in
                                            Text(g.name).tag(UUID?.some(g.id))
                                        }
                                    }
                                }
                            }
                            .frame(width: 170)
                        }

                        HStack(spacing: 12) {
                            labeledField("主机名 / IP") {
                                TermFlowTextField("192.0.2.10", text: $hostname, palette: palette, isMonospaced: true)
                            }
                            labeledField("端口") {
                                TermFlowTextField("22", text: $portText, palette: palette, isMonospaced: true)
                            }
                            .frame(width: 86)
                            labeledField("用户名") {
                                TermFlowTextField("ubuntu", text: $username, palette: palette, isMonospaced: true)
                            }
                            .frame(width: 136)
                        }
                    }

                    // Section 2: Authentication
                    TermFlowSectionCard(title: "身份认证", palette: palette) {
                        VStack(alignment: .leading, spacing: 12) {
                            labeledField("认证方式") {
                                authMethodSegment
                            }

                            if authMethod == .privateKey {
                                labeledField("SSH 密钥") {
                                    darkMenuPicker {
                                        Picker("", selection: $keyId) {
                                            Text("选择密钥…").tag(UUID?.none)
                                            ForEach(workspace.vault.keys) { key in
                                                Text("\(key.label) (\(key.keyType))").tag(UUID?.some(key.id))
                                            }
                                        }
                                    }
                                }
                            } else if authMethod == .password {
                                labeledField("密码") {
                                    TermFlowTextField(
                                        passwordPlaceholder,
                                        text: $passwordInput,
                                        palette: palette,
                                        isSecure: true,
                                        isMonospaced: true,
                                        allowCopy: true
                                    )
                                }
                            }
                        }
                    }

                    // Section 3: Network & Appearance
                    TermFlowSectionCard(title: "连接与外观", palette: palette) {
                        HStack(spacing: 12) {
                            labeledField("跳板机 (ProxyJump)") {
                                darkMenuPicker {
                                    Picker("", selection: $jumpHostId) {
                                        Text("直连").tag(UUID?.none)
                                        ForEach(workspace.vault.hosts.filter { $0.id != existingHost?.id }) { candidate in
                                            Text("\(candidate.label) (\(candidate.hostname))").tag(UUID?.some(candidate.id))
                                        }
                                    }
                                }
                            }

                            labeledField("独立主题") {
                                darkMenuPicker {
                                    Picker("", selection: $themeId) {
                                        Text("跟随全局主题").tag("")
                                        ForEach(ThemeCatalog.all) { theme in
                                            Text(theme.name).tag(theme.id)
                                        }
                                    }
                                }
                            }
                        }

                        HStack(spacing: 12) {
                            labeledField("标签（逗号分隔）") {
                                TermFlowTextField("ubuntu, docker, nas", text: $tagsText, palette: palette)
                            }
                            labeledField("心跳间隔（秒）") {
                                TermFlowTextField("30", text: $keepAliveText, palette: palette, isMonospaced: true)
                            }
                            .frame(width: 120)
                        }

                        HStack(spacing: 22) {
                            Toggle("启用压缩 (-C)", isOn: $compression)
                                .toggleStyle(.checkbox)
                                .foregroundStyle(palette.textPrimary)
                            Toggle("设为收藏", isOn: $isFavorite)
                                .toggleStyle(.checkbox)
                                .foregroundStyle(palette.textPrimary)
                        }
                        .font(.system(size: 12.5))
                        .padding(.top, 2)
                    }

                    // Section 4: Automation & Notes
                    TermFlowSectionCard(title: "自动化与备注", palette: palette) {
                        labeledField("登录后自动执行命令（可选）") {
                            TermFlowTextField("docker ps", text: $startupSnippet, palette: palette, isMonospaced: true)
                        }

                        labeledField("备注") {
                            TermFlowTextField("主机用途或实例说明…", text: $notes, palette: palette)
                        }
                    }

                    // Section 5: Associated Snippets (Reverse Binding & Exclusion)
                    TermFlowSectionCard(title: "关联代码片段", palette: palette) {
                        hostSnippetsBindingSection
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
                        .padding(.vertical, 8)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(palette.danger.opacity(0.14), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    }
                }
                .padding(18)
            }

            Rectangle().fill(palette.border).frame(height: 1)

            HStack(spacing: 10) {
                Spacer()
                TermFlowSecondaryButton("取消", palette: palette) {
                    dismiss()
                }
                TermFlowPrimaryButton(
                    "保存",
                    palette: palette,
                    isDisabled: hostname.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ) {
                    saveHost()
                }
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 16)
            .background(palette.chromeBar)
        }
        .frame(width: 580, height: 640)
        .background(palette.canvasBg)
        .tint(palette.accent)
        .preferredColorScheme(palette.isDark ? .dark : .light)
        .onAppear(perform: loadExisting)
    }

    private var authMethodSegment: some View {
        HStack(spacing: 4) {
            authOption(.sshAgent, title: "SSH 代理", icon: "person.badge.key.fill")
            authOption(.privateKey, title: "私钥认证", icon: "key.fill")
            authOption(.password, title: "密码认证", icon: "lock.fill")
        }
        .padding(3)
        .background(palette.inputBg, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    private func authOption(_ method: AuthMethod, title: String, icon: String) -> some View {
        let isSelected = authMethod == method
        return Button {
            authMethod = method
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

    private func effectiveScope(for snippet: Snippet) -> SnippetScope {
        var scope = snippet.scope
        if let override = snippetOverrides[snippet.id] {
            scope.setEnabled(override, forHostId: draftHostId, groupId: groupId)
        }
        return scope
    }

    private func isSnippetEnabledForDraftHost(_ snippet: Snippet) -> Bool {
        effectiveScope(for: snippet).isApplicable(to: .host(id: draftHostId, groupId: groupId))
    }

    private var filteredBindingSnippets: [Snippet] {
        let context = SnippetTargetContext.host(id: draftHostId, groupId: groupId)
        let trimmed = snippetFilterQuery.trimmingCharacters(in: .whitespacesAndNewlines)

        let base = workspace.vault.snippets.filter { snippet in
            let scope = effectiveScope(for: snippet)
            switch snippetFilterMode {
            case .all:
                break
            case .enabled:
                if !scope.isApplicable(to: context) { return false }
            case .dedicated:
                if !scope.isDedicated(to: context) { return false }
            }
            guard !trimmed.isEmpty else { return true }
            return snippet.label.localizedCaseInsensitiveContains(trimmed)
                || snippet.command.localizedCaseInsensitiveContains(trimmed)
                || snippet.category.localizedCaseInsensitiveContains(trimmed)
                || (snippet.normalizedSubCategory?.localizedCaseInsensitiveContains(trimmed) ?? false)
        }

        return base.sorted { lhs, rhs in
            let lScope = effectiveScope(for: lhs)
            let rScope = effectiveScope(for: rhs)
            let lDed = lScope.isDedicated(to: context)
            let rDed = rScope.isDedicated(to: context)
            if lDed != rDed { return lDed && !rDed }
            let lApp = lScope.isApplicable(to: context)
            let rApp = rScope.isApplicable(to: context)
            if lApp != rApp { return lApp && !rApp }
            return lhs.label.localizedCaseInsensitiveCompare(rhs.label) == .orderedAscending
        }
    }

    @ViewBuilder
    private var hostSnippetsBindingSection: some View {
        if workspace.vault.snippets.isEmpty {
            Text("暂无代码片段，可在侧栏「代码片段」中创建后绑定")
                .font(.system(size: 12))
                .foregroundStyle(palette.textTertiary)
                .padding(.vertical, 4)
        } else {
            let enabledCount = workspace.vault.snippets.filter { isSnippetEnabledForDraftHost($0) }.count
            let rows = filteredBindingSnippets

            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    TermFlowTextField(
                        "筛选代码片段…",
                        text: $snippetFilterQuery,
                        palette: palette,
                        leadingIcon: "magnifyingglass"
                    )

                    HStack(spacing: 2) {
                        snippetBindingFilterButton("全部", mode: .all)
                        snippetBindingFilterButton("已启用 \(enabledCount)", mode: .enabled)
                        snippetBindingFilterButton("专属", mode: .dedicated)
                    }
                    .padding(2)
                    .background(palette.inputBg, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                }

                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        if rows.isEmpty {
                            Text("当前筛选条件下无匹配片段")
                                .font(.system(size: 12))
                                .foregroundStyle(palette.textTertiary)
                                .frame(maxWidth: .infinity, alignment: .center)
                                .padding(.vertical, 16)
                        } else {
                            ForEach(rows) { snippet in
                                hostSnippetBindingRow(snippet)
                            }
                        }
                    }
                    .padding(6)
                }
                .frame(minHeight: 112, maxHeight: 196)
                .background(palette.inputBg, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(palette.border, lineWidth: 1)
                )
            }
        }
    }

    private func snippetBindingFilterButton(_ title: String, mode: SnippetBindingFilter) -> some View {
        let isActive = snippetFilterMode == mode
        return Button {
            snippetFilterMode = mode
        } label: {
            Text(title)
                .font(.system(size: 11, weight: isActive ? .semibold : .medium))
                .foregroundStyle(isActive ? palette.accent : palette.textSecondary)
                .padding(.horizontal, 8)
                .frame(height: 22)
                .contentShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
                .background(
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .fill(isActive ? palette.accentSoft : .clear)
                )
        }
        .buttonStyle(.termFlowFlat)
    }

    private func hostSnippetBindingRow(_ snippet: Snippet) -> some View {
        let scope = effectiveScope(for: snippet)
        let isEnabled = scope.isApplicable(to: .host(id: draftHostId, groupId: groupId))
        let kind = scope.hostBindingKind(hostId: draftHostId, groupId: groupId)

        return Button {
            snippetOverrides[snippet.id] = !isEnabled
        } label: {
            HStack(spacing: 8) {
                ScopeTriStateCheckbox(
                    state: isEnabled ? .all : .none,
                    palette: palette
                )

                VStack(alignment: .leading, spacing: 1.5) {
                    Text(snippet.label)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(isEnabled ? palette.textPrimary : palette.textSecondary)
                        .lineLimit(1)
                    Text(snippet.command)
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(palette.textTertiary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }

                Spacer(minLength: 6)

                switch kind {
                case .dedicated:
                    TermFlowBadge("本机专属", tint: palette.accent)
                case .inheritedFromGroup:
                    TermFlowBadge("分组继承", tint: palette.connectedAccent)
                case .global:
                    TermFlowBadge("全局", tint: palette.textSecondary)
                case .excluded:
                    TermFlowBadge("已排除", tint: palette.warning)
                case .notApplicable:
                    EmptyView()
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        }
        .buttonStyle(ScopeRowHoverButtonStyle(palette: palette))
    }

    private func loadExisting() {
        guard let host = existingHost else {
            draftHostId = UUID()
            return
        }
        draftHostId = host.id
        label = host.label
        hostname = host.hostname
        portText = "\(host.port)"
        username = host.username
        authMethod = host.authMethod
        keyId = host.keyId
        switch Self.loadExistingPassword(for: host, secrets: workspace.vault.secrets) {
        case .loaded(let stored):
            loadedStoredPassword = stored
            passwordInput = stored
            passwordLoadFailed = false
        case .unavailable:
            loadedStoredPassword = nil
            passwordInput = ""
            passwordLoadFailed = true
        case .none:
            loadedStoredPassword = nil
            passwordInput = ""
            passwordLoadFailed = false
        }
        groupId = host.groupId
        jumpHostId = host.jumpHostId
        tagsText = host.tags.joined(separator: ", ")
        startupSnippet = host.startupSnippet ?? ""
        themeId = host.themeId ?? ""
        keepAliveText = "\(host.keepAliveSeconds)"
        compression = host.compression
        isFavorite = host.isFavorite
        notes = host.notes
    }

    public static func buildSavedHost(
        existingHost: TermFlowCore.Host?,
        label: String,
        hostname: String,
        portText: String,
        username: String,
        authMethod: AuthMethod,
        keyId: UUID?,
        passwordInput: String,
        originalLoadedPassword: String? = nil,
        groupId: UUID?,
        jumpHostId: UUID?,
        tagsText: String,
        startupSnippet: String,
        themeId: String,
        keepAliveText: String,
        compression: Bool,
        isFavorite: Bool,
        notes: String,
        secrets: any SecretStore,
        hostIdOverride: UUID? = nil
    ) throws -> TermFlowCore.Host {
        let cleanedHost = hostname.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanedHost.isEmpty else {
            throw HostEditorError.emptyHostname
        }
        let cleanedLabel = label.trimmingCharacters(in: .whitespacesAndNewlines)
        let hostId = existingHost?.id ?? hostIdOverride ?? UUID()

        var secretId = existingHost?.passwordSecretId
        if authMethod == .password {
            if passwordInput.isEmpty {
                if secretId == nil {
                    throw HostEditorError.missingPassword
                }
            } else if let existingSecretId = secretId,
                      !existingSecretId.isEmpty,
                      let originalLoadedPassword,
                      passwordInput == originalLoadedPassword {
                secretId = existingSecretId
            } else {
                let key = secretId ?? "host-password-\(hostId.uuidString)"
                do {
                    try secrets.saveSecret(passwordInput, forKey: key)
                } catch {
                    throw HostEditorError.secretSaveFailed(error.localizedDescription)
                }
                secretId = key
            }
        }

        let tags = tagsText
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        return TermFlowCore.Host(
            id: hostId,
            label: cleanedLabel.isEmpty ? cleanedHost : cleanedLabel,
            hostname: cleanedHost,
            port: Int(portText) ?? 22,
            username: username.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? NSUserName() : username.trimmingCharacters(in: .whitespacesAndNewlines),
            authMethod: authMethod,
            keyId: authMethod == .privateKey ? keyId : nil,
            passwordSecretId: authMethod == .password ? secretId : nil,
            groupId: groupId,
            jumpHostId: jumpHostId,
            tags: tags,
            startupSnippet: startupSnippet.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : startupSnippet,
            themeId: themeId.isEmpty ? nil : themeId,
            keepAliveSeconds: max(0, Int(keepAliveText) ?? 30),
            compression: compression,
            isFavorite: isFavorite,
            sortOrder: existingHost?.sortOrder,
            lastConnectedAt: existingHost?.lastConnectedAt,
            notes: notes,
            createdAt: existingHost?.createdAt ?? Date(),
            updatedAt: Date()
        )
    }

    private func saveHost() {
        errorMessage = nil
        do {
            let host = try Self.buildSavedHost(
                existingHost: existingHost,
                label: label,
                hostname: hostname,
                portText: portText,
                username: username,
                authMethod: authMethod,
                keyId: keyId,
                passwordInput: passwordInput,
                originalLoadedPassword: loadedStoredPassword,
                groupId: groupId,
                jumpHostId: jumpHostId,
                tagsText: tagsText,
                startupSnippet: startupSnippet,
                themeId: themeId,
                keepAliveText: keepAliveText,
                compression: compression,
                isFavorite: isFavorite,
                notes: notes,
                secrets: workspace.vault.secrets,
                hostIdOverride: draftHostId
            )
            workspace.vault.upsertHost(host)
            if !snippetOverrides.isEmpty {
                workspace.vault.updateSnippetsHostBinding(
                    hostId: host.id,
                    groupId: host.groupId,
                    snippetEnabledStates: snippetOverrides
                )
            }
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}
