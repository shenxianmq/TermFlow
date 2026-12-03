import SwiftUI
import AppKit

/// Configures the hosting macOS NSWindow for a seamless integrated 42pt titlebar
/// with vertically aligned traffic lights and proper dark/light appearance.
public struct WindowChromeConfigurator: NSViewRepresentable {
    public let isDark: Bool

    public init(isDark: Bool) {
        self.isDark = isDark
    }

    public func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    public func makeNSView(context: Context) -> NSView {
        let view = ChromeHostNSView()
        view.onWindowAttached = { [weak coordinator = context.coordinator] window in
            coordinator?.configure(window: window, isDark: isDark)
        }
        return view
    }

    public func updateNSView(_ nsView: NSView, context: Context) {
        if let window = nsView.window {
            context.coordinator.configure(window: window, isDark: isDark)
        }
    }

    @MainActor
    public final class Coordinator: NSObject {
        private weak var configuredWindow: NSWindow?
        private var appliedIsDark: Bool?
        nonisolated(unsafe) private var observers: [NSObjectProtocol] = []

        deinit {
            for token in observers {
                NotificationCenter.default.removeObserver(token)
            }
        }

        func configure(window: NSWindow, isDark: Bool) {
            let isNewWindow = configuredWindow !== window
            let isAppearanceChanged = appliedIsDark != isDark
            guard isNewWindow || isAppearanceChanged else { return }

            if isAppearanceChanged || isNewWindow {
                appliedIsDark = isDark
                window.appearance = NSAppearance(named: isDark ? .darkAqua : .aqua)
            }

            if isNewWindow {
                window.titleVisibility = .hidden
                window.titlebarAppearsTransparent = true
                window.styleMask.insert(.fullSizeContentView)
                window.isMovableByWindowBackground = false
                window.minSize = NSSize(
                    width: WindowChromeMetrics.minWindowWidth,
                    height: WindowChromeMetrics.minWindowHeight
                )
                positionTrafficLights(in: window)

                configuredWindow = window
                for token in observers {
                    NotificationCenter.default.removeObserver(token)
                }
                observers.removeAll()

                let names: [Notification.Name] = [
                    NSWindow.didResizeNotification,
                    NSWindow.didEndLiveResizeNotification,
                    NSWindow.didBecomeKeyNotification,
                    NSWindow.didExitFullScreenNotification
                ]
                for name in names {
                    let token = NotificationCenter.default.addObserver(
                        forName: name,
                        object: window,
                        queue: .main
                    ) { [weak self, weak window] _ in
                        guard let self, let window else { return }
                        MainActor.assumeIsolated {
                            self.positionTrafficLights(in: window)
                        }
                    }
                    observers.append(token)
                }
            }
        }

        func positionTrafficLights(in window: NSWindow) {
            let buttonTypes: [NSWindow.ButtonType] = [.closeButton, .miniaturizeButton, .zoomButton]
            guard let closeBtn = window.standardWindowButton(.closeButton),
                  let titlebarContainer = closeBtn.superview else {
                return
            }

            let containerHeight = titlebarContainer.bounds.height
            let targetCenterFromTop = WindowChromeMetrics.trafficLightCenterY
            let buttonHeight = closeBtn.frame.height
            let originY: CGFloat
            if titlebarContainer.isFlipped {
                originY = round(targetCenterFromTop - buttonHeight / 2)
            } else {
                originY = round(containerHeight - targetCenterFromTop - buttonHeight / 2)
            }

            for (index, type) in buttonTypes.enumerated() {
                guard let button = window.standardWindowButton(type) else { continue }
                let x = WindowChromeMetrics.trafficLightStartX + CGFloat(index) * WindowChromeMetrics.trafficLightSpacing
                button.setFrameOrigin(NSPoint(x: x, y: originY))
            }
        }
    }
}

private final class ChromeHostNSView: NSView {
    var onWindowAttached: ((NSWindow) -> Void)?

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let window {
            onWindowAttached?(window)
        }
    }
}

