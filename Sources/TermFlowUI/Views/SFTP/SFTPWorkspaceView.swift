import SwiftUI
import AppKit
import UniformTypeIdentifiers
import TermFlowCore

public struct SFTPWorkspaceView: View {
    @ObservedObject public var workspace: AppWorkspaceViewModel
    @ObservedObject public var controller: SFTPController
    public let palette: AppChromePalette

    @State private var isLocalDropTargeted: Bool = false
    @State private var isRemotePaneDropTargeted: Bool = false
    @State private var isRemoteParentDropTargeted: Bool = false

    private nonisolated static let remoteDragPrefix = "termflow-sftp-remote:"

    public init(workspace: AppWorkspaceViewModel, palette: AppChromePalette) {
        self.workspace = workspace
        self.controller = workspace.sftpController
        self.palette = palette
    }

    private var hostSelectionBinding: Binding<UUID?> {
        Binding(
            get: { controller.selectedHostId },
            set: { newId in
                controller.selectHost(newId)
            }
        )
    }

    public var body: some View {
        VStack(spacing: 0) {
            sftpHeaderBar
            Rectangle().fill(palette.border).frame(height: 1)

            if let errorText = controller.errorText {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(palette.danger)
                    Text(errorText)
                        .font(.system(size: 12))
                        .foregroundStyle(palette.danger)
                        .lineLimit(2)
                    Spacer()
                    if controller.hostKeyMismatch != nil {
                        TermFlowPrimaryButton(
                            "更新指纹并重连",
                            icon: "checkmark.shield",
                            tint: palette.accent,
                            hoverTint: palette.accentHover,
                            palette: palette
                        ) {
                            controller.hostKeyMismatchErrorText = nil
                            controller.isHostKeyMismatchPromptPresented = true
                        }
                    }
                    TermFlowIconButton(
                        icon: "xmark",
                        size: 22,
                        iconSize: 10,
                        cornerRadius: 6,
                        foreground: palette.textSecondary,
                        palette: palette,
                        help: "关闭提示"
                    ) {
                        controller.errorText = nil
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
                .background(palette.danger.opacity(0.10))
                Rectangle().fill(palette.border).frame(height: 1)
            }

            HSplitView {
                localPane
                    .frame(minWidth: 320, maxWidth: .infinity, maxHeight: .infinity)
                    .overlay(alignment: .trailing) {
                        Rectangle()
                            .fill(palette.border)
                            .frame(width: 1)
                    }
                remotePane
                    .frame(minWidth: 320, maxWidth: .infinity, maxHeight: .infinity)
            }

            if let progress = controller.transferProgress {
                Rectangle().fill(palette.border).frame(height: 1)
                transferProgressBar(progress)
            }
        }
        .background(palette.canvasBg)
        .onAppear {
            controller.ensureInitialLoad(defaultHostId: workspace.vault.hosts.first?.id)
        }
        .onChange(of: workspace.selectedSFTPHostId) { _, newId in
            if newId != controller.selectedHostId {
                controller.selectHost(newId)
            }
        }
        .sheet(isPresented: $controller.isNewFolderSheetPresented) {
            newFolderSheet
                .interactiveDismissDisabled(controller.isModalSubmitting)
                .dismissSheetOnOutsideClick(isDisabled: controller.isModalSubmitting)
        }
        .sheet(item: $controller.renameTarget) { entry in
            renameSheet(entry)
                .interactiveDismissDisabled(controller.isModalSubmitting)
                .dismissSheetOnOutsideClick(isDisabled: controller.isModalSubmitting)
        }
        .sheet(item: $controller.moveTarget) { entry in
            moveSheet(entry)
                .interactiveDismissDisabled(controller.isModalSubmitting)
                .dismissSheetOnOutsideClick(isDisabled: controller.isModalSubmitting)
        }
        .sheet(item: $controller.chmodTarget) { entry in
            chmodSheet(entry)
                .interactiveDismissDisabled(controller.isModalSubmitting)
                .dismissSheetOnOutsideClick(isDisabled: controller.isModalSubmitting)
        }
        .sheet(item: $controller.editorTarget, onDismiss: {
            controller.closeEditor()
        }) { entry in
            textEditorSheet(entry)
                .interactiveDismissDisabled(controller.isSavingEditor)
                .dismissSheetOnOutsideClick(isDisabled: controller.isSavingEditor)
        }
        .sheet(
            isPresented: Binding(
                get: {
                    controller.isHostKeyMismatchPromptPresented
                        && controller.hostKeyMismatch != nil
                },
                set: { presented in
                    if !presented {
                        controller.isHostKeyMismatchPromptPresented = false
                        controller.hostKeyMismatchErrorText = nil
                    }
                }
            )
        ) {
            if let mismatch = controller.hostKeyMismatch {
                SSHHostKeyMismatchSheet(
                    mismatch: mismatch,
                    errorText: controller.hostKeyMismatchErrorText,
                    palette: palette,
                    onCancel: {
                        controller.isHostKeyMismatchPromptPresented = false
                        controller.hostKeyMismatchErrorText = nil
                    },
                    onConfirmReplace: {
                        _ = controller.resolveHostKeyMismatchAndRetry()
                    }
                )
                .dismissSheetOnOutsideClick()
            }
        }
        .alert(
            controller.deleteConfirmTarget?.isDirectory == true ? "确认递归删除远程文件夹？" : "确认删除远程文件？",
            isPresented: Binding(
                get: { controller.deleteConfirmTarget != nil },
                set: { if !$0 { controller.deleteConfirmTarget = nil } }
            ),
            presenting: controller.deleteConfirmTarget
        ) { entry in
            Button("取消", role: .cancel) {
                controller.deleteConfirmTarget = nil
            }
            Button(entry.isDirectory ? "递归删除" : "删除", role: .destructive) {
                controller.confirmDeleteRemote()
            }
        } message: { entry in
            if entry.isDirectory {
                Text("将递归删除远程文件夹「\(entry.name)」及其包含的全部子文件与目录，此操作不可撤销。")
            } else {
                Text("将永久删除远程文件「\(entry.name)」，此操作不可撤销。")
            }
        }
    }

    // MARK: - Top Control Bar

    private var sftpHeaderBar: some View {
        HStack(spacing: 10) {
            sftpHostMenu
                .frame(minWidth: 280, idealWidth: 340, maxWidth: 420)
                .disabled(controller.isHostSwitchLocked)
                .opacity(controller.isHostSwitchLocked ? 0.55 : 1)
                .help(controller.isHostSwitchLocked ? "传输或保存进行中，暂不可切换主机" : "选择远程主机")

            if controller.isRemoteConnected {
                TermFlowSecondaryButton(
                    "刷新",
                    icon: "arrow.clockwise",
                    palette: palette,
                    isDisabled: controller.selectedHost == nil || controller.isRemoteLoading || controller.isWriteLocked
                ) {
                    controller.connectAndLoadRemote(path: controller.remotePath)
                }
            } else {
                TermFlowPrimaryButton(
                    "连接",
                    icon: "bolt.fill",
                    tint: palette.accent,
                    hoverTint: palette.accentHover,
                    palette: palette,
                    isDisabled: controller.selectedHost == nil || controller.isRemoteLoading || controller.isWriteLocked
                ) {
                    controller.connectAndLoadRemote(path: ".")
                }
            }

            if let statusText = controller.statusText {
                HStack(spacing: 5) {
                    Circle()
                        .fill(controller.isRemoteConnected ? palette.connectedAccent : palette.textTertiary)
                        .frame(width: 6, height: 6)
                    Text(statusText)
                        .font(.system(size: 11.5))
                        .foregroundStyle(palette.textSecondary)
                        .lineLimit(1)
                }
                .padding(.leading, 2)
            }

            Spacer(minLength: 8)

            TermFlowSecondaryButton(
                "上传",
                icon: "arrow.right",
                palette: palette,
                isDisabled: controller.selectedLocalId == nil || !controller.isRemoteConnected || controller.isWriteLocked
            ) {
                controller.uploadSelectedLocal()
            }

            TermFlowSecondaryButton(
                "下载",
                icon: "arrow.left",
                palette: palette,
                isDisabled: controller.selectedRemoteId == nil || !controller.isRemoteConnected || controller.isWriteLocked
            ) {
                controller.downloadSelectedRemote()
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(palette.chromeBar)
    }

    private var sftpHostMenu: some View {
        let labelText = controller.selectedHost.map { TermFlowFormatting.hostPickerLabel($0) } ?? "选择远程主机"
        return ZStack {
            HStack(spacing: 8) {
                if let host = controller.selectedHost {
                    TermiusHostBadgeView(host: host, size: 18, cornerRadius: 5)
                } else {
                    Image(systemName: "server.rack")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(palette.textTertiary)
                }
                Text(verbatim: labelText)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(controller.selectedHost == nil ? palette.textTertiary : palette.textPrimary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 4)
                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundStyle(palette.textSecondary)
            }
            .padding(.horizontal, 10)
            .frame(maxWidth: .infinity)
            .frame(height: 28)
            .background(palette.surfaceBg, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .strokeBorder(palette.border, lineWidth: 1)
            )
            .allowsHitTesting(false)

            Menu {
                ForEach(workspace.vault.hosts) { host in
                    Button {
                        controller.selectHost(host.id)
                    } label: {
                        if controller.selectedHostId == host.id {
                            Label(TermFlowFormatting.hostPickerLabel(host), systemImage: "checkmark")
                        } else {
                            Text(verbatim: TermFlowFormatting.hostPickerLabel(host))
                        }
                    }
                }
            } label: {
                Color.clear
                    .frame(maxWidth: .infinity)
                    .frame(height: 28)
                    .contentShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .opacity(0.015)
        }
        .frame(height: 28)
    }

    // MARK: - Bottom Transfer Progress Bar

    private func transferProgressBar(_ progress: SFTPTransferProgress) -> some View {
        let clamped = min(max(progress.fractionCompleted, 0), 1)
        return HStack(spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(palette.connectedSoft)
                    .frame(width: 26, height: 26)
                Image(systemName: "arrow.up.arrow.down")
                    .font(.system(size: 11.5, weight: .bold))
                    .foregroundStyle(palette.connectedAccentBright)
            }

            Text(progress.fileName)
                .font(.system(size: 12, weight: .medium, design: .monospaced))
                .foregroundStyle(palette.textPrimary)
                .lineLimit(1)
                .truncationMode(.middle)

            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(palette.inputBg)
                    Capsule()
                        .fill(palette.connectedAccent)
                        .frame(width: max(6, geo.size.width * clamped))
                }
            }
            .frame(width: 200, height: 6)

            Text("\(Int(clamped * 100))%")
                .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                .foregroundStyle(palette.connectedAccentBright)
                .frame(width: 38, alignment: .trailing)

            if controller.pendingTransferCount > 0 {
                TermFlowBadge("队列剩余 \(controller.pendingTransferCount) 项", tint: palette.textSecondary)
            }

            Spacer(minLength: 0)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .background(palette.surfaceBg, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(palette.chromeBar)
    }

    // MARK: - Local Pane (Left)

    private var localPane: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                HStack(spacing: 5) {
                    Image(systemName: "laptopcomputer")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(palette.textSecondary)
                    Text("本地")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(palette.textSecondary)
                }

                Rectangle()
                    .fill(palette.borderStrong.opacity(0.6))
                    .frame(width: 1, height: 13)

                TermFlowIconButton(
                    icon: "chevron.up",
                    size: 26,
                    iconSize: 11,
                    cornerRadius: 7,
                    palette: palette,
                    help: "返回上一级目录"
                ) {
                    let parent = controller.localPath.deletingLastPathComponent()
                    controller.navigateLocal(to: parent)
                }

                ScrollView(.horizontal, showsIndicators: false) {
                    Text(controller.localPath.path)
                        .font(.system(size: 11.5, design: .monospaced))
                        .foregroundStyle(palette.textPrimary)
                        .lineLimit(1)
                }

                Spacer(minLength: 6)

                TermFlowIconButton(
                    icon: "folder.badge.plus",
                    size: 26,
                    iconSize: 12,
                    cornerRadius: 7,
                    palette: palette,
                    help: "新建本地文件夹"
                ) {
                    controller.presentNewFolder(isRemote: false)
                }
                .disabled(controller.isWriteLocked)
                .opacity(controller.isWriteLocked ? 0.4 : 1)

                TermFlowIconButton(
                    icon: "arrow.clockwise",
                    size: 26,
                    iconSize: 11.5,
                    cornerRadius: 7,
                    palette: palette,
                    help: "刷新本地目录"
                ) {
                    controller.loadLocalDirectory()
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(palette.chromeBar)

            Rectangle().fill(palette.border).frame(height: 1)

            ScrollView {
                LazyVStack(spacing: 3) {
                    ForEach(controller.localEntries) { item in
                        SFTPLocalEntryRow(
                            item: item,
                            isSelected: controller.selectedLocalId == item.id,
                            canUpload: controller.isRemoteConnected && !controller.isWriteLocked,
                            palette: palette,
                            onSingleClick: {
                                controller.selectedLocalId = item.id
                            },
                            onDoubleClick: {
                                if item.isDirectory {
                                    controller.navigateLocal(to: item.url)
                                } else if controller.isRemoteConnected && !controller.isWriteLocked {
                                    controller.selectedLocalId = item.id
                                    controller.uploadSelectedLocal()
                                }
                            },
                            onOpenFolder: {
                                controller.navigateLocal(to: item.url)
                            },
                            onUpload: {
                                controller.uploadLocalItem(item)
                            }
                        )
                    }
                }
                .padding(10)
            }
        }
        .background(palette.canvasBg)
        .overlay(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .strokeBorder(palette.accent.opacity(isLocalDropTargeted ? 0.75 : 0), lineWidth: 2)
                .padding(4)
                .allowsHitTesting(false)
        )
        .onDrop(of: [.text], isTargeted: $isLocalDropTargeted) { providers in
            guard controller.isRemoteConnected, !controller.isWriteLocked else { return false }
            let ctrl = controller
            var accepted = false
            for provider in providers where provider.canLoadObject(ofClass: NSString.self) {
                accepted = true
                _ = provider.loadObject(ofClass: NSString.self) { raw, _ in
                    guard let payload = raw as? String,
                          payload.hasPrefix(Self.remoteDragPrefix) else { return }
                    let remotePath = String(payload.dropFirst(Self.remoteDragPrefix.count))
                    Task { @MainActor in
                        if let entry = ctrl.remoteEntry(withFullPath: remotePath) {
                            ctrl.enqueueDownload(entry)
                        }
                    }
                }
            }
            return accepted
        }
    }

    // MARK: - Remote Pane (Right)

    private var remotePane: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                HStack(spacing: 5) {
                    Image(systemName: "server.rack")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(controller.isRemoteConnected ? palette.connectedAccent : palette.textTertiary)
                    Text("远程")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(controller.isRemoteConnected ? palette.textPrimary : palette.textSecondary)
                }

                Rectangle()
                    .fill(palette.borderStrong.opacity(0.6))
                    .frame(width: 1, height: 13)

                TermFlowIconButton(
                    icon: "chevron.up",
                    size: 26,
                    iconSize: 11,
                    cornerRadius: 7,
                    palette: palette,
                    help: "返回上一级目录（支持拖入文件/文件夹移至上一级）"
                ) {
                    let parent = SFTPController.parentRemotePath(of: controller.remotePath)
                    controller.connectAndLoadRemote(path: parent)
                }
                .disabled(!controller.isRemoteConnected || controller.isWriteLocked)
                .opacity(!controller.isRemoteConnected || controller.isWriteLocked ? 0.4 : 1)
                .overlay(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .strokeBorder(palette.accent.opacity(isRemoteParentDropTargeted ? 0.9 : 0), lineWidth: 1.5)
                        .allowsHitTesting(false)
                )
                .onDrop(of: [.text], isTargeted: $isRemoteParentDropTargeted) { providers in
                    guard controller.isRemoteConnected, !controller.isWriteLocked else { return false }
                    let targetParent = controller.remotePath == "."
                        ? ".."
                        : SFTPController.parentRemotePath(of: controller.remotePath)
                    let ctrl = controller
                    var accepted = false
                    for provider in providers where provider.canLoadObject(ofClass: NSString.self) {
                        accepted = true
                        _ = provider.loadObject(ofClass: NSString.self) { raw, _ in
                            guard let payload = raw as? String,
                                  payload.hasPrefix(Self.remoteDragPrefix) else { return }
                            let sourcePath = String(payload.dropFirst(Self.remoteDragPrefix.count))
                            Task { @MainActor in
                                if let entry = ctrl.remoteEntry(withFullPath: sourcePath) {
                                    ctrl.moveRemoteEntry(entry, toDirectory: targetParent)
                                }
                            }
                        }
                    }
                    return accepted
                }

                ScrollView(.horizontal, showsIndicators: false) {
                    Text(controller.remotePath)
                        .font(.system(size: 11.5, design: .monospaced))
                        .foregroundStyle(palette.textPrimary)
                        .lineLimit(1)
                }

                Spacer(minLength: 6)

                TermFlowIconButton(
                    icon: "folder.badge.plus",
                    size: 26,
                    iconSize: 12,
                    cornerRadius: 7,
                    palette: palette,
                    help: "新建远程文件夹"
                ) {
                    controller.presentNewFolder(isRemote: true)
                }
                .disabled(!controller.isRemoteConnected || controller.isWriteLocked)
                .opacity(!controller.isRemoteConnected || controller.isWriteLocked ? 0.4 : 1)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(palette.chromeBar)

            Rectangle().fill(palette.border).frame(height: 1)

            if !controller.isRemoteConnected && controller.remoteEntries.isEmpty {
                VStack(spacing: 14) {
                    Spacer()
                    ZStack {
                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .fill(palette.surfaceBg)
                            .frame(width: 56, height: 56)
                        Image(systemName: "externaldrive.connected.to.line.below")
                            .font(.system(size: 24, weight: .medium))
                            .foregroundStyle(palette.textSecondary)
                    }
                    VStack(spacing: 4) {
                        Text(controller.selectedHost.map { "准备连接至 \($0.label)" } ?? "请在上方选择远程主机")
                            .font(.system(size: 14.5, weight: .semibold))
                            .foregroundStyle(palette.textPrimary)
                        Text("连接后支持拖拽上传下载文件与文件夹、拖拽或右键移动及管理权限")
                            .font(.system(size: 12))
                            .foregroundStyle(palette.textSecondary)
                    }
                    if controller.selectedHost != nil {
                        TermFlowPrimaryButton(
                            "立即连接",
                            icon: "bolt.fill",
                            tint: palette.accent,
                            hoverTint: palette.accentHover,
                            palette: palette,
                            isDisabled: controller.isRemoteLoading || controller.isWriteLocked
                        ) {
                            controller.connectAndLoadRemote(path: ".")
                        }
                        .padding(.top, 2)
                    }
                    Spacer()
                }
                .frame(maxWidth: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 3) {
                        ForEach(controller.remoteEntries) { item in
                            SFTPRemoteEntryRow(
                                item: item,
                                isSelected: controller.selectedRemoteId == item.id,
                                isWriteLocked: controller.isWriteLocked,
                                palette: palette,
                                remoteDragPrefix: Self.remoteDragPrefix,
                                onSingleClick: {
                                    controller.selectedRemoteId = item.id
                                },
                                onDoubleClick: {
                                    if item.entry.isDirectory {
                                        if !controller.isWriteLocked {
                                            controller.connectAndLoadRemote(path: item.entry.fullPath)
                                        }
                                    } else {
                                        controller.openQuickEditor(item.entry)
                                    }
                                },
                                onEdit: { controller.openQuickEditor(item.entry) },
                                onDownload: {
                                    controller.selectedRemoteId = item.id
                                    controller.downloadSelectedRemote()
                                },
                                onOpenFolder: { controller.connectAndLoadRemote(path: item.entry.fullPath) },
                                onMove: { controller.presentMove(for: item.entry) },
                                onDropRemoteMove: { sourcePath in
                                    if let sourceEntry = controller.remoteEntry(withFullPath: sourcePath) {
                                        controller.moveRemoteEntry(sourceEntry, toDirectory: item.entry.fullPath)
                                    }
                                },
                                onDropLocalUpload: { localURL in
                                    guard let dropIdentity = controller.activeListingIdentity else { return }
                                    controller.enqueueUploads([localURL], expectedIdentity: dropIdentity, targetRemoteDir: item.entry.fullPath)
                                },
                                onRename: { controller.presentRename(for: item.entry) },
                                onChmod: { controller.presentChmod(for: item.entry) },
                                onDelete: { controller.deleteConfirmTarget = item.entry }
                            )
                        }
                    }
                    .padding(10)
                }
            }
        }
        .background(palette.canvasBg)
        .overlay(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .strokeBorder(palette.accent.opacity(isRemotePaneDropTargeted ? 0.75 : 0), lineWidth: 2)
                .padding(4)
                .allowsHitTesting(false)
        )
        .onDrop(of: [.fileURL], isTargeted: $isRemotePaneDropTargeted) { providers in
            guard controller.isRemoteConnected,
                  !controller.isWriteLocked,
                  let dropIdentity = controller.activeListingIdentity else { return false }
            let dropDir = controller.remotePath
            let ctrl = controller
            for provider in providers {
                _ = provider.loadObject(ofClass: URL.self) { url, _ in
                    guard let url else { return }
                    Task { @MainActor in
                        ctrl.enqueueUploads([url], expectedIdentity: dropIdentity, targetRemoteDir: dropDir)
                    }
                }
            }
            return true
        }
    }

    // MARK: - Dark Navy Sheets

    private var newFolderSheet: some View {
        let isSubmitDisabled = controller.isModalSubmitting
            || controller.newFolderName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty

        return VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(controller.newFolderTargetIsRemote ? "新建远程文件夹" : "新建本地文件夹")
                    .font(.system(size: 15, weight: .bold))
                    .foregroundStyle(palette.textPrimary)
                Spacer()
                TermFlowIconButton(icon: "xmark", size: 26, iconSize: 11, palette: palette) {
                    controller.isNewFolderSheetPresented = false
                    controller.modalErrorText = nil
                }
                .disabled(controller.isModalSubmitting)
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 14)
            .background(palette.chromeBar)

            Rectangle().fill(palette.border).frame(height: 1)

            VStack(alignment: .leading, spacing: 12) {
                TermFlowSectionCard(palette: palette) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("文件夹名称")
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(palette.textSecondary)
                        TermFlowTextField(
                            "输入文件夹名称",
                            text: $controller.newFolderName,
                            palette: palette,
                            isMonospaced: true,
                            onSubmit: {
                                if !isSubmitDisabled {
                                    controller.submitNewFolder()
                                }
                            }
                        )
                        .disabled(controller.isModalSubmitting)
                    }
                }

                if let modalError = controller.modalErrorText {
                    Text(modalError)
                        .font(.system(size: 12))
                        .foregroundStyle(palette.danger)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(18)

            Rectangle().fill(palette.border).frame(height: 1)

            HStack(spacing: 10) {
                Spacer()
                TermFlowSecondaryButton(
                    "取消",
                    palette: palette,
                    isDisabled: controller.isModalSubmitting
                ) {
                    controller.isNewFolderSheetPresented = false
                    controller.modalErrorText = nil
                }
                TermFlowPrimaryButton(
                    controller.isModalSubmitting ? "创建中…" : "创建",
                    palette: palette,
                    isDisabled: isSubmitDisabled
                ) {
                    controller.submitNewFolder()
                }
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 12)
            .background(palette.chromeBar)
        }
        .frame(width: 380)
        .background(palette.canvasBg)
        .tint(palette.accent)
        .preferredColorScheme(palette.isDark ? .dark : .light)
    }

    private func renameSheet(_ entry: SFTPEntry) -> some View {
        let isSubmitDisabled = controller.isModalSubmitting
            || controller.renameNewName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty

        return VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("重命名 \(entry.name)")
                    .font(.system(size: 15, weight: .bold))
                    .foregroundStyle(palette.textPrimary)
                    .lineLimit(1)
                Spacer()
                TermFlowIconButton(icon: "xmark", size: 26, iconSize: 11, palette: palette) {
                    controller.renameTarget = nil
                    controller.modalErrorText = nil
                }
                .disabled(controller.isModalSubmitting)
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 14)
            .background(palette.chromeBar)

            Rectangle().fill(palette.border).frame(height: 1)

            VStack(alignment: .leading, spacing: 12) {
                TermFlowSectionCard(palette: palette) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("新名称")
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(palette.textSecondary)
                        TermFlowTextField(
                            "输入新名称",
                            text: $controller.renameNewName,
                            palette: palette,
                            isMonospaced: true,
                            onSubmit: {
                                if !isSubmitDisabled {
                                    controller.submitRename()
                                }
                            }
                        )
                        .disabled(controller.isModalSubmitting)
                    }
                }

                if let modalError = controller.modalErrorText {
                    Text(modalError)
                        .font(.system(size: 12))
                        .foregroundStyle(palette.danger)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(18)

            Rectangle().fill(palette.border).frame(height: 1)

            HStack(spacing: 10) {
                Spacer()
                TermFlowSecondaryButton(
                    "取消",
                    palette: palette,
                    isDisabled: controller.isModalSubmitting
                ) {
                    controller.renameTarget = nil
                    controller.modalErrorText = nil
                }
                TermFlowPrimaryButton(
                    controller.isModalSubmitting ? "重命名中…" : "重命名",
                    palette: palette,
                    isDisabled: isSubmitDisabled
                ) {
                    controller.submitRename()
                }
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 12)
            .background(palette.chromeBar)
        }
        .frame(width: 400)
        .background(palette.canvasBg)
        .tint(palette.accent)
        .preferredColorScheme(palette.isDark ? .dark : .light)
    }

    private func moveSheet(_ entry: SFTPEntry) -> some View {
        let isSubmitDisabled = controller.isModalSubmitting
            || controller.moveDestinationDirectory.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let siblingFolders = controller.remoteEntries
            .map(\.entry)
            .filter { $0.isDirectory && $0.fullPath != entry.fullPath }
            .prefix(8)
        let parentTarget = controller.remotePath == "."
            ? ".."
            : SFTPController.parentRemotePath(of: controller.remotePath)

        return VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("移动 \(entry.name)")
                    .font(.system(size: 15, weight: .bold))
                    .foregroundStyle(palette.textPrimary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer()
                TermFlowIconButton(icon: "xmark", size: 26, iconSize: 11, palette: palette) {
                    controller.moveTarget = nil
                    controller.modalErrorText = nil
                }
                .disabled(controller.isModalSubmitting)
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 14)
            .background(palette.chromeBar)

            Rectangle().fill(palette.border).frame(height: 1)

            VStack(alignment: .leading, spacing: 12) {
                TermFlowSectionCard(palette: palette) {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("目标目录路径（支持绝对或相对路径）")
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(palette.textSecondary)
                        TermFlowTextField(
                            "例如 /var/www 或 ../archive",
                            text: $controller.moveDestinationDirectory,
                            palette: palette,
                            isMonospaced: true,
                            onSubmit: {
                                if !isSubmitDisabled {
                                    controller.submitMove()
                                }
                            }
                        )
                        .disabled(controller.isModalSubmitting)

                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 6) {
                                if parentTarget != controller.remotePath {
                                    TermFlowPillButton(
                                        title: "上一级 (\(parentTarget))",
                                        icon: "arrow.up.to.line",
                                        isActive: controller.moveDestinationDirectory == parentTarget,
                                        palette: palette
                                    ) {
                                        controller.moveDestinationDirectory = parentTarget
                                        controller.modalErrorText = nil
                                    }
                                    .disabled(controller.isModalSubmitting)
                                }
                                ForEach(Array(siblingFolders), id: \.id) { folder in
                                    TermFlowPillButton(
                                        title: folder.name,
                                        icon: "folder",
                                        isActive: controller.moveDestinationDirectory == folder.fullPath,
                                        palette: palette
                                    ) {
                                        controller.moveDestinationDirectory = folder.fullPath
                                        controller.modalErrorText = nil
                                    }
                                    .disabled(controller.isModalSubmitting)
                                }
                            }
                            .padding(.vertical, 2)
                        }
                    }
                }

                if let modalError = controller.modalErrorText {
                    Text(modalError)
                        .font(.system(size: 12))
                        .foregroundStyle(palette.danger)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(18)

            Rectangle().fill(palette.border).frame(height: 1)

            HStack(spacing: 10) {
                Spacer()
                TermFlowSecondaryButton(
                    "取消",
                    palette: palette,
                    isDisabled: controller.isModalSubmitting
                ) {
                    controller.moveTarget = nil
                    controller.modalErrorText = nil
                }
                TermFlowPrimaryButton(
                    controller.isModalSubmitting ? "移动中…" : "移动",
                    palette: palette,
                    isDisabled: isSubmitDisabled
                ) {
                    controller.submitMove()
                }
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 12)
            .background(palette.chromeBar)
        }
        .frame(width: 440)
        .background(palette.canvasBg)
        .tint(palette.accent)
        .preferredColorScheme(palette.isDark ? .dark : .light)
    }

    private func chmodSheet(_ entry: SFTPEntry) -> some View {
        let isSubmitDisabled = controller.isModalSubmitting
            || controller.chmodOctal.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty

        return VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("修改权限 — \(entry.name)")
                    .font(.system(size: 15, weight: .bold))
                    .foregroundStyle(palette.textPrimary)
                    .lineLimit(1)
                Spacer()
                TermFlowIconButton(icon: "xmark", size: 26, iconSize: 11, palette: palette) {
                    controller.chmodTarget = nil
                    controller.modalErrorText = nil
                }
                .disabled(controller.isModalSubmitting)
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 14)
            .background(palette.chromeBar)

            Rectangle().fill(palette.border).frame(height: 1)

            VStack(alignment: .leading, spacing: 12) {
                TermFlowSectionCard(palette: palette) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("八进制权限（如 644 或 755）")
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(palette.textSecondary)
                        TermFlowTextField(
                            "如 644 / 755",
                            text: $controller.chmodOctal,
                            palette: palette,
                            isMonospaced: true,
                            onSubmit: {
                                if !isSubmitDisabled {
                                    controller.submitChmod()
                                }
                            }
                        )
                        .disabled(controller.isModalSubmitting)
                    }
                }

                if let modalError = controller.modalErrorText {
                    Text(modalError)
                        .font(.system(size: 12))
                        .foregroundStyle(palette.danger)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(18)

            Rectangle().fill(palette.border).frame(height: 1)

            HStack(spacing: 10) {
                Spacer()
                TermFlowSecondaryButton(
                    "取消",
                    palette: palette,
                    isDisabled: controller.isModalSubmitting
                ) {
                    controller.chmodTarget = nil
                    controller.modalErrorText = nil
                }
                TermFlowPrimaryButton(
                    controller.isModalSubmitting ? "应用中…" : "应用",
                    palette: palette,
                    isDisabled: isSubmitDisabled
                ) {
                    controller.submitChmod()
                }
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 12)
            .background(palette.chromeBar)
        }
        .frame(width: 380)
        .background(palette.canvasBg)
        .tint(palette.accent)
        .preferredColorScheme(palette.isDark ? .dark : .light)
    }

    private func textEditorSheet(_ entry: SFTPEntry) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "doc.text.fill")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(palette.accent)
                Text("编辑：\(entry.fullPath)")
                    .font(.system(size: 13.5, weight: .semibold, design: .monospaced))
                    .foregroundStyle(palette.textPrimary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer()
                TermFlowIconButton(icon: "xmark", size: 26, iconSize: 11, palette: palette) {
                    controller.closeEditor()
                }
                .disabled(controller.isSavingEditor)
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 13)
            .background(palette.chromeBar)

            if let editorError = controller.editorErrorText {
                Rectangle().fill(palette.border).frame(height: 1)
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 12))
                        .foregroundStyle(palette.danger)
                    Text(editorError)
                        .font(.system(size: 12))
                        .foregroundStyle(palette.danger)
                        .lineLimit(2)
                    Spacer()
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
                .background(palette.danger.opacity(0.10))
            }

            Rectangle().fill(palette.border).frame(height: 1)

            TextEditor(text: $controller.editorContent)
                .font(.system(size: 12.5, design: .monospaced))
                .scrollContentBackground(.hidden)
                .foregroundStyle(palette.textPrimary)
                .padding(10)
                .background(palette.inputBg, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(palette.border, lineWidth: 1)
                )
                .focusEffectDisabled()
                .padding(14)
                .disabled(controller.isSavingEditor)

            Rectangle().fill(palette.border).frame(height: 1)

            HStack(spacing: 10) {
                Spacer()
                TermFlowSecondaryButton(
                    "关闭",
                    palette: palette,
                    isDisabled: controller.isSavingEditor
                ) {
                    controller.closeEditor()
                }
                TermFlowPrimaryButton(
                    controller.isSavingEditor ? "保存中…" : "保存到远程",
                    icon: "square.and.arrow.down.on.square",
                    tint: palette.connectedAccent,
                    hoverTint: palette.connectedAccentBright,
                    palette: palette,
                    isDisabled: controller.isSavingEditor
                ) {
                    controller.saveEditorContent()
                }
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 12)
            .background(palette.chromeBar)
        }
        .frame(width: 700, height: 520)
        .background(palette.canvasBg)
        .tint(palette.accent)
        .preferredColorScheme(palette.isDark ? .dark : .light)
    }
}

