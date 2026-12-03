import SwiftUI
import AppKit

// MARK: - Pure Batch Selection Reducer

public enum BatchSelectionReducer {
    /// Applies a single click or Shift-range click in multi-select mode.
    public static func applyClick(
        id: UUID,
        in visibleIds: [UUID],
        selectedIds: inout Set<UUID>,
        anchorId: inout UUID?,
        shiftPressed: Bool
    ) {
        if shiftPressed,
           let anchor = anchorId,
           let anchorIndex = visibleIds.firstIndex(of: anchor),
           let targetIndex = visibleIds.firstIndex(of: id) {
            let lower = min(anchorIndex, targetIndex)
            let upper = max(anchorIndex, targetIndex)
            for idx in lower...upper {
                selectedIds.insert(visibleIds[idx])
            }
            return
        }

        if shiftPressed {
            selectedIds.insert(id)
            anchorId = id
            return
        }

        if selectedIds.contains(id) {
            selectedIds.remove(id)
        } else {
            selectedIds.insert(id)
        }
        anchorId = id
    }

    public static func isAllSelected(visibleIds: [UUID], selectedIds: Set<UUID>) -> Bool {
        !visibleIds.isEmpty && visibleIds.allSatisfy { selectedIds.contains($0) }
    }

    public static func toggleSelectAll(
        visibleIds: [UUID],
        selectedIds: inout Set<UUID>,
        anchorId: inout UUID?
    ) {
        if isAllSelected(visibleIds: visibleIds, selectedIds: selectedIds) {
            selectedIds.removeAll()
            anchorId = nil
        } else {
            selectedIds = Set(visibleIds)
            anchorId = visibleIds.last
        }
    }

    public static func selectAll(
        visibleIds: [UUID],
        selectedIds: inout Set<UUID>,
        anchorId: inout UUID?
    ) {
        selectedIds = Set(visibleIds)
        anchorId = visibleIds.last
    }

    /// Drops any selected IDs that are no longer present in the currently visible list
    /// so filtered-out items can never be deleted or modified accidentally.
    public static func reconcile(
        visibleIds: [UUID],
        selectedIds: inout Set<UUID>,
        anchorId: inout UUID?
    ) {
        let visibleSet = Set(visibleIds)
        selectedIds.formIntersection(visibleSet)
        if let anchor = anchorId, !visibleSet.contains(anchor) {
            anchorId = nil
        }
    }
}

// MARK: - Selection Checkbox

public struct TermFlowSelectionCheckbox: View {
    public let isSelected: Bool
    public let isParentHovered: Bool
    public let size: CGFloat
    public let palette: AppChromePalette

    public init(
        isSelected: Bool,
        isParentHovered: Bool = false,
        size: CGFloat = 18,
        palette: AppChromePalette
    ) {
        self.isSelected = isSelected
        self.isParentHovered = isParentHovered
        self.size = size
        self.palette = palette
    }

    public var body: some View {
        Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
            .font(.system(size: size, weight: .medium))
            .foregroundStyle(
                isSelected
                    ? palette.accent
                    : (isParentHovered ? palette.textSecondary : palette.textTertiary)
            )
            .frame(width: size + 2, height: size + 2)
    }
}

// MARK: - Floating Batch Selection Action Bar

public struct BatchSelectionActionBar<ExtraActions: View>: View {
    public let selectedCount: Int
    public let totalCount: Int
    public let isAllSelected: Bool
    public let palette: AppChromePalette
    public let onToggleSelectAll: () -> Void
    public let onDelete: () -> Void
    public let onDone: () -> Void
    @ViewBuilder public let extraActions: () -> ExtraActions

    @State private var isSelectAllHovered: Bool = false
    @State private var isDeleteHovered: Bool = false
    @State private var isDoneHovered: Bool = false

