import AppKit
import Combine
import SwiftUI

@MainActor
final class AppLifecycle: NSObject, NSApplicationDelegate, ObservableObject {
    let model: CompanionAppModel
    private(set) var launchedAtLogin = false
    private var healthPanel: HealthPanelController?
    private var pendingHealthRequest = false
    private var hasPresentedStatus = false
    private var openStatus: (() -> Void)?
    private var pendingStatusRequest = false
    private var explicitStatusRequested = false
    private var dismissInitialStatus: (() -> Void)?
    private let isLoginLaunch: () -> Bool

    override convenience init() {
        self.init(model: CompanionAppModel(heartRateChartEnabled:
            AppPreferences.heartRateChartEnabled(in: .standard),
            historyStore: { try DashboardHistoryStore.live() },
            removeHistoryStore: { try DashboardHistoryStore.removeLiveStore() }), isLoginLaunch: {
            let event = NSAppleEventManager.shared().currentAppleEvent
            return event?.eventID == kAEOpenApplication
                && event?.paramDescriptor(forKeyword: keyAEPropData)?.enumCodeValue == keyAELaunchedAsLogInItem
        })
    }

    init(model: CompanionAppModel, isLoginLaunch: @escaping () -> Bool) {
        self.model = model
        self.isLoginLaunch = isLoginLaunch
        super.init()
    }

    func applicationWillFinishLaunching(_ notification: Notification) {
        detectLoginLaunch()
    }

    private func detectLoginLaunch() {
        launchedAtLogin = launchedAtLogin || isLoginLaunch()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        detectLoginLaunch()
        healthPanel = HealthPanelController(source: model, settings: { [weak self] in self?.openStatusWindow() })
        dismissStatusForLoginIfNeeded()
        if pendingHealthRequest || (!launchedAtLogin && !explicitStatusRequested && model.isConnected) {
            dismissInitialStatus?()
            healthPanel?.open()
            pendingHealthRequest = false
        }
        model.startObserving()
        model.syncOnLaunch()
    }

    func applicationDidBecomeActive(_ notification: Notification) { model.syncOnLaunch() }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        openDashboard()
        return openStatus == nil
    }

    // Run from SwiftUI's first onAppear (before the first frame), using native scene actions.
    // No delayed window hiding or activation-policy changes.
    func statusDidAppear(open: @escaping () -> Void, dismiss: @escaping () -> Void) {
        detectLoginLaunch()
        openStatus = open
        guard !hasPresentedStatus else { return }
        hasPresentedStatus = true
        dismissInitialStatus = dismiss
        if pendingStatusRequest { pendingStatusRequest = false; open() }
        else if model.isConnected { dismissInitialStatus?() }
        else { dismissStatusForLoginIfNeeded() }
    }

    private func dismissStatusForLoginIfNeeded() {
        guard launchedAtLogin, !explicitStatusRequested,
              let dismissInitialStatus else { return }
        self.dismissInitialStatus = nil
        dismissInitialStatus()
    }

    func openStatusWindow() {
        pendingHealthRequest = false
        healthPanel?.close()
        presentWindow()
    }

    func openDashboard() {
        if model.isConnected {
            explicitStatusRequested = true
            if let healthPanel { healthPanel.open() } else { pendingHealthRequest = true }
        }
        else { openStatusWindow() }
    }

    private func presentWindow() {
        explicitStatusRequested = true
        dismissInitialStatus = nil
        if let openStatus { openStatus() }
        else { pendingStatusRequest = true }
    }
}

// Observe Settings visibility through native window events.
struct NativeWindowObserver: NSViewRepresentable {
    let visibilityChanged: (Bool) -> Void

    func makeNSView(context: Context) -> ObserverView {
        let view = ObserverView()
        view.visibilityChanged = visibilityChanged
        return view
    }

    func updateNSView(_ view: ObserverView, context: Context) {
        view.visibilityChanged = visibilityChanged
    }

    final class ObserverView: NSView {
        var visibilityChanged: ((Bool) -> Void)?
        private var observations = Set<AnyCancellable>()

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            observations.removeAll()
            guard let window else { return }
            for name in [NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification,
                         NSWindow.willCloseNotification] {
                NotificationCenter.default.publisher(for: name, object: window)
                    .sink { [weak self] notification in
                        let visible = notification.name == NSWindow.didBecomeKeyNotification
                        Task { @MainActor [weak self] in
                            self?.visibilityChanged?(visible)
                        }
                    }
                    .store(in: &observations)
            }
            Task { @MainActor [weak self, weak window] in
                self?.visibilityChanged?(window?.isKeyWindow == true)
            }
        }
    }
}
