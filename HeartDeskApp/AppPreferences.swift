import Combine
import Foundation
import ServiceManagement

@MainActor
final class AppPreferences: ObservableObject {
    static let menuBarKey = "showInMenuBar"
    static let heartRateChartKey = "showHeartRateChartInMenuBar"

    @Published private var heartRateChartIsShown: Bool
    var showHeartRateChartInMenuBar: Bool {
        get { heartRateChartIsShown }
        set {
            guard heartRateChartIsShown != newValue else { return }
            heartRateChartIsShown = newValue
            defaults.set(newValue, forKey: Self.heartRateChartKey)
        }
    }

    @Published private(set) var loginStatus: SMAppService.Status
    @Published private(set) var isChangingLogin = false
    @Published private(set) var loginError: String?

    private let defaults: UserDefaults
    private let status: () -> SMAppService.Status
    private let register: () throws -> Void
    private let unregister: () async throws -> Void

    init(defaults: UserDefaults = .standard,
         status: @escaping () -> SMAppService.Status = { SMAppService.mainApp.status },
         register: @escaping () throws -> Void = { try SMAppService.mainApp.register() },
         unregister: @escaping () async throws -> Void = { try await SMAppService.mainApp.unregister() }) {
        self.defaults = defaults
        self.status = status
        self.register = register
        self.unregister = unregister
        defaults.removeObject(forKey: Self.menuBarKey)
        heartRateChartIsShown = Self.heartRateChartEnabled(in: defaults)
        loginStatus = status()
        // Reading preferences must never register a login item.
    }

    static func heartRateChartEnabled(in defaults: UserDefaults) -> Bool {
        defaults.object(forKey: heartRateChartKey) == nil || defaults.bool(forKey: heartRateChartKey)
    }

    func refreshLoginStatus() {
        let currentStatus = status()
        if currentStatus != loginStatus { loginStatus = currentStatus }
    }

    func setLaunchAtLogin(_ enabled: Bool) {
        guard !isChangingLogin else { return }
        isChangingLogin = true
        loginError = nil
        Task {
            defer { isChangingLogin = false; refreshLoginStatus() }
            do {
                if enabled { try register() }
                else { try await unregister() }
            } catch {
                loginError = "Launch at Login could not be changed. Review Login Items in System Settings."
            }
        }
    }
}