    public init(
        selectedCount: Int,
        totalCount: Int,
        isAllSelected: Bool,
        palette: AppChromePalette,
        onToggleSelectAll: @escaping () -> Void,
        onDelete: @escaping () -> Void,
        onDone: @escaping () -> Void,
        @ViewBuilder extraActions: @escaping () -> ExtraActions
    ) {
        self.selectedCount = selectedCount
        self.totalCount = totalCount
        self.isAllSelected = isAllSelected
        self.palette = palette
        self.onToggleSelectAll = onToggleSelectAll
        self.onDelete = onDelete
        self.onDone = onDone
        self.extraActions = extraActions
    }

    public var body: some View {
        HStack(spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: selectedCount > 0 ? "checkmark.circle.fill" : "circle.dashed")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(selectedCount > 0 ? palette.accent : palette.textTertiary)

                Text("已选 \(selectedCount) / \(totalCount)")
                    .font(.system(size: 12.5, weight: .semibold))
                    .monospacedDigit()
                    .foregroundStyle(selectedCount > 0 ? palette.textPrimary : palette.textSecondary)
                    .fixedSize()
            }
            .padding(.leading, 2)

            divider

            Button(action: onToggleSelectAll) {
                HStack(spacing: 5) {
                    Image(systemName: isAllSelected ? "xmark.circle" : "checkmark.circle")
                        .font(.system(size: 11.5, weight: .medium))
                    Text(isAllSelected ? "取消全选" : "全选当前")
                        .font(.system(size: 12, weight: .medium))
                        .fixedSize()
                }
                .foregroundStyle(
                    totalCount == 0
                        ? palette.textTertiary
                        : (isSelectAllHovered ? palette.textPrimary : palette.textSecondary)
                )
                .padding(.horizontal, 10)
                .frame(height: 28)
                .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                .background(
                    (isSelectAllHovered && totalCount > 0 ? palette.surfaceHover : Color.clear),
                    in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                )
            }
            .buttonStyle(.termFlowFlat)
            .disabled(totalCount == 0)
            .onHover { isSelectAllHovered = $0 }
            .help(isAllSelected ? "取消全选当前列表" : "全选当前可见项 (⌘A)")

            extraActions()

            Button(action: onDelete) {
                HStack(spacing: 5) {
                    Image(systemName: "trash")
                        .font(.system(size: 11, weight: .semibold))
                    Text(selectedCount > 0 ? "删除 (\(selectedCount))" : "删除")
                        .font(.system(size: 12, weight: .semibold))
                        .monospacedDigit()
                        .fixedSize()
                }
                .foregroundStyle(palette.danger)
                .padding(.horizontal, 11)
                .frame(height: 28)
                .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                .background(
                    palette.danger.opacity(
                        selectedCount == 0 ? 0.08 : (isDeleteHovered ? 0.24 : 0.14)
                    ),
                    in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                )
                .opacity(selectedCount == 0 ? 0.45 : 1.0)
            }
            .buttonStyle(.termFlowFlat)
            .disabled(selectedCount == 0)
            .onHover { isDeleteHovered = $0 }
            .help("删除所选项 (⌫)")

            divider

            Button(action: onDone) {
                Text("完成")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(palette.textPrimary)
                    .padding(.horizontal, 11)
                    .frame(height: 28)
                    .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .background(
                        (isDoneHovered ? palette.surfaceHover : palette.surfaceBg),
                        in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                    )
            }
            .buttonStyle(.termFlowFlat)
            .onHover { isDoneHovered = $0 }
            .help("退出批量选择 (Esc)")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(
            RoundedRectangle(cornerRadius: 13, style: .continuous)
                .fill(palette.popoverBg)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 13, style: .continuous)
                .strokeBorder(palette.borderStrong, lineWidth: 1)
        )
        .shadow(
            color: Color.black.opacity(palette.isDark ? 0.38 : 0.14),
            radius: 16,
            x: 0,
            y: 6
        )
    }

    private var divider: some View {
        Rectangle()
            .fill(palette.borderStrong)
            .frame(width: 1, height: 16)
    }
}

