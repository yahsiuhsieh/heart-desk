import Combine
import Foundation
import ServiceManagement
import SwiftUI
import XCTest

@MainActor
final class Build45MenuBarTests: XCTestCase {
    func testHeartRateHoverSelectsRecordedIntervalsAndPreservesGaps() throws {
        let start = Date(timeIntervalSinceReferenceDate: 0)
        let intervals = [0, 1, 3].map { index in
            HeartRateInterval(start: start.addingTimeInterval(Double(index * 300)),
                              end: start.addingTimeInterval(Double((index + 1) * 300)),
                              average: Double(70 + index), minimum: 65, maximum: 80)
        }
        func day(_ intervals: [HeartRateInterval]) -> HeartRateDay {
            HeartRateDay(day: LocalDay(year: 2001, month: 1, day: 1), timeZoneIdentifier: "UTC", intervals: intervals)
        }
        let reading = day(intervals)
        XCTAssertEqual(reading.plotSelection(at: 0)?.interval, intervals.first)
        XCTAssertEqual(reading.plotSelection(at: 1.0 / 3)?.interval, intervals[1])
        let gap = try XCTUnwrap(reading.plotSelection(at: 0.75))
        XCTAssertNil(gap.interval)
        XCTAssertEqual(gap.time, start.addingTimeInterval(675))
        XCTAssertEqual(reading.plotSelection(at: 1)?.interval, intervals.last)
        XCTAssertEqual(day([intervals[0]]).plotSelection(at: 1)?.interval, intervals[0])
        XCTAssertNil(day([]).plotSelection(at: 0.5))
    }

    func testUpdateAgeHasCompactHoursAndMinutesAndNoSeconds() throws {
        let update = Date(timeIntervalSince1970: 1_700_000_000)
        // Exercise the production style, including its language choice, rather than
        // independently configuring an English-only fixture while production follows the OS.
        let style = UpdatedAgeText.formatStyle(for: update)
        for (age, expected) in [(0.0, "now"), (29, "now"), (30, "1 min ago"),
                                (75, "1 min ago"), (90, "2 mins ago"),
                                (3600, "1 hr ago"), (3660, "1 hr 1 min ago"),
                                (68160, "18 hrs 56 mins ago"), (90000, "25 hrs ago")] {
            XCTAssertEqual(style.format(update.addingTimeInterval(age)), expected)
        }
        let encoded = try JSONEncoder().encode(style)
        let decoded = try JSONDecoder().decode(UpdateAgeFormatStyle.self, from: encoded)
        XCTAssertEqual(decoded.format(update.addingTimeInterval(75)), "1 min ago")
    }

    func testMenuBarCannotBeDisabled() throws {
        let suite = "Panel-\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(false, forKey: AppPreferences.menuBarKey)
        let preferences = AppPreferences(defaults: defaults, status: { .notRegistered })
        XCTAssertNil(defaults.object(forKey: AppPreferences.menuBarKey))
        XCTAssertEqual(preferences.loginStatus, .notRegistered)
    }

    func testLoginWindowSuppressionAndExplicitReopenAreIndependentOfConnection() {
        let model = CompanionAppModel(stateStore: nil)
        let lifecycle = AppLifecycle(model: model, isLoginLaunch: { true })
        var dismissals = 0
        var openings = 0
        lifecycle.statusDidAppear(open: { openings += 1 }, dismiss: { dismissals += 1 })
        XCTAssertEqual(dismissals, 1)
        lifecycle.openStatusWindow()
        lifecycle.statusDidAppear(open: { openings += 1 }, dismiss: { dismissals += 1 })
        XCTAssertEqual(openings, 1)
        XCTAssertEqual(dismissals, 1, "Explicit reopening must not dismiss the settings window again")

        let requested = AppLifecycle(model: model, isLoginLaunch: { true })
        requested.openStatusWindow() // A reopen request may arrive before the scene appears.
        requested.statusDidAppear(open: { openings += 1 }, dismiss: { dismissals += 1 })
        XCTAssertEqual(openings, 2)
        XCTAssertEqual(dismissals, 1)

        var loginEventAvailable = false
        let lateEvent = AppLifecycle(model: model, isLoginLaunch: { loginEventAvailable })
        lateEvent.statusDidAppear(open: {}, dismiss: { dismissals += 1 })
        XCTAssertEqual(dismissals, 1)
        loginEventAvailable = true
        lateEvent.applicationDidFinishLaunching(Notification(name: Notification.Name("test-launch")))
        XCTAssertEqual(dismissals, 2, "A login event delivered after scene creation must still suppress initial settings")
    }

