import AppKit
import SwiftUI

@MainActor final class HealthPanelController: NSObject, NSWindowDelegate {
    private let source: CompanionAppModel
    private let model: HealthPanelModel
    private let settings: () -> Void
    private let item: NSStatusItem
    let panel: NSPanel
    private var presentation: Task<Void, Never>?
    private var resizeAnimation: NSViewAnimation?
    private var overviewHeight: CGFloat = 500
    private var measuredPageID: UUID?
    private var isPresented = false

    init(source: CompanionAppModel, statusItem: NSStatusItem? = nil, settings: @escaping () -> Void) {
        self.source = source
        model = HealthPanelModel(source: source)
        self.settings = settings
        item = statusItem ?? NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        panel = HealthFloatingPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                                    backing: .buffered, defer: false)
        super.init()
        item.button?.image = NSImage(systemSymbolName: "heart.fill", accessibilityDescription: "HeartDesk")
        item.button?.image?.isTemplate = true
        item.button?.target = self
        item.button?.action = #selector(toggle)
        panel.title = "HeartDesk"
        panel.isReleasedWhenClosed = false
        panel.isFloatingPanel = true
        panel.hidesOnDeactivate = false
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = true
        panel.level = .statusBar
        panel.collectionBehavior = [.canJoinAllSpaces, .canJoinAllApplications, .fullScreenAuxiliary, .ignoresCycle]
        panel.animationBehavior = .none
        panel.delegate = self
        (panel as? HealthFloatingPanel)?.onCancel = { [weak self] in self?.close() }
        let controller = NSHostingController(rootView: HealthPanelView(model: model, openSettings: { [weak self] in
            self?.close()
            self?.settings()
        }, quit: { NSApp.terminate(nil) }, onContentHeightChange: { [weak self] pageID, height, animated in
            Task { @MainActor in
                self?.applyMeasuredHeight(height, for: pageID, animated: animated)
            }
        }))
        controller.sizingOptions = []
        panel.contentViewController = controller
        NotificationCenter.default.addObserver(self, selector: #selector(applicationDidResignActive),
                                               name: NSApplication.didResignActiveNotification, object: NSApp)
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(activeApplicationDidChange),
            name: NSWorkspace.didActivateApplicationNotification, object: nil)
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(activeSpaceDidChange),
            name: NSWorkspace.activeSpaceDidChangeNotification, object: nil)
    }

    private func applyMeasuredHeight(_ height: CGFloat, for pageID: UUID, animated: Bool) {
        guard isPresented, model.page.id == pageID else { return }
        let shouldAnimate = animated && measuredPageID != pageID
        measuredPageID = pageID
        if model.detail == nil { overviewHeight = height }
        let bounds = (panel.screen ?? item.button?.window?.screen ?? NSScreen.main)?.visibleFrame ?? panel.frame
        var frame = panel.frame
        let fittedHeight = min(ceil(height), max(1, frame.maxY - bounds.minY - 8))
        frame.origin.y = frame.maxY - fittedHeight
        frame.size.height = fittedHeight
        stopResizing()
        guard panel.frame != frame else { return }
        if shouldAnimate {
            let animation = NSViewAnimation(viewAnimations: [[
                .target: panel,
                .startFrame: NSValue(rect: panel.frame),
                .endFrame: NSValue(rect: frame)
            ]])
            animation.duration = 0.22
            animation.animationCurve = .easeOut
            animation.animationBlockingMode = .nonblocking
            resizeAnimation = animation
            animation.start()
        } else {
            panel.setFrame(frame, display: true)
        }
    }

    @objc private func toggle() {
        if isPresented {
            close()
        } else {
            open()
        }
    }

    func open() {
        cancelPresentation()
        guard source.isConnected else { settings(); return }
        model.presentOverview()
        if showPanel() { return }

        // At launch, the status item can exist before its anchor window is visible.
        presentation = Task { @MainActor [weak self] in
            for _ in 0..<50 {
                try? await Task.sleep(for: .milliseconds(20))
                guard let self, !Task.isCancelled else { return }
                if showPanel() {
                    presentation = nil
                    return
                }
            }
            self?.presentation = nil
        }
    }

    private func showPanel() -> Bool {
        guard let button = item.button, let anchorWindow = button.window, anchorWindow.isVisible,
              let screen = anchorWindow.screen ?? NSScreen.main else { return false }
        if !isPresented {
            let anchor = anchorWindow.convertToScreen(button.convert(button.bounds, to: nil))
            let bounds = screen.visibleFrame.insetBy(dx: 8, dy: 8)
            let size = NSSize(width: 340, height: min(ceil(overviewHeight), max(1, bounds.height)))
            let x = min(max(anchor.midX - size.width / 2, bounds.minX), bounds.maxX - size.width)
            let top = min(anchor.minY - 8, bounds.maxY)
            let frame = NSRect(x: x, y: max(bounds.minY, top - size.height), width: size.width, height: size.height)
            panel.setFrame(frame, display: false)
            isPresented = true
            item.button?.highlight(true)
            panel.orderFrontRegardless()
            panel.makeKey()
            source.setPopoverVisible(true)
        }
        return panel.isVisible
    }

    private func cancelPresentation() {
        presentation?.cancel()
        presentation = nil
    }

    private func stopResizing() {
        resizeAnimation?.stop()
        resizeAnimation = nil
    }

    func close() {
        cancelPresentation()
        stopResizing()
        guard isPresented else { return }
        isPresented = false
        panel.orderOut(nil)
        item.button?.highlight(false)
        source.setPopoverVisible(false)
    }

    func windowDidResignKey(_ notification: Notification) { close() }

    @objc private func applicationDidResignActive(_ notification: Notification) { close() }

    @objc private func activeApplicationDidChange(_ notification: Notification) {
        guard let application = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
              application.processIdentifier != ProcessInfo.processInfo.processIdentifier else { return }
        close()
    }

    @objc private func activeSpaceDidChange(_ notification: Notification) { close() }
}

@MainActor private final class HealthFloatingPanel: NSPanel {
    var onCancel: (() -> Void)?
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
    override func cancelOperation(_ sender: Any?) { onCancel?() }
}