public extension BatchSelectionActionBar where ExtraActions == EmptyView {
    init(
        selectedCount: Int,
        totalCount: Int,
        isAllSelected: Bool,
        palette: AppChromePalette,
        onToggleSelectAll: @escaping () -> Void,
        onDelete: @escaping () -> Void,
        onDone: @escaping () -> Void
    ) {
        self.init(
            selectedCount: selectedCount,
            totalCount: totalCount,
            isAllSelected: isAllSelected,
            palette: palette,
            onToggleSelectAll: onToggleSelectAll,
            onDelete: onDelete,
            onDone: onDone,
            extraActions: { EmptyView() }
        )
    }
}

// MARK: - Pill Menu Button for Batch Action Bar

public struct BatchSelectionPillMenu<MenuContent: View>: View {
    public let title: String
    public let icon: String
    public let isDisabled: Bool
    public let palette: AppChromePalette
    @ViewBuilder public let content: () -> MenuContent

    @State private var isHovered: Bool = false

    public init(
        title: String,
        icon: String,
        isDisabled: Bool,
        palette: AppChromePalette,
        @ViewBuilder content: @escaping () -> MenuContent
    ) {
        self.title = title
        self.icon = icon
        self.isDisabled = isDisabled
        self.palette = palette
        self.content = content
    }

    public var body: some View {
        Menu {
            content()
        } label: {
            HStack(spacing: 5) {
                Image(systemName: icon)
                    .font(.system(size: 11, weight: .medium))
                Text(title)
                    .font(.system(size: 12, weight: .medium))
                    .fixedSize()
                Image(systemName: "chevron.down")
                    .font(.system(size: 9, weight: .semibold))
                    .opacity(0.75)
            }
            .foregroundStyle(
                isDisabled
                    ? palette.textTertiary
                    : (isHovered ? palette.textPrimary : palette.textSecondary)
            )
            .padding(.horizontal, 10)
            .frame(height: 28)
            .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            .background(
                (isHovered && !isDisabled ? palette.surfaceHover : Color.clear),
                in: RoundedRectangle(cornerRadius: 8, style: .continuous)
            )
            .opacity(isDisabled ? 0.55 : 1.0)
        }
        .menuStyle(.button)
        .buttonStyle(.termFlowFlat)
        .menuIndicator(.hidden)
        .disabled(isDisabled)
        .onHover { isHovered = $0 }
    }
}

// MARK: - Keyboard Shortcut Monitor (⌘A / Esc / ⌫)

public extension View {
    /// Installs scoped local keyboard shortcuts (`⌘A` select all, `Esc` exit, `⌫` delete)
    /// while safely ignoring events when text inputs, sheets, or suspended overlays have focus.
    func batchSelectionShortcuts(
        isSelectionMode: Bool,
        hasSelection: Bool,
        isSuspended: Bool,
        onSelectAll: @escaping () -> Bool,
        onExitSelection: @escaping () -> Void,
        onRequestDelete: @escaping () -> Void
    ) -> some View {
        background(
            BatchSelectionKeyMonitorView(
                isSelectionMode: isSelectionMode,
                hasSelection: hasSelection,
                isSuspended: isSuspended,
                onSelectAll: onSelectAll,
                onExitSelection: onExitSelection,
                onRequestDelete: onRequestDelete
            )
            .frame(width: 0, height: 0)
        )
    }
}

private struct BatchSelectionKeyMonitorView: NSViewRepresentable {
    let isSelectionMode: Bool
    let hasSelection: Bool
    let isSuspended: Bool
    let onSelectAll: () -> Bool
    let onExitSelection: () -> Void
    let onRequestDelete: () -> Void

    func makeCoordinator() -> BatchSelectionKeyMonitorCoordinator {
        BatchSelectionKeyMonitorCoordinator(
            isSelectionMode: isSelectionMode,
            hasSelection: hasSelection,
            isSuspended: isSuspended,
            onSelectAll: onSelectAll,
            onExitSelection: onExitSelection,
            onRequestDelete: onRequestDelete
        )
    }

