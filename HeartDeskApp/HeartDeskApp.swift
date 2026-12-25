import SwiftUI

@main
struct HeartDeskApp: App {
    fileprivate static let settingsWindowID = "settings"
    @NSApplicationDelegateAdaptor(AppLifecycle.self) private var lifecycle
    @StateObject private var preferences = AppPreferences()

    var body: some Scene {
        Window("HeartDesk Settings", id: Self.settingsWindowID) {
            StatusWindowContent(model: lifecycle.model, preferences: preferences, lifecycle: lifecycle)
        }
        .defaultSize(width: 500, height: 460)
        .windowResizability(.contentMinSize)
        .commands {
            CommandGroup(replacing: .appSettings) {
                Button("Settings…", action: lifecycle.openStatusWindow)
                    .keyboardShortcut(",", modifiers: .command)
            }
        }
    }
}

private struct StatusWindowContent: View {
    @Environment(\.openWindow) private var openWindow
    @Environment(\.dismissWindow) private var dismissWindow
    @ObservedObject var model: CompanionAppModel
    @ObservedObject var preferences: AppPreferences
    let lifecycle: AppLifecycle

    var body: some View {
        CompanionAppView(model: model, preferences: preferences, openHealth: lifecycle.openDashboard)
            .frame(minWidth: 380, minHeight: 300)
            .onChange(of: preferences.showHeartRateChartInMenuBar, initial: true) { _, _ in updateChartPreference() }
            .background(NativeWindowObserver(visibilityChanged: { visible in
                model.setSettingsVisible(visible)
                if visible { preferences.refreshLoginStatus() }
            }).frame(width: 0, height: 0))
            .onAppear {
                lifecycle.statusDidAppear(open: {
                    openWindow(id: HeartDeskApp.settingsWindowID)
                    NSApplication.shared.activate(ignoringOtherApps: true)
                }, dismiss: { dismissWindow(id: HeartDeskApp.settingsWindowID) })
            }
    }

    private func updateChartPreference() {
        model.setHeartRateChartEnabled(preferences.showHeartRateChartInMenuBar)
    }
}