// MARK: - Lightweight Hoverable SFTP Entry Rows

private struct SFTPLocalEntryRow: View {
    let item: SFTPLocalFileItem
    let isSelected: Bool
    let canUpload: Bool
    let palette: AppChromePalette
    let onSingleClick: () -> Void
    let onDoubleClick: () -> Void
    let onOpenFolder: () -> Void
    let onUpload: () -> Void

    @State private var isHovered: Bool = false

    private var rowBackground: Color {
        if isSelected { return palette.accentSoft }
        if isHovered { return palette.surfaceHover.opacity(0.65) }
        return Color.clear
    }

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: item.isDirectory ? "folder.fill" : "doc.text")
                .font(.system(size: 13))
                .foregroundStyle(
                    item.isDirectory
                        ? palette.accent
                        : (isSelected ? (palette.isDark ? .white : palette.textPrimary) : palette.textSecondary)
                )
                .frame(width: 18)

            Text(item.name)
                .font(.system(size: 12.5, weight: isSelected ? .medium : .regular))
                .foregroundStyle(isSelected ? (palette.isDark ? .white : palette.textPrimary) : palette.textPrimary)
                .lineLimit(1)

            Spacer(minLength: 8)

            if !item.isDirectory {
                Text(item.formattedSize)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(isSelected ? palette.textPrimary.opacity(0.85) : palette.textTertiary)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(rowBackground)
        )
        .onHover { isHovered = $0 }
        .onInstantClick(single: onSingleClick, double: onDoubleClick)
        .onDrag {
            NSItemProvider(object: item.url as NSURL)
        }
        .contextMenu {
            if item.isDirectory {
                Button("打开文件夹", action: onOpenFolder)
                Button("上传文件夹到远程", action: onUpload)
                    .disabled(!canUpload)
            } else {
                Button("上传到远程", action: onUpload)
                    .disabled(!canUpload)
            }
        }
    }
}