    func makeNSView(context: Context) -> NSView {
        let view = NSView(frame: .zero)
        context.coordinator.attach(to: view)
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        let coordinator = context.coordinator
        coordinator.isSelectionMode = isSelectionMode
        coordinator.hasSelection = hasSelection
        coordinator.isSuspended = isSuspended
        coordinator.onSelectAll = onSelectAll
        coordinator.onExitSelection = onExitSelection
        coordinator.onRequestDelete = onRequestDelete
        coordinator.attach(to: nsView)
    }

    static func dismantleNSView(_ nsView: NSView, coordinator: BatchSelectionKeyMonitorCoordinator) {
        coordinator.teardown()
    }
}

@MainActor
private final class BatchSelectionKeyMonitorCoordinator {
    var isSelectionMode: Bool
    var hasSelection: Bool
    var isSuspended: Bool
    var onSelectAll: () -> Bool
    var onExitSelection: () -> Void
    var onRequestDelete: () -> Void

    private weak var hostView: NSView?
    nonisolated(unsafe) private var keyMonitor: Any?

    init(
        isSelectionMode: Bool,
        hasSelection: Bool,
        isSuspended: Bool,
        onSelectAll: @escaping () -> Bool,
        onExitSelection: @escaping () -> Void,
        onRequestDelete: @escaping () -> Void
    ) {
        self.isSelectionMode = isSelectionMode
        self.hasSelection = hasSelection
        self.isSuspended = isSuspended
        self.onSelectAll = onSelectAll
        self.onExitSelection = onExitSelection
        self.onRequestDelete = onRequestDelete
    }

    deinit {
        if let monitor = keyMonitor {
            NSEvent.removeMonitor(monitor)
        }
    }

    func attach(to view: NSView) {
        hostView = view
        guard keyMonitor == nil else { return }

        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return event }
            let eventWindowId = event.window.map(ObjectIdentifier.init)
            let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            let keyCode = event.keyCode
            let chars = event.charactersIgnoringModifiers?.lowercased()
            let consumed = MainActor.assumeIsolated {
                self.handleKeyDown(
                    eventWindowId: eventWindowId,
                    modifiers: modifiers,
                    keyCode: keyCode,
                    characters: chars
                )
            }
            return consumed ? nil : event
        }
    }

    func teardown() {
        if let monitor = keyMonitor {
            NSEvent.removeMonitor(monitor)
            keyMonitor = nil
        }
        hostView = nil
    }

    private func handleKeyDown(
        eventWindowId: ObjectIdentifier?,
        modifiers: NSEvent.ModifierFlags,
        keyCode: UInt16,
        characters: String?
    ) -> Bool {
        guard !isSuspended,
              let window = hostView?.window,
              window.isKeyWindow,
              eventWindowId == ObjectIdentifier(window),
              window.attachedSheet == nil,
              RunLoop.current.currentMode != .eventTracking else {
            return false
        }

        // Never hijack shortcuts when a text field / text view holds focus.
        if let responder = window.firstResponder,
           responder is NSTextView || responder is NSTextField {
            return false
        }

        let significantModifiers = modifiers.intersection([.command, .control, .option, .shift])

        // ⌘A -> Select all visible items (entering selection mode if needed)
        if significantModifiers == .command, characters == "a" {
            return onSelectAll()
        }

        // Esc -> Exit selection mode
        if keyCode == 53, significantModifiers.isEmpty, isSelectionMode {
            onExitSelection()
            return true
        }

        // Delete / Forward Delete -> Request batch delete confirmation
        if (keyCode == 51 || keyCode == 117), significantModifiers.isEmpty, isSelectionMode, hasSelection {
            onRequestDelete()
            return true
        }

        return false
    }
}