    func testSettingsRefreshButtonRecoversAfterCooldownWithoutNetwork() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = HealthStateStore(containerURL: directory)
        let sample = Build2MockData.state()
        let deadline = Date().addingTimeInterval(0.15)
        var metadata = SyncMetadata.initial
        metadata.nextAttempt = deadline
        try store.save(SavedHealthState(content: sample.content,
                                        permissions: .all, hasVerifiedIdentity: true, sync: metadata))
        let model = CompanionAppModel(stateStore: store, tokenStore: { throw CocoaError(.fileReadUnknown) })
        let ready = expectation(description: "Visible settings cooldown expired")
        let subscription = model.$evaluationDate.filter { $0 >= deadline }.prefix(1).sink { _ in ready.fulfill() }
        model.setSettingsVisible(true)
        XCTAssertFalse(model.canRefresh)
        await fulfillment(of: [ready], timeout: 2)
        withExtendedLifetime(subscription) {}
        XCTAssertTrue(model.canRefresh)
        XCTAssertEqual(model.activity, .idle)
        XCTAssertNil(model.message)
        model.setSettingsVisible(false)
    }

    func testMenuBarDefaultsOnAndLoginRegistrationRequiresExplicitAction() async throws {
        let suite = "Build45.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var serviceStatus = SMAppService.Status.notRegistered
        var registrations = 0
        let preferences = AppPreferences(defaults: defaults, status: { serviceStatus }, register: {
            registrations += 1
            serviceStatus = .requiresApproval
        }, unregister: { serviceStatus = .notRegistered })
        XCTAssertEqual(registrations, 0)
        XCTAssertEqual(preferences.loginStatus, .notRegistered)

        _ = AppPreferences(defaults: defaults, status: { serviceStatus })
        XCTAssertEqual(registrations, 0)

        let changed = expectation(description: "Explicit login registration completed")
        let subscription = preferences.$isChangingLogin.dropFirst().filter { !$0 }.sink { _ in changed.fulfill() }
        preferences.setLaunchAtLogin(true)
        await fulfillment(of: [changed], timeout: 2)
        withExtendedLifetime(subscription) {}
        XCTAssertEqual(registrations, 1)
        XCTAssertEqual(preferences.loginStatus, .requiresApproval)

        serviceStatus = .notRegistered // Simulate macOS settings disabling the service.
        preferences.refreshLoginStatus()
        XCTAssertEqual(preferences.loginStatus, .notRegistered)
        XCTAssertEqual(registrations, 1, "Never silently re-register a disabled login item")
    }

    func testMissingLoginItemCanBeRegisteredByExplicitAction() async {
        var serviceStatus = SMAppService.Status.notFound
        var registrations = 0
        let preferences = AppPreferences(status: { serviceStatus }, register: {
            registrations += 1
            serviceStatus = .enabled
        })
        preferences.refreshLoginStatus()
        XCTAssertEqual(registrations, 0)
        XCTAssertEqual(preferences.loginStatus, .notFound)
        XCTAssertNil(preferences.loginError)

        let changed = expectation(description: "Missing login item registered")
        let subscription = preferences.$isChangingLogin.dropFirst().filter { !$0 }.sink { _ in changed.fulfill() }
        preferences.setLaunchAtLogin(true)
        await fulfillment(of: [changed], timeout: 2)
        withExtendedLifetime(subscription) {}
        XCTAssertEqual(registrations, 1)
        XCTAssertEqual(preferences.loginStatus, .enabled)
        XCTAssertNil(preferences.loginError)
    }

    func testLoginFailureDisplaysActualSystemState() async {
        let preferences = AppPreferences(status: { .notRegistered }, register: { throw CocoaError(.fileWriteNoPermission) })
        let changed = expectation(description: "Registration failure surfaced")
        let subscription = preferences.$isChangingLogin.dropFirst().filter { !$0 }.sink { _ in changed.fulfill() }
        preferences.setLaunchAtLogin(true)
        await fulfillment(of: [changed], timeout: 2)
        withExtendedLifetime(subscription) {}
        XCTAssertEqual(preferences.loginStatus, .notRegistered)
        XCTAssertNotNil(preferences.loginError)
    }

    func testCacheReplacementDeletionAndRecreationReachAppWithoutRefresh() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let appStore = HealthStateStore(containerURL: directory)
        let writer = HealthStateStore(containerURL: directory)
        let model = CompanionAppModel(stateStore: appStore, tokenStore: { throw CocoaError(.fileReadUnknown) })
        model.startObserving()

        let first = Build2MockData.state(at: Date(timeIntervalSinceReferenceDate: 10))
        try await expectState(first, model: model) { try writer.save(first) }
        let second = Build2MockData.state(at: Date(timeIntervalSinceReferenceDate: 20))
        try await expectState(second, model: model) { try writer.save(second) }
        try await expectState(.initial, model: model) { try writer.clear() }
        try await expectState(first, model: model) { try writer.save(first) }
        XCTAssertEqual(model.activity, .idle)
        XCTAssertNil(model.message, "Observing cache must not touch credentials or the network")
    }

    func testPermissionsFreshnessAndCooldownUseSavedStateAndCurrentTime() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = HealthStateStore(containerURL: directory)
        var date = Date()
        let initialDate = date
        let sample = Build2MockData.state(at: date)
        var metadata = SyncMetadata.initial
        metadata.nextAttempt = date.addingTimeInterval(30)
        let state = SavedHealthState(content: sample.content,
                                      permissions: MetricPermissions([.sleep]), hasVerifiedIdentity: true, sync: metadata)
        try store.save(state)
        let model = CompanionAppModel(stateStore: store, now: { date })
        XCTAssertFalse(model.canRefresh)
        XCTAssertEqual(model.resolvedSnapshot?.steps, .permissionRequired)
        date = date.addingTimeInterval(31)
        model.reloadHealthState()
        XCTAssertTrue(model.canRefresh, "Partial permission still permits granted metrics")

        date = initialDate.addingTimeInterval(6 * 3600 + 1)
        model.reloadHealthState()
        XCTAssertEqual(model.resolvedSnapshot?.isStale, true)
        metadata.reconnectRequired = true
        try store.save(state.replacing(content: .initialSyncFailed, sync: metadata))
        model.reloadHealthState()
        XCTAssertTrue(model.needsReconnection, "Reconnect must be visible before any snapshot exists")
        XCTAssertFalse(model.canRefresh)
        XCTAssertNil(model.resolvedSnapshot)
        XCTAssertEqual(model.activity, .idle, "Time reevaluation must not schedule a sync")
        metadata.reconnectRequired = false
        try store.save(state.replacing(content: .initialSyncFailed, sync: metadata))
        model.reloadHealthState()
        XCTAssertFalse(model.needsReconnection)
    }

    func testResetClearsBothSurfacesButPreservesMenuBarPreference() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = HealthStateStore(containerURL: directory)
        try store.save(Build2MockData.state())
        let suite = "Build45.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        _ = AppPreferences(defaults: defaults, status: { .notRegistered })
        let tokens = OAuthTokenStore(read: { nil }, write: { _ in }, delete: {})
        let model = CompanionAppModel(stateStore: store, tokenStore: { tokens })
        await model.signOut()
        XCTAssertEqual(model.state, .initial)
        XCTAssertEqual(store.load(), .initial)
        XCTAssertNil(model.resolvedSnapshot)
        XCTAssertNil(defaults.object(forKey: AppPreferences.menuBarKey))
    }

    func testPopoverOpenUsesCacheWithoutCredentials() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = HealthStateStore(containerURL: directory)
        let sample = Build2MockData.state()
        try store.save(SavedHealthState(content: sample.content,
                                        permissions: .all, hasVerifiedIdentity: true))
        let model = CompanionAppModel(stateStore: store, tokenStore: { throw CocoaError(.fileReadUnknown) })
        let finished = expectation(description: "Fresh cache skips networking")
        let subscription = model.$activity.dropFirst().filter { $0 == .idle }.sink { _ in finished.fulfill() }
        model.setPopoverVisible(true)
        model.setPopoverVisible(true) // Duplicate native events must not start a second request.
        await fulfillment(of: [finished], timeout: 2)
        withExtendedLifetime(subscription) {}
        XCTAssertNotNil(model.resolvedSnapshot)
        XCTAssertNil(model.message)
        model.setPopoverVisible(false)
        XCTAssertEqual(model.activity, .idle)
    }

    private func expectState(_ state: SavedHealthState, model: CompanionAppModel,
                             write: () throws -> Void) async throws {
        let changed = expectation(description: "Saved snapshot changed")
        let subscription = model.$state.dropFirst().filter { $0 == state }.prefix(1).sink { _ in changed.fulfill() }
        try write()
        await fulfillment(of: [changed], timeout: 3)
        withExtendedLifetime(subscription) {}
        XCTAssertEqual(model.state, state)
    }
}