private struct SFTPRemoteEntryRow: View {
    let item: SFTPRemoteFileItem
    let isSelected: Bool
    let isWriteLocked: Bool
    let palette: AppChromePalette
    let remoteDragPrefix: String
    let onSingleClick: () -> Void
    let onDoubleClick: () -> Void
    let onEdit: () -> Void
    let onDownload: () -> Void
    let onOpenFolder: () -> Void
    let onMove: () -> Void
    let onDropRemoteMove: (String) -> Void
    let onDropLocalUpload: (URL) -> Void
    let onRename: () -> Void
    let onChmod: () -> Void
    let onDelete: () -> Void

    @State private var isHovered: Bool = false
    @State private var isDropTargeted: Bool = false

    private var rowBackground: Color {
        if isDropTargeted { return palette.accent.opacity(palette.isDark ? 0.24 : 0.14) }
        if isSelected { return palette.accentSoft }
        if isHovered { return palette.surfaceHover.opacity(0.65) }
        return Color.clear
    }

    var body: some View {
        let entry = item.entry
        let baseRow = HStack(spacing: 10) {
            Image(systemName: entry.isDirectory ? "folder.fill" : "doc.text")
                .font(.system(size: 13))
                .foregroundStyle(
                    entry.isDirectory
                        ? palette.accent
                        : (isSelected ? (palette.isDark ? .white : palette.textPrimary) : palette.textSecondary)
                )
                .frame(width: 18)

            Text(entry.name)
                .font(.system(size: 12.5, weight: isSelected ? .medium : .regular))
                .foregroundStyle(isSelected ? (palette.isDark ? .white : palette.textPrimary) : palette.textPrimary)
                .lineLimit(1)

            Spacer(minLength: 8)

            if !entry.permissions.isEmpty {
                Text(entry.permissions)
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(isSelected ? palette.textPrimary.opacity(0.8) : palette.textTertiary)
            }

            if !entry.isDirectory {
                Text(item.formattedSize)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(isSelected ? palette.textPrimary.opacity(0.85) : palette.textTertiary)
                    .frame(width: 68, alignment: .trailing)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(rowBackground)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(palette.accent.opacity(isDropTargeted ? 0.85 : 0), lineWidth: 1.5)
                .allowsHitTesting(false)
        )
        .onHover { isHovered = $0 }
        .onInstantClick(single: onSingleClick, double: onDoubleClick)
        .onDrag {
            NSItemProvider(object: (remoteDragPrefix + entry.fullPath) as NSString)
        }
        .contextMenu {
            if !entry.isDirectory {
                Button("编辑", action: onEdit)
                    .disabled(isWriteLocked)
                Button("下载到本地", action: onDownload)
                    .disabled(isWriteLocked)
            } else {
                Button("打开文件夹", action: onOpenFolder)
                    .disabled(isWriteLocked)
                Button("下载文件夹到本地", action: onDownload)
                    .disabled(isWriteLocked)
            }
            Divider()
            Button("移动到…", action: onMove)
                .disabled(isWriteLocked)
            Button("重命名…", action: onRename)
                .disabled(isWriteLocked)
            Button("权限 (chmod)…", action: onChmod)
                .disabled(isWriteLocked)
            Divider()
            Button("删除…", role: .destructive, action: onDelete)
                .disabled(isWriteLocked)
        }

        if entry.isDirectory {
            baseRow.onDrop(of: [.text, .fileURL], isTargeted: $isDropTargeted) { providers in
                guard !isWriteLocked else { return false }
                var accepted = false
                for provider in providers {
                    if provider.canLoadObject(ofClass: URL.self) {
                        accepted = true
                        _ = provider.loadObject(ofClass: URL.self) { url, _ in
                            guard let url else { return }
                            Task { @MainActor in
                                onDropLocalUpload(url)
                            }
                        }
                    } else if provider.canLoadObject(ofClass: NSString.self) {
                        accepted = true
                        _ = provider.loadObject(ofClass: NSString.self) { raw, _ in
                            guard let payload = raw as? String,
                                  payload.hasPrefix(remoteDragPrefix) else { return }
                            let sourcePath = String(payload.dropFirst(remoteDragPrefix.count))
                            guard sourcePath != entry.fullPath else { return }
                            Task { @MainActor in
                                onDropRemoteMove(sourcePath)
                            }
                        }
                    }
                }
                return accepted
            }
        } else {
            baseRow
        }
    }
}