/// Dedicated AppKit window-drag region in the integrated titlebar (>= 96pt wide).
public struct WindowDragHandleView: NSViewRepresentable {
    public init() {}

    public func makeNSView(context: Context) -> NSView {
        DraggableStripNSView()
    }

    public func updateNSView(_ nsView: NSView, context: Context) {}
}

private final class DraggableStripNSView: NSView {
    override var mouseDownCanMoveWindow: Bool { true }

    override func mouseDown(with event: NSEvent) {
        if event.clickCount == 2 {
            window?.performZoom(nil)
            return
        }
        window?.performDrag(with: event)
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        bounds.contains(point) ? self : nil
    }
}

// MARK: - Sheet Outside-Click Dismissal

public extension View {
    /// Dismisses the enclosing macOS sheet when the user clicks on the dimmed parent window area outside the sheet.
    func dismissSheetOnOutsideClick(isDisabled: Bool = false) -> some View {
        modifier(SheetOutsideClickDismissModifier(isDisabled: isDisabled))
    }
}

private struct SheetOutsideClickDismissModifier: ViewModifier {
    let isDisabled: Bool
    @Environment(\.dismiss) private var dismiss

    func body(content: Content) -> some View {
        content.background(
            SheetOutsideClickMonitorView(isDisabled: isDisabled) {
                dismiss()
            }
        )
    }
}

struct SheetOutsideClickMonitorView: NSViewRepresentable {
    let isDisabled: Bool
    let onDismiss: () -> Void

    func makeCoordinator() -> SheetOutsideClickCoordinator {
        SheetOutsideClickCoordinator(isDisabled: isDisabled, onDismiss: onDismiss)
    }

    func makeNSView(context: Context) -> NSView {
        let view = SheetMonitorHostNSView()
        view.onWindowAttached = { [weak coordinator = context.coordinator] window in
            coordinator?.attach(to: window)
        }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        context.coordinator.isDisabled = isDisabled
        context.coordinator.onDismiss = onDismiss
        if let window = nsView.window {
            context.coordinator.attach(to: window)
        }
    }

    static func dismantleNSView(_ nsView: NSView, coordinator: SheetOutsideClickCoordinator) {
        coordinator.teardown()
    }
}

@MainActor
final class SheetOutsideClickCoordinator {
    weak var sheetWindow: NSWindow?
    var isDisabled: Bool
    var onDismiss: () -> Void
    nonisolated(unsafe) private var eventMonitor: Any?

    init(isDisabled: Bool, onDismiss: @escaping () -> Void) {
        self.isDisabled = isDisabled
        self.onDismiss = onDismiss
    }

    deinit {
        if let monitor = eventMonitor {
            NSEvent.removeMonitor(monitor)
        }
    }

    func attach(to window: NSWindow) {
        guard sheetWindow !== window else { return }
        teardown()
        sheetWindow = window

        eventMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] event in
            guard let self else { return event }
            let eventWindowId = event.window.map(ObjectIdentifier.init)
            let shouldConsume = MainActor.assumeIsolated {
                self.shouldConsumeMouseDown(eventWindowId: eventWindowId)
            }
            return shouldConsume ? nil : event
        }
    }

    func teardown() {
        if let monitor = eventMonitor {
            NSEvent.removeMonitor(monitor)
            eventMonitor = nil
        }
        sheetWindow = nil
    }

    func shouldConsumeMouseDown(eventWindowId: ObjectIdentifier?) -> Bool {
        guard !isDisabled,
              let sheetWindow,
              let parentWindow = sheetWindow.sheetParent,
              eventWindowId == ObjectIdentifier(parentWindow),
              sheetWindow.attachedSheet == nil,
              RunLoop.current.currentMode != .eventTracking else {
            return false
        }
        onDismiss()
        return true
    }
}

private final class SheetMonitorHostNSView: NSView {
    var onWindowAttached: ((NSWindow) -> Void)?

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let window {
            onWindowAttached?(window)
        }
    }
}
