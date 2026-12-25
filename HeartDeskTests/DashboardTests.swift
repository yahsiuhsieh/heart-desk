import AppKit
import Combine
import Foundation
import SwiftUI
import SwiftData
import XCTest

@MainActor final class DashboardTests: XCTestCase {
    private let today = LocalDay(year: 2026, month: 11, day: 4)
    private let now = ISO8601DateFormatter().date(from: "2026-11-04T18:00:00Z")!

    func testHistoryPersistencePrecisionEmptyCorrectionAndAccountIsolation() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("history.store")
        let range = HistoryRange(start: today.adding(-2), end: today)
        do {
            let store = try DashboardHistoryStore(url: url)
            try store.commit(metric: .hrv, range: range, values: [today: 47.625], accountID: "fixture", at: now, today: today)
            try store.commit(metric: .steps, range: range, values: [today: 0], accountID: "fixture", at: now, today: today)
        }
        let store = try DashboardHistoryStore(url: url)
        let saved = try store.read(accountID: "fixture")
        XCTAssertEqual(saved.count, 3)
        XCTAssertEqual(saved.last?.value(.hrv), 47.625)
        XCTAssertEqual(saved.last?.value(.steps), 0)
        XCTAssertNil(saved.first?.value(.steps))
        XCTAssertNotNil(saved.first?.fetchedAt[.steps], "A successful empty day is not unfetched")
        XCTAssertNil(saved.first?.fetchedAt[.sleep])
        XCTAssertThrowsError(try store.read(accountID: "another-account"))
        XCTAssertThrowsError(try store.commit(metric: .hrv, range: range, accountID: "another-account", at: now, today: today))
        XCTAssertEqual(try store.read(), saved, "Rejected account writes preserve the archive")
        try store.commit(metric: .hrv, range: range, accountID: "fixture", at: now, today: today)
        XCTAssertNil(try store.read().last?.value(.hrv), "Successful corrections can remove a prior reading")
        XCTAssertEqual(try store.read().last?.value(.steps), 0, "A correction never erases another metric")
        try store.clear()
        XCTAssertTrue(try store.read().isEmpty)
    }

    func testV1MigrationPlanOpensPreviouslyCreatedHistoryWithoutDataLoss() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("history.store")
        do {
            // The original V1 release used a versioned schema without a migration plan.
            let schema = Schema(versionedSchema: DashboardHistorySchema.self)
            let config = ModelConfiguration(schema: schema, url: url, cloudKitDatabase: .none)
            let container = try ModelContainer(for: schema, configurations: [config])
            let context = ModelContext(container)
            let row = DashboardHistorySchema.DailySummary(day: today, accountID: "fixture")
            row.hrv = 47.625; row.hrvFetchedAt = now
            context.insert(row)
            try context.save()
        }
        let store = try DashboardHistoryStore(url: url)
        XCTAssertEqual(try store.boundAccountID(), "fixture")
        XCTAssertEqual(try store.read(accountID: "fixture").first?.value(.hrv), 47.625)
    }

    func testRetentionSourceLabelsAndInvalidWriteRollback() throws {
        let store = try DashboardHistoryStore(inMemory: true)
        let range = HistoryRange(start: today.adding(-370), end: today)
        try store.commit(metric: .steps, range: range, accountID: "fixture", at: now, today: today)
        let saved = try store.read()
        XCTAssertEqual(saved.count, 8)
        XCTAssertEqual(saved.first?.day, today.adding(-7))
        XCTAssertThrowsError(try store.commit(metric: .steps, range: range, values: [today: .nan], accountID: "fixture", at: now, today: today))
        XCTAssertEqual(try store.read(), saved)
        let fallback = LocalDay(year: 2026, month: 11, day: 1)
        XCTAssertEqual(fallback.adding(1).key, "2026-11-02")
        XCTAssertEqual(LocalDay.labels(from: fallback.adding(-2), through: fallback.adding(2)).count, 5)
    }

    func testHealthPanelUsesAuthorizedMetricsAndSevenDayData() throws {
        let f = try DashboardFixture(now: now); defer { f.remove() }
        let store = try DashboardHistoryStore(inMemory: true)
        try store.commit(metric: .steps, range: HistoryRange(start: today.adding(-7), end: today),
            values: [today.adding(-1): 100, today.adding(-2): 0], accountID: "fixture", at: now, today: today)
        let source = f.model(history: store)
        let panel = HealthPanelModel(source: source)
        XCTAssertEqual(panel.metrics, MetricKind.allCases)
        XCTAssertEqual(panel.days(.steps).count, 7)
        XCTAssertEqual(panel.days(.steps).compactMap(\.value).count, 2)
        let statistics = try XCTUnwrap(HealthPanelStatistics(days: panel.days(.steps)))
        XCTAssertEqual(statistics.count, 2)
        XCTAssertEqual(statistics.average, 50)
        XCTAssertEqual(statistics.minimum, 0)
        XCTAssertEqual(statistics.maximum, 100)
        XCTAssertNil(HealthPanelStatistics(days: panel.days(.hrv)))
        XCTAssertNil(panel.days(.steps)[6].stages)
        XCTAssertNil(panel.days(.steps)[6].timeRange)
        XCTAssertNil(panel.days(.steps)[0].value)
        panel.open(.steps)
        XCTAssertEqual(panel.selectedIndex, 6)
        panel.select(4)
        XCTAssertNil(panel.days(.steps)[panel.selectedIndex].value)
        panel.select(-1)
        XCTAssertEqual(panel.selectedIndex, 0)
        panel.select(7)
        XCTAssertEqual(panel.selectedIndex, 6)
        XCTAssertEqual(f.network.requests.count, 0)
    }

    func testPanelHistoryDistinguishesUnfetchedEmptyAndZeroDates() throws {
        let f = try DashboardFixture(now: now); defer { f.remove() }
        let store = try DashboardHistoryStore(inMemory: true)
        try store.commit(metric: .steps, range: HistoryRange(start: today.adding(-2), end: today.adding(-1)),
                         values: [today.adding(-1): 0], accountID: "fixture", at: now, today: today)
        try store.commit(metric: .hrv, range: HistoryRange(start: today.adding(-3), end: today.adding(-3)),
                         accountID: "fixture", at: now, today: today)
        let panel = HealthPanelModel(source: f.model(history: store))
        let days = panel.days(.steps)
        XCTAssertFalse(days[0].isFetched, "A missing row is not loaded.")
        XCTAssertFalse(days[4].isFetched, "A row fetched for another metric is not loaded.")
        XCTAssertEqual(days[4].missingText, "No data")
        XCTAssertTrue(days[5].isFetched)
        XCTAssertNil(days[5].value)
        XCTAssertEqual(days[5].missingText, "No data")
        XCTAssertTrue(days[6].isFetched)
        XCTAssertEqual(days[6].value, 0)
        XCTAssertEqual(days.filter(\.isFetched).count, 2)
        let statistics = try XCTUnwrap(HealthPanelStatistics(days: days))
        XCTAssertEqual(statistics.count, 1)
        XCTAssertEqual(statistics.average, 0)
        XCTAssertEqual(f.network.requests.count, 0)
    }

    func testHistoryFailureIsVisibleWithoutChangingCurrentReadings() async throws {
        let network = DashboardNetwork { _ in throw URLError(.notConnectedToInternet) }
        let f = try DashboardFixture(now: now, network: network); defer { f.remove() }
        let store = try DashboardHistoryStore(inMemory: true)
        let source = f.model(history: store)
        let snapshot = source.resolvedSnapshot
        do {
            try await source.history.synchronize(client: GoogleHealthClient(baseURL: URL(string: "https://health.invalid/v4")!, session: network.session),
                tokens: f.credentials, state: source.state, at: { self.now }, commit: { try $0() })
            XCTFail("The history request must fail.")
        } catch { }
        let panel = HealthPanelModel(source: source)
        XCTAssertEqual(source.history.issue, .offline)
        XCTAssertNotNil(source.history.notice)
        XCTAssertFalse(source.history.notice?.contains("Saved history is still available") == true)
        XCTAssertEqual(source.history.statusText, source.history.notice)
        XCTAssertEqual(panel.historyFooterText, "History: Offline")
        XCTAssertTrue(panel.days(.steps).allSatisfy { !$0.isFetched })
        XCTAssertEqual(source.resolvedSnapshot, snapshot)
        XCTAssertEqual(panel.scenario, .typical)
    }

    func testPanelFailureStatesKeepUpdateAgeAndDoNotInventCachedReadings() throws {
        let f = try DashboardFixture(now: now); defer { f.remove() }
        let source = f.model(history: try DashboardHistoryStore(inMemory: true))
        let panel = HealthPanelModel(source: source)
        guard case let .data(data) = Build2MockData.state(at: now.addingTimeInterval(-7200)).content else {
            return XCTFail("The fixture must contain readings.")
        }
        for (issue, scenario) in [(SyncIssue.offline, PanelScenario.offline), (.updateFailed, .updateFailed)] {
            try f.stateStore.save(source.state.replacing(content: .data(.init(snapshot: data.snapshot, lastSyncIssue: issue))))
            source.reloadHealthState()
            XCTAssertEqual(panel.scenario, scenario)
            XCTAssertEqual(panel.bannerTitle, issue.title)
            XCTAssertEqual(source.lastSuccessfulUpdate, data.snapshot.lastSuccessfulUpdate)
        }
        try f.stateStore.save(.init(content: .initialSyncFailed, permissions: .all, hasVerifiedIdentity: true))
        source.reloadHealthState()
        XCTAssertEqual(panel.scenario, .initialLoadFailed)
        XCTAssertEqual(panel.bannerTitle, "Unable to Load Data")
        XCTAssertEqual(panel.currentMissingText, "No data")
        XCTAssertNil(source.lastSuccessfulUpdate)
        var sync = SyncMetadata.initial
        sync.reconnectRequired = true
        try f.stateStore.save(source.state.replacing(sync: sync))
        source.reloadHealthState()
        XCTAssertEqual(panel.scenario, .reconnect)
        XCTAssertFalse(panel.hasReadings)
        XCTAssertEqual(panel.bannerDetail, "Open Settings to connect Google Health again.")
        XCTAssertEqual(f.network.requests.count, 0)
    }

    func testPanelDeviceHintIncludesAllAuthorizedMetrics() throws {
        let f = try DashboardFixture(now: now); defer { f.remove() }
        let source = f.model(history: try DashboardHistoryStore(inMemory: true))
        let calendar = HealthCalendar.local
        guard case let .data(data) = source.state.content else { return XCTFail("The fixture must contain readings.") }
        let snapshot = HealthSnapshot(steps: data.snapshot.steps, sleep: .noData,
            restingHeartRate: data.snapshot.restingHeartRate, hrv: data.snapshot.hrv, lastSuccessfulUpdate: now)
        try f.stateStore.save(source.state.replacing(content: .data(.init(snapshot: snapshot, lastSyncIssue: nil)),
            deviceSync: .init(lastSyncTime: calendar.startOfDay(for: now).addingTimeInterval(-1), checkedAt: now, isComplete: true)))
        source.reloadHealthState()
        XCTAssertTrue(HealthPanelModel(source: source).showsDeviceSyncHint)
        XCTAssertEqual(f.network.requests.count, 0)
    }

    func testHistoryRetentionRemovesFutureDatesWhenLocalTodayMovesBackward() throws {
        let store = try DashboardHistoryStore(inMemory: true)
        let previousToday = today.adding(1)
        try store.commit(metric: .steps, range: HistoryRange(start: previousToday.adding(-7), end: previousToday),
                         accountID: "fixture", at: now, today: previousToday)
        try store.commit(metric: .steps, range: HistoryRange(start: today.adding(-7), end: today),
                         accountID: "fixture", at: now, today: today)
        XCTAssertEqual(try store.read().map(\.day), LocalDay.labels(from: today.adding(-7), through: today))
        let movedToday = today.adding(-1)
        try store.prune(to: HistoryRange(start: movedToday.adding(-7), end: movedToday))
        XCTAssertTrue(try store.read().allSatisfy { $0.day.key <= movedToday.key })
        XCTAssertEqual(try store.read().count, 7)
    }

    func testHistoryLoadAndExportPruneLegacyStoresToBothWindowBounds() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("history.store")
        do {
            let schema = Schema(versionedSchema: DashboardHistorySchema.self)
            let config = ModelConfiguration(schema: schema, url: url, cloudKitDatabase: .none)
            let container = try ModelContainer(for: schema, configurations: [config])
            let context = ModelContext(container)
            for day in LocalDay.labels(from: today.adding(-364), through: today.adding(1)) {
                let row = DashboardHistorySchema.DailySummary(day: day, accountID: "fixture")
                row.stepsFetchedAt = now
                context.insert(row)
            }
            try context.save()
        }
        let store = try DashboardHistoryStore(url: url)
        var clock = now
        let history = DashboardHistoryModel(makeStore: { store }, now: { clock })
        history.load(accountID: "another-account")
        XCTAssertTrue(history.storageFailed)
        XCTAssertEqual(try store.read().count, 366, "Check ownership before pruning.")
        history.load(accountID: "fixture")
        XCTAssertFalse(history.storageFailed)
        XCTAssertNil(history.notice)
        XCTAssertNil(history.issue)
        XCTAssertEqual(history.days.map(\.day), LocalDay.labels(from: today.adding(-7), through: today))
        clock = now.addingTimeInterval(-86400)
        let exported = try history.exportDays()
        XCTAssertEqual(exported.count, 7)
        XCTAssertTrue(exported.allSatisfy { $0.day.key < today.key })
        XCTAssertEqual(try store.read(), exported)
    }

    func testRefreshAccountUnlinkClearsHistoryIncludingWhenAppWasClosed() async throws {
        for appWasClosed in [false, true] {
            let network = DashboardNetwork { _ in
                (400, #"{"error":{"details":[{"@type":"type.googleapis.com/google.rpc.ErrorInfo","domain":"health.googleapis.com","reason":"ACCOUNT_NOT_LINKED"}]}}"#)
            }
            let f = try DashboardFixture(now: now, network: network); defer { f.remove() }
            let store = try DashboardHistoryStore(inMemory: true)
            try store.commit(metric: .steps, range: HistoryRange(start: today, end: today),
                             values: [today: 123], accountID: "fixture", at: now, today: today)
            let runningModel = appWasClosed ? nil : f.model(history: store)
            let result = await f.engine().refresh(.manual)
            XCTAssertEqual(result.state.content, .accountNotLinked)
            XCTAssertNil(try f.tokens.load())
            let model = runningModel ?? f.model(history: store)
            model.reloadHealthState()
            XCTAssertTrue(model.history.days.isEmpty)
            XCTAssertTrue(try store.read().isEmpty)
            XCTAssertFalse(model.signOutCleanupFailed)
        }
    }

    func testUnlinkHistoryCleanupFailureRemainsVisibleAndBlocksReconnect() throws {
        let f = try DashboardFixture(now: now); defer { f.remove() }
        let source = CompanionAppModel(stateStore: f.stateStore, tokenStore: { f.tokens },
            now: { self.now }, historyStore: { throw CocoaError(.fileReadCorruptFile) })
        try f.stateStore.save(.init(content: .accountNotLinked))
        source.reloadHealthState()
        XCTAssertTrue(source.signOutCleanupFailed)
        XCTAssertTrue(source.history.storageFailed)
        XCTAssertTrue(source.message?.contains("Try Sign Out in Settings") == true)
    }

    func testFetchPlanStaysWithinWindowAndRevisitsAfterFreshnessGate() {
        let initial = HistoryFetchPlan.ranges(days: [], metric: .steps, today: today, now: now)
        XCTAssertEqual(initial.flatMap(\.days).count, 8)
        XCTAssertTrue(initial.allSatisfy { $0.days.count <= 30 })
        XCTAssertEqual(initial.first?.end, today)
        let known = initial.flatMap(\.days).map { day in
            var value = HistoryDay(day: day); value.fetchedAt[.steps] = now; return value
        }.sorted { $0.day.key < $1.day.key }
        XCTAssertTrue(HistoryFetchPlan.ranges(days: known, metric: .steps, today: today, now: now).isEmpty)
        let recent = HistoryFetchPlan.ranges(days: known, metric: .steps, today: today, now: now.addingTimeInterval(301))
        XCTAssertEqual(recent.flatMap(\.days).count, 8)
        let tomorrow = HistoryFetchPlan.ranges(days: known, metric: .steps, today: today.adding(1), now: now.addingTimeInterval(86400))
        XCTAssertEqual(tomorrow.flatMap(\.days).count, 8, "Fetch only dates within the new rolling window.")
        XCTAssertEqual(tomorrow.first?.end, today.adding(1))
        let otherMetric = HistoryFetchPlan.ranges(days: known, metric: .sleep, today: today, now: now)
        XCTAssertEqual(otherMetric.flatMap(\.days).count, 8)
        let manual = HistoryRange(start: today.adding(-60), end: today.adding(-1))
        XCTAssertEqual(HistoryFetchPlan.ranges(days: known, metric: .steps, today: today, now: now, manual: manual).flatMap(\.days).count, 8)
    }

    func testRangedHRVPreservesPrecisionAndSleepPaginatesByLocalWakeDate() async throws {
        let network = DashboardNetwork { request in
            if request.url!.path.contains("daily-heart-rate-variability") {
                return (200, #"{"dataPoints":[{"dailyHeartRateVariability":{"date":{"year":2026,"month":1,"day":2},"averageHeartRateVariabilityMilliseconds":47.625}}]}"#)
            }
            let query = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)!.queryItems ?? []
            if query.contains(where: { $0.name == "pageToken" }) { return (200, "{}") }
            return (200, #"{"nextPageToken":"page-two","dataPoints":[{"sleep":{"interval":{"startTime":"2026-01-01T14:30:00Z","endTime":"2026-01-01T22:30:00Z","startUtcOffset":"7200s","endUtcOffset":"7200s","civilEndTime":{"date":{"year":2026,"month":1,"day":2},"time":{"hours":0,"minutes":30}}},"metadata":{"mainSleep":true,"nap":false},"summary":{"minutesAsleep":"450"}}}]}"#)
        }
        let client = GoogleHealthClient(baseURL: URL(string: "https://health.invalid/v4")!, session: network.session)
        let start = LocalDay(year: 2026, month: 1, day: 2)
        let values = try await client.dailyHistory(metric: .hrv, start: start, endExclusive: start.adding(2), accessToken: "fixture")
        XCTAssertEqual(values[start], 47.625)
        let sleep = try await client.sleepHistory(start: start, endExclusive: start.adding(2), accessToken: "fixture")
        XCTAssertEqual(sleep[start]?.wakeDay, start)
        XCTAssertEqual(sleep[start]?.minutesAsleep, 450)
        XCTAssertEqual(network.requests.count, 3)
        let filters = network.requests.compactMap { URLComponents(url: $0.url!, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "filter" })?.value }
        XCTAssertTrue(filters.contains { $0.contains("civil_end_time") })
        XCTAssertTrue(filters.contains { $0.contains("2026-01-02") && $0.contains("2026-01-04") })
    }

    func testDashboardSyncUsesAllMetricsAndExistingLease() async throws {
        let f = try DashboardFixture(now: now); defer { f.remove() }
        let engine = f.engine()
        var historyCalls = 0
        engine.configureDashboard { _, _, _ in
            historyCalls += 1
            XCTAssertNil(try f.stateStore.acquireSyncLease(), "History is inside the same cross-process lease")
        }
        let result = await engine.refresh(.manual, includeHistory: true)
        XCTAssertTrue(result.didCommit)
        XCTAssertNil(result.failure)
        XCTAssertEqual(f.network.requests.count, 4)
        XCTAssertEqual(historyCalls, 1)
        _ = await engine.refresh(.launch, includeHistory: true)
        XCTAssertEqual(f.network.requests.count, 4, "Current metrics reuse the App freshness gate")
        XCTAssertEqual(historyCalls, 2, "History can check its own independent freshness")
    }

    func testHistoryFailureKeepsCurrentSnapshotAndSharesRetryAfter() async throws {
        let f = try DashboardFixture(now: now); defer { f.remove() }
        let engine = f.engine()
        engine.configureDashboard { _, _, _ in throw GoogleHealthClientError.retryable(retryAfter: 600) }
        let result = await engine.refresh(.manual, includeHistory: true)
        XCTAssertNil(result.failure)
        XCTAssertTrue(result.didCommit)
        XCTAssertEqual(result.state.sync.nextAttempt, now.addingTimeInterval(600))
        guard case let .data(data) = result.state.content else { return XCTFail("Current snapshot missing") }
        XCTAssertNil(data.lastSyncIssue, "A history-only failure is not a current-snapshot failure")
        _ = await f.engine().refresh(.launch)
        XCTAssertEqual(f.network.requests.count, 4, "The cooldown also applies to automatic refresh")
    }

    func testRefreshReplacesOldReadingsAndReusesTheCompleteSnapshot() async throws {
        let f = try DashboardFixture(now: now); defer { f.remove() }
        let old = Build2MockData.state(at: now.addingTimeInterval(-4000))
        try f.stateStore.save(f.stateStore.load().replacing(content: old.content))
        let result = await f.engine().refresh(.launch)
        XCTAssertTrue(result.didCommit)
        XCTAssertEqual(f.network.requests.count, 4)
        guard case let .data(data) = result.state.content else { return XCTFail("Expected complete snapshot") }
        XCTAssertEqual(data.snapshot.sleep, .noData, "Empty API results replace old values")
        XCTAssertEqual(data.snapshot.restingHeartRate, .noData)
        XCTAssertEqual(data.snapshot.hrv, .noData)
        XCTAssertEqual(data.snapshot.lastSuccessfulUpdate, now)
        XCTAssertNil(result.state.sync.needsFullSnapshot)
        let app = f.engine()
        app.configureDashboard { _, _, _ in }
        _ = await app.refresh(.launch)
        XCTAssertEqual(f.network.requests.count, 4, "A new sync engine reuses the complete snapshot")
    }

    func testLegacyPartialSnapshotRequiresFullRefreshAndSurvivesOfflineFailure() async throws {
        let f = try DashboardFixture(now: now); defer { f.remove() }
        var legacy = SyncMetadata.initial
        legacy.needsFullSnapshot = true
        try f.stateStore.update { $0 = $0.replacing(sync: legacy) }
        f.network.handler = { _ in throw URLError(.timedOut) }
        let failed = await f.engine().refresh(.launch)
        XCTAssertEqual(failed.failure, .offline, "A fresh legacy timestamp cannot suppress the full fetch")
        XCTAssertEqual(failed.state.sync.needsFullSnapshot, legacy.needsFullSnapshot)
        var retry = failed.state.sync
        retry.nextAttempt = nil // Elapse the fixture cooldown without changing the snapshot.
        try f.stateStore.update { $0 = $0.replacing(sync: retry) }
        f.network.handler = { _ in (200, "{}") }
        let recovered = await f.engine().refresh(.launch)
        XCTAssertTrue(recovered.didCommit)
        XCTAssertEqual(f.network.requests.count, 5)
        XCTAssertNil(recovered.state.sync.needsFullSnapshot)
    }

    func testHistoryImportIsBoundedAndRejectsWritesAfterReset() async throws {
        let f = try DashboardFixture(now: now); defer { f.remove() }
        let store = try DashboardHistoryStore(inMemory: true)
        let history = DashboardHistoryModel(makeStore: { store }, now: { self.now })
        var commits = 0
        try await history.synchronize(client: GoogleHealthClient(baseURL: URL(string: "https://health.invalid/v4")!, session: f.network.session),
            tokens: f.credentials, state: f.stateStore.load(), at: { self.now }) { write in commits += 1; try write() }
        XCTAssertEqual(history.days.count, 8)
        XCTAssertEqual(commits, 4, "Four metrics, one bounded range each; no per-day requests")
        XCTAssertEqual(f.network.requests.count, 4)
        let prior = history.days
        do {
            history.manualRange = HistoryRange(start: today.adding(-7), end: today.adding(-1))
            try await history.synchronize(client: GoogleHealthClient(baseURL: URL(string: "https://health.invalid/v4")!, session: f.network.session),
                tokens: f.credentials, state: f.stateStore.load(), at: { self.now }) { _ in throw CancellationError() }
            XCTFail("Stale writes should cancel")
        } catch is CancellationError { }
        XCTAssertEqual(try store.read(accountID: "fixture"), prior)
        XCTAssertFalse(history.isSyncing)
    }

    func testOfflineHistoryExportAllowlistAndSignOut() async throws {
        let f = try DashboardFixture(now: now); defer { f.remove() }
        let store = try DashboardHistoryStore(inMemory: true)
        try store.commit(metric: .hrv, range: HistoryRange(start: today, end: today), values: [today: 47.625], accountID: "fixture", at: now, today: today)
        let model = f.model(history: store)
        var bytes: Data?
        model.exportMyData(chooseDestination: { f.directory.appendingPathComponent("export.json") }, write: { data, _ in bytes = data })
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(bytes)) as? [String: Any])
        XCTAssertEqual(json["formatVersion"] as? Int, 2)
        let history = try XCTUnwrap(json["history"] as? [[String: Any]])
        XCTAssertEqual(history.first?["hrv"] as? Double, 47.625)
        XCTAssertEqual(history.first?["sourceDate"] as? String, today.key)
        XCTAssertEqual(Set(history.first!.keys), ["sourceDate", "hrv"])
        XCTAssertEqual(f.network.requests.count, 0)
        let text = String(decoding: try XCTUnwrap(bytes), as: UTF8.self)
        for forbidden in ["accountID", "fetchedAt", "connectionID", "refreshToken"] { XCTAssertFalse(text.contains(forbidden)) }
        await model.signOut()
        XCTAssertTrue(try store.read().isEmpty)
        XCTAssertFalse(model.signOutCleanupFailed)
        XCTAssertNil(try f.tokens.load())
        XCTAssertEqual(model.state.content, .unconnected)
    }

    func testHealthAndSettingsOpening() throws {
        let f = try DashboardFixture(now: now); defer { f.remove() }
        let model = f.model(history: try DashboardHistoryStore(inMemory: true))
        let lifecycle = AppLifecycle(model: model, isLoginLaunch: { false })
        var openings = 0
        var dismissals = 0
        lifecycle.statusDidAppear(open: { openings += 1 }, dismiss: { dismissals += 1 })
        XCTAssertEqual(dismissals, 1, "A connected launch dismisses restored Settings.")
        lifecycle.openStatusWindow()
        XCTAssertEqual(openings, 1)
        lifecycle.openDashboard()
        XCTAssertEqual(openings, 1, "The connected health route does not open Settings.")

        let unconnected = AppLifecycle(model: CompanionAppModel(stateStore: nil), isLoginLaunch: { false })
        unconnected.statusDidAppear(open: { openings += 1 }, dismiss: { dismissals += 1 })
        unconnected.openDashboard()
        XCTAssertEqual(openings, 2, "The health route opens Settings before setup.")
        XCTAssertEqual(dismissals, 1)
    }

    func testVerifiedReconnectKeepsSameAccountHistoryAndAccountSwitchClearsIt() async throws {
        for owner in ["fixture", "another-fixture"] {
            let network = DashboardNetwork { request in
                if request.url!.path.hasSuffix("/identity") { return (200, "{\"healthUserId\":\"\(owner)\"}") }
                return (200, "{}")
            }
            let f = try DashboardFixture(now: now, network: network); defer { f.remove() }
            let store = try DashboardHistoryStore(inMemory: true)
            let oldDay = today.adding(-3)
            try store.commit(metric: .hrv, range: HistoryRange(start: oldDay, end: oldDay),
                             values: [oldDay: 47.625], accountID: "fixture", at: now, today: today)
            let model = CompanionAppModel(stateStore: f.stateStore, tokenStore: { f.tokens }, configuration: { .init(clientID: "fixture") },
                session: network.session, authorize: { _ in f.credentials }, now: { self.now }, historyStore: { store })
            model.startConnection()
            for _ in 0..<2000 {
                if model.activity == .idle { break }
                try await Task.sleep(for: .milliseconds(5))
            }
            XCTAssertEqual(model.activity, .idle)
            XCTAssertFalse(model.signOutCleanupFailed)
            XCTAssertEqual(try f.tokens.load()?.healthUserID, owner)
            let saved = try store.read(accountID: owner)
            XCTAssertEqual(saved.first(where: { $0.day == oldDay })?.value(.hrv), owner == "fixture" ? 47.625 : nil)
        }
    }

    func testHistoryCleanupFailureStillClearsCredentialsAndSnapshotAndBlocksExport() async throws {
        let f = try DashboardFixture(now: now); defer { f.remove() }
        let model = CompanionAppModel(stateStore: f.stateStore, tokenStore: { f.tokens }, configuration: { .init(clientID: "fixture") },
            session: f.network.session, now: { self.now },
            historyStore: { throw CocoaError(.fileReadCorruptFile) })
        model.exportMyData(chooseDestination: { XCTFail("Corrupt history cannot produce a partial successful export"); return nil })
        XCTAssertTrue(model.exportNotice?.contains("could not be read") == true)
        await model.signOut()
        XCTAssertTrue(model.signOutCleanupFailed)
        XCTAssertNil(try f.tokens.load())
        XCTAssertEqual(f.stateStore.load().content, .unconnected)
        XCTAssertFalse(model.canRefresh)
    }

    func testCorruptHistoryIsKeptOnLoadAndRemovedOnSignOutThenReconnects() async throws {
        let network = DashboardNetwork { request in
            request.url!.path.hasSuffix("/identity") ? (200, #"{"healthUserId":"fixture"}"#) : (200, "{}")
        }
        let f = try DashboardFixture(now: now, network: network); defer { f.remove() }
        let url = f.directory.appendingPathComponent("history.store")
        let corrupt = Data("not a sqlite database".utf8)
        try corrupt.write(to: url)
        let unrelated = f.directory.appendingPathComponent("export.json")
        try Data("user-managed export".utf8).write(to: unrelated)
        let model = CompanionAppModel(stateStore: f.stateStore, tokenStore: { f.tokens }, configuration: { .init(clientID: "fixture") },
            session: network.session, authorize: { _ in f.credentials }, now: { self.now },
            historyStore: { try DashboardHistoryStore(url: url) },
            removeHistoryStore: { try DashboardHistoryStore.removeStore(at: url) })
        XCTAssertTrue(model.history.storageFailed)
        XCTAssertEqual(try Data(contentsOf: url), corrupt, "Loading must not silently erase corruption")
        for suffix in ["-wal", "-shm"] { try Data().write(to: URL(fileURLWithPath: url.path + suffix)) }
        await model.signOut()
        XCTAssertFalse(model.signOutCleanupFailed)
        XCTAssertNil(try f.tokens.load())
        for suffix in ["", "-wal", "-shm"] { XCTAssertFalse(FileManager.default.fileExists(atPath: url.path + suffix)) }
        XCTAssertTrue(FileManager.default.fileExists(atPath: unrelated.path))
        model.startConnection()
        for _ in 0..<2000 {
            if model.activity == .idle { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertEqual(model.activity, .idle)
        XCTAssertTrue(model.isConnected)
        XCTAssertFalse(model.history.storageFailed)
        XCTAssertEqual(try f.tokens.load()?.healthUserID, "fixture")
    }

    func testHistoryRemovalFailureIsSpecificAndRetryable() async throws {
        let network = DashboardNetwork { request in
            request.url!.path.hasSuffix("/identity") ? (200, #"{"healthUserId":"fixture"}"#) : (200, "{}")
        }
        let f = try DashboardFixture(now: now, network: network); defer { f.remove() }
        var removalFails = true
        let model = CompanionAppModel(stateStore: f.stateStore, tokenStore: { f.tokens }, configuration: { .init(clientID: "fixture") },
            session: network.session, authorize: { _ in f.credentials }, now: { self.now },
            historyStore: { throw CocoaError(.fileReadCorruptFile) },
            removeHistoryStore: { if removalFails { throw CocoaError(.fileWriteNoPermission) } })
        model.startConnection()
        for _ in 0..<2000 {
            if model.activity == .idle { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertTrue(model.signOutCleanupFailed)
        XCTAssertTrue(model.message?.contains("Saved history could not be removed") == true)
        await model.signOut()
        XCTAssertTrue(model.signOutCleanupFailed)
        XCTAssertNil(try f.tokens.load(), "A history removal failure must not block independent credential cleanup")
        XCTAssertEqual(f.stateStore.load().content, .unconnected)
        removalFails = false
        await model.signOut()
        XCTAssertFalse(model.signOutCleanupFailed)
    }

    func testHistoryOwnerSurvivesSnapshotLossButUnlinkAndAccountSwitchClearIt() async throws {
        for owner in ["fixture", "other-fixture"] {
            for lostState in [HealthStateContent.unconnected, .accountNotLinked] {
                let network = DashboardNetwork { request in
                    request.url!.path.hasSuffix("/identity") ? (200, "{\"healthUserId\":\"\(owner)\"}") : (200, "{}")
                }
                let f = try DashboardFixture(now: now, network: network); defer { f.remove() }
                let store = try DashboardHistoryStore(inMemory: true)
                let oldDay = today.adding(-3)
                try store.commit(metric: .hrv, range: .init(start: oldDay, end: oldDay), values: [oldDay: 47.625],
                                 accountID: "fixture", at: now, today: today)
                try f.stateStore.save(.init(content: lostState))
                try f.tokens.clear()
                let model = CompanionAppModel(stateStore: f.stateStore, tokenStore: { f.tokens }, configuration: { .init(clientID: "fixture") },
                    session: network.session, authorize: { _ in f.credentials }, now: { self.now }, historyStore: { store })
                model.startConnection()
                for _ in 0..<2000 {
                    if model.activity == .idle { break }
                    try await Task.sleep(for: .milliseconds(5))
                }
                XCTAssertEqual(model.activity, .idle)
                XCTAssertFalse(model.signOutCleanupFailed)
                let saved = try store.read(accountID: owner)
                let preservesHistory = owner == "fixture" && lostState != .accountNotLinked
                XCTAssertEqual(saved.first(where: { $0.day == oldDay })?.value(.hrv), preservesHistory ? 47.625 : nil)
            }
        }
    }

    func testExternalConnectionResetCannotCommitAnInFlightHistoryBatch() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let stateStore = HealthStateStore(containerURL: directory)
        let memory = DashboardMemory()
        let tokens = OAuthTokenStore(read: { memory.read() }, write: { memory.write($0) }, delete: { memory.write(nil) })
        try tokens.save(.init(accessToken: "fixture", refreshToken: "fixture", accessTokenExpiration: .distantFuture,
            refreshTokenExpiration: nil, grantedScopes: [GoogleHealthScope.activity], healthUserID: "fixture"))
        let sample = Build2MockData.state(at: now)
        try stateStore.save(.init(content: sample.content,
                              permissions: MetricPermissions([.steps]), hasVerifiedIdentity: true))
        let network = DashboardNetwork { request in
            if let data = request.httpBody,
               let body = try JSONSerialization.jsonObject(with: data) as? [String: Any],
               let range = body["range"] as? [String: Any], let start = range["start"] as? [String: Any],
               let date = start["date"] as? [String: Int], date["day"] != 4 || date["month"] != 11 {
                try stateStore.clear(removingTokens: {})
            }
            return (200, "{}")
        }
        let history = try DashboardHistoryStore(inMemory: true)
        let model = CompanionAppModel(stateStore: stateStore, tokenStore: { tokens }, configuration: { .init(clientID: "fixture") },
            session: network.session, now: { self.now }, historyStore: { history })
        model.refreshDashboard()
        for _ in 0..<1000 {
            if model.activity == .idle { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertEqual(model.activity, .idle)
        XCTAssertEqual(stateStore.load().content, .unconnected, "The fixture must actually reset the saved connection")
        XCTAssertEqual(model.state.content, .unconnected)
        XCTAssertTrue(try history.read().isEmpty)
        XCTAssertEqual(network.requests.count, 2, "One current request, then the cancelled historical batch")
    }

    func testHistoricalPaginationLoopIsRejected() async throws {
        let network = DashboardNetwork { _ in (200, #"{"nextPageToken":"repeated"}"#) }
        let client = GoogleHealthClient(baseURL: URL(string: "https://health.invalid/v4")!, session: network.session)
        do {
            _ = try await client.sleepHistory(start: today.adding(-7), endExclusive: today, accessToken: "fixture")
            XCTFail("Repeated pagination cannot be treated as a successful empty range")
        } catch { XCTAssertEqual(error as? GoogleHealthClientError, .invalidResponse) }
        XCTAssertEqual(network.requests.count, 2)
    }

    func testHidingTodayChartDoesNotCancelQueuedHistory() async throws {
        let f = try DashboardFixture(now: now); defer { f.remove() }
        let engine = f.engine()
        f.network.handler = { request in
            if request.url!.path.contains("/heart-rate/") {
                Task { @MainActor in engine.setHeartRateChartEnabled(false) }
                Thread.sleep(forTimeInterval: 0.05)
            }
            return (200, "{}")
        }
        var historyCalls = 0
        engine.configureDashboard { _, _, _ in historyCalls += 1 }
        let result = await engine.refresh(.manual, includeHeartRate: true, includeHistory: true)
        XCTAssertTrue(result.didCommit)
        XCTAssertNil(result.failure)
        XCTAssertNil(result.state.heartRateChart)
        XCTAssertEqual(historyCalls, 1)
        XCTAssertEqual(f.network.requests.count, 5)
    }

    func testManualHistoryRangeSurvivesOneTokenRecovery() async throws {
        let f = try DashboardFixture(now: now); defer { f.remove() }
        let network = f.network
        network.handler = { _ in network.requests.count == 5 ? (401, "{}") : (200, "{}") }
        let store = try DashboardHistoryStore(inMemory: true)
        let history = DashboardHistoryModel(makeStore: { store }, now: { self.now })
        let requested = HistoryRange(start: today.adding(-120), end: today.adding(-61))
        history.manualRange = requested
        let engine = HealthSync(store: f.stateStore, tokenStore: { f.tokens }, configuration: { .init(clientID: "fixture") },
            session: network.session, now: { self.now }, renew: { _, tokens in tokens })
        engine.configureDashboard { client, tokens, state in
            try await history.synchronize(client: client, tokens: tokens, state: state, at: { self.now }) { try $0() }
        }
        let result = await engine.refresh(.manual, includeHistory: true)
        XCTAssertNil(result.failure)
        XCTAssertNil(history.manualRange)
        XCTAssertEqual(history.days.count, 8)
        XCTAssertEqual(history.days.first?.day, today.adding(-7))
        XCTAssertEqual(history.days.last?.day, today)
        XCTAssertEqual(network.requests.count, 9)
    }

    func testNativeStatusItemShowsAndResizesHealthPanel() async throws {
        let app = NSApplication.shared
        try XCTSkipIf(NSScreen.main == nil, "This test requires a Mac display.")
        let fixture = try DashboardFixture(now: now)
        defer { fixture.remove() }
        let store = try DashboardHistoryStore(inMemory: true)
        let yesterday = today.adding(-1)
        let metrics: [MetricKind] = [.steps, .restingHeartRate, .hrv]
        try store.commit(metric: .steps, range: HistoryRange(start: yesterday, end: yesterday),
                         values: [yesterday: 60], accountID: "fixture", at: now, today: today)
        let dailyReadings = Dictionary(uniqueKeysWithValues: [62, 57, 61, 59, 64, 60, 58].enumerated().map { index, value in
            (today.adding(index - 7), Double(value))
        })
        let week = HistoryRange(start: today.adding(-7), end: yesterday)
        for metric in [MetricKind.restingHeartRate, .hrv] {
            try store.commit(metric: metric, range: week, values: dailyReadings, accountID: "fixture", at: now, today: today)
        }
        try fixture.stateStore.save(fixture.stateStore.load().replacing(heartRateChart: .init(lastSuccessfulUpdate: now)))
        let source = fixture.model(history: store, heartRateChartEnabled: true)
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        let controller = HealthPanelController(source: source, statusItem: item, settings: {
            XCTFail("A connected status item must open the health panel.")
        })
        defer {
            controller.close()
            NSStatusBar.system.removeStatusItem(item)
        }

        let panel = controller.panel
        let button = try XCTUnwrap(item.button)
        let action = try XCTUnwrap(button.action)
        app.deactivate()
        for _ in 0..<60 {
            if !app.isActive { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertFalse(app.isActive)
        let foregroundPID = try XCTUnwrap(NSWorkspace.shared.frontmostApplication).processIdentifier
        XCTAssertTrue(app.sendAction(action, to: button.target, from: button))
        for _ in 0..<60 {
            if panel.isVisible { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        let host = try XCTUnwrap(panel.contentViewController as? NSHostingController<HealthPanelView>)
        let panelWindow = panel
        XCTAssertTrue(panelWindow.styleMask.contains(.nonactivatingPanel))
        XCTAssertTrue(panelWindow.collectionBehavior.contains(.canJoinAllApplications))
        XCTAssertTrue(panelWindow.collectionBehavior.contains(.fullScreenAuxiliary))
        XCTAssertTrue(panelWindow.collectionBehavior.contains(.canJoinAllSpaces))
        XCTAssertNil(panelWindow.parent)
        XCTAssertTrue(panelWindow.isOnActiveSpace)
        func waitForHeight(_ predicate: (CGFloat) -> Bool) async throws {
            var previousSize: NSSize?
            var stableSamples = 0
            for _ in 0..<60 {
                let size = panel.frame.size
                stableSamples = size == previousSize ? stableSamples + 1 : 0
                if predicate(size.height), host.view.bounds.size == size, stableSamples >= 5 { return }
                previousSize = size
                try await Task.sleep(for: .milliseconds(20))
            }
            XCTFail("The panel did not reach the expected height. Current height: \(panel.frame.size.height).")
        }

        let screenHeight = try XCTUnwrap(button.window?.screen ?? NSScreen.main).visibleFrame.height
        try await waitForHeight { $0 < 500 || screenHeight < 548 }
        let overview = host.view.convert(host.view.bounds, to: nil)
        XCTAssertTrue(panel.isVisible)
        XCTAssertEqual(overview.minX, 0)
        XCTAssertEqual(overview.minY, 0)
        XCTAssertEqual(overview.size, panel.frame.size)
        XCTAssertEqual(overview.width, 340)
        let onScreenWindows = try XCTUnwrap(CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID)
            as? [[String: Any]])
        XCTAssertTrue(onScreenWindows.contains { ($0[kCGWindowNumber as String] as? Int) == panel.windowNumber },
                      "The panel must appear in the list of windows on the current screen.")
        XCTAssertEqual(NSWorkspace.shared.frontmostApplication?.processIdentifier, foregroundPID)

        var detailHeights: [MetricKind: CGFloat] = [:]
        for metric in metrics {
            host.rootView.model.open(metric, animated: true)
            XCTAssertEqual(panel.frame.size, overview.size, "The old page must keep its height until the detail lays out.")
            if screenHeight >= 548 { try await waitForHeight { $0 < overview.height } }
            let detail = host.view.convert(host.view.bounds, to: nil)
            detailHeights[metric] = detail.height
            XCTAssertEqual(detail.origin, overview.origin)
            XCTAssertEqual(detail.size, panel.frame.size)
            XCTAssertNil(panelWindow.parent)
            XCTAssertTrue(panelWindow.isOnActiveSpace)
            if metric == .steps, detail.height > 330 {
                let window = try XCTUnwrap(host.view.window)
                window.makeKey()
                let y: CGFloat = host.view.isFlipped ? 272 : host.view.bounds.height - 272
                let point = host.view.convert(NSPoint(x: 170, y: y), to: nil)
                host.rootView.model.select(6)
                for type: NSEvent.EventType in [.leftMouseDown, .leftMouseUp] {
                    let event = try XCTUnwrap(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                        timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                        context: nil, eventNumber: 0, clickCount: 1, pressure: type == .leftMouseDown ? 1 : 0))
                    window.sendEvent(event)
                }
                try await Task.sleep(for: .milliseconds(40))
                XCTAssertLessThan(host.rootView.model.selectedIndex, 6)
                XCTAssertNil(host.rootView.model.days(.steps)[host.rootView.model.selectedIndex].value)

                func pressKey(_ characters: String, code: UInt16) throws {
                    let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                        timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                        context: nil, characters: characters, charactersIgnoringModifiers: characters,
                        isARepeat: false, keyCode: code))
                    window.sendEvent(event)
                }
                host.rootView.model.select(6)
                for _ in 0..<6 {
                    try pressKey("\t", code: 48)
                    try pressKey("\u{F702}", code: 123)
                    if host.rootView.model.selectedIndex == 5 { break }
                }
                XCTAssertEqual(host.rootView.model.selectedIndex, 5)
                try pressKey("\u{F703}", code: 124)
                XCTAssertEqual(host.rootView.model.selectedIndex, 6)
            }
            host.rootView.model.returnToOverview(animated: true)
            try await waitForHeight { $0 == overview.height }
        }
        XCTAssertEqual(detailHeights[.restingHeartRate], detailHeights[.hrv])
        XCTAssertEqual(NSWorkspace.shared.frontmostApplication?.processIdentifier, foregroundPID)

        source.setHeartRateChartEnabled(false)
        if screenHeight >= 548 { try await waitForHeight { $0 < overview.height } }
        let compactOverview = host.view.convert(host.view.bounds, to: nil)
        host.rootView.model.open(.steps, animated: true)
        try await Task.sleep(for: .milliseconds(40))
        host.rootView.model.returnToOverview(animated: true)
        try await Task.sleep(for: .milliseconds(40))
        host.rootView.model.open(.hrv, animated: true)
        try await Task.sleep(for: .milliseconds(40))
        XCTAssertTrue(app.sendAction(action, to: button.target, from: button))
        XCTAssertFalse(panel.isVisible)
        XCTAssertTrue(app.sendAction(action, to: button.target, from: button))
        XCTAssertTrue(panel.isVisible)
        XCTAssertNil(host.rootView.model.detail)
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(host.view.convert(host.view.bounds, to: nil), compactOverview)

        panel.cancelOperation(nil)
        XCTAssertFalse(panel.isVisible)
        controller.open()
        XCTAssertTrue(panel.isVisible)
        panel.resignKey()
        XCTAssertFalse(panel.isVisible)
        controller.open()
        XCTAssertTrue(panel.isVisible)
        NotificationCenter.default.post(name: NSApplication.didResignActiveNotification, object: app)
        XCTAssertFalse(panel.isVisible)
        controller.open()
        XCTAssertTrue(panel.isVisible)
        NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.activeSpaceDidChangeNotification, object: nil)
        XCTAssertFalse(panel.isVisible)
        controller.open()
        XCTAssertTrue(panel.isVisible)
        if let foreground = NSWorkspace.shared.frontmostApplication,
           foreground.processIdentifier != ProcessInfo.processInfo.processIdentifier {
            NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.didActivateApplicationNotification,
                object: nil, userInfo: [NSWorkspace.applicationUserInfoKey: foreground])
            XCTAssertFalse(panel.isVisible)
        }
    }

    func testNativeHealthPanelRendersWithoutLiveRequests() async throws {
        let f = try DashboardFixture(now: now); defer { f.remove() }
        let store = try DashboardHistoryStore(inMemory: true)
        for offset in 1...7 {
            let day = today.adding(-offset)
            if case let .data(data) = f.stateStore.load().content, case let .value(base) = data.snapshot.sleep {
                let shift = Double(-offset) * 86400
                let sleep = SleepSession(minutesAsleep: base.minutesAsleep,
                    start: ZonedInstant(instant: base.start.instant.addingTimeInterval(shift), utcOffsetSeconds: base.start.utcOffsetSeconds),
                    end: ZonedInstant(instant: base.end.instant.addingTimeInterval(shift), utcOffsetSeconds: base.end.utcOffsetSeconds), stages: base.stages)
                try store.commit(metric: .sleep, range: HistoryRange(start: day, end: day), sleeps: [day: sleep], accountID: "fixture", at: now, today: today)
            }
            for metric in [MetricKind.steps, .restingHeartRate, .hrv] {
                if metric == .steps && offset == 3 { continue }
                let value = metric == .steps ? (offset == 5 ? 0 : Double(offset * 1200)) : Double(55 + offset)
                try store.commit(metric: metric, range: HistoryRange(start: day, end: day), values: [day: value], accountID: "fixture", at: now, today: today)
            }
        }
        let snapshot = f.stateStore.load()
        let start = HealthCalendar.local.startOfDay(for: now).addingTimeInterval(7 * 3600)
        let intervals = (0..<14).filter { $0 != 6 }.map { (index: Int) -> HeartRateInterval in
            HeartRateInterval(start: start.addingTimeInterval(Double(index * 300)),
                end: start.addingTimeInterval(Double((index + 1) * 300)),
                average: 61 + Double(index % 5) * 6, minimum: 55, maximum: 98)
        }
        let reading = HeartRateDay(day: today, timeZoneIdentifier: HealthCalendar.local.timeZone.identifier, intervals: intervals)
        try f.stateStore.save(snapshot.replacing(heartRateChart: .init(reading: reading, lastSuccessfulUpdate: now)))
        let source = CompanionAppModel(stateStore: f.stateStore, tokenStore: { f.tokens }, configuration: { .init(clientID: "fixture") }, session: f.network.session, now: { self.now }, heartRateChartEnabled: true, historyStore: { store })
        let output = URL(fileURLWithPath: "/tmp/heartdesk-production-panel-renders", isDirectory: true)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        let suite = "HeartDeskTests.SettingsPreview.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let preferences = AppPreferences(defaults: defaults, status: { .notRegistered })

        func capture<Content: View>(_ content: Content, width: CGFloat, height: CGFloat,
                                    name: String, dark: Bool, fittedHeight: (() -> CGFloat?)? = nil) async throws {
            let view = NSHostingView(rootView: content.frame(width: width, height: height))
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: height),
                                  styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            window.contentView = view
            defer {
                window.contentView = nil
                window.close()
            }
            window.setFrameOrigin(NSPoint(x: -10000, y: -10000))
            window.orderBack(nil)
            view.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(100))
            if let fittedHeight {
                let measured = ceil(try XCTUnwrap(fittedHeight()))
                window.setContentSize(NSSize(width: width, height: measured))
                view.rootView = content.frame(width: width, height: measured)
                view.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(100))
            }
            let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: bitmap)
            let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
            try png.write(to: output.appendingPathComponent("\(name)-\(dark ? "dark" : "light").png"))
        }

        for dark in [false, true] {
            let variants: [(MetricKind?, Bool)] = [(nil, false)] + MetricKind.allCases.map { ($0, false) } + [(nil, true)]
            for (metric, compact) in variants {
                let panel = HealthPanelModel(source: source)
                if let metric { panel.open(metric, animated: true) }
                var height: CGFloat?
                var animatesHeight: Bool?
                let view = HealthPanelView(model: panel, onContentHeightChange: { _, measured, animated in
                    height = measured
                    animatesHeight = animated
                })
                try await capture(view, width: 340, height: compact ? 440 : 560,
                                  name: compact ? "compact" : metric?.rawValue ?? "overview", dark: dark,
                                  fittedHeight: compact ? nil : { height })
                XCTAssertEqual(animatesHeight, metric != nil && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
            }
            try await capture(CompanionAppView(model: source, preferences: preferences),
                              width: 500, height: 460, name: "settings-connected", dark: dark)
        }

        if case let .data(data) = snapshot.content, case let .value(base) = data.snapshot.sleep {
            let processing = SleepSession(minutesAsleep: base.minutesAsleep, start: base.start, end: base.end, stages: .processing)
            for (name, sleep) in [("sleep-processing", MetricState.value(processing)), ("sleep-no-session", .noData)] {
                let readings = HealthSnapshot(steps: data.snapshot.steps, sleep: sleep,
                    restingHeartRate: data.snapshot.restingHeartRate, hrv: data.snapshot.hrv,
                    lastSuccessfulUpdate: data.snapshot.lastSuccessfulUpdate)
                try f.stateStore.save(snapshot.replacing(content: .data(.init(snapshot: readings, lastSyncIssue: nil))))
                source.reloadHealthState()
                var height: CGFloat?
                let view = HealthPanelView(model: HealthPanelModel(source: source), onContentHeightChange: { _, measured, _ in
                    height = measured
                })
                try await capture(view, width: 340, height: 560, name: name, dark: false, fittedHeight: { height })
            }
        } else {
            XCTFail("The fixture must contain a sleep session.")
        }

        guard case let .data(data) = snapshot.content else { return XCTFail("The fixture must contain readings.") }
        var reconnect = SyncMetadata.initial
        reconnect.reconnectRequired = true
        let missing = HealthSnapshot(steps: .noData, sleep: data.snapshot.sleep,
            restingHeartRate: data.snapshot.restingHeartRate, hrv: data.snapshot.hrv, lastSuccessfulUpdate: now)
        let states: [(String, SavedHealthState)] = [
            ("offline", snapshot.replacing(content: .data(.init(snapshot: data.snapshot, lastSyncIssue: .offline)))),
            ("update-failed", snapshot.replacing(content: .data(.init(snapshot: data.snapshot, lastSyncIssue: .updateFailed)))),
            ("initial-load-failed", snapshot.replacing(content: .initialSyncFailed)),
            ("reconnect-empty", snapshot.replacing(content: .initialSyncFailed, sync: reconnect)),
            ("device-sync-hint", snapshot.replacing(content: .data(.init(snapshot: missing, lastSyncIssue: nil)),
                deviceSync: .init(lastSyncTime: HealthCalendar.local.startOfDay(for: now).addingTimeInterval(-1),
                                  checkedAt: now, isComplete: true)))
        ]
        for (name, state) in states {
            try f.stateStore.save(state)
            source.reloadHealthState()
            for dark in [false, true] {
                var height: CGFloat?
                let view = HealthPanelView(model: HealthPanelModel(source: source), onContentHeightChange: { _, measured, _ in
                    height = measured
                })
                try await capture(view, width: 340, height: 560, name: name, dark: dark, fittedHeight: { height })
            }
        }
        try f.stateStore.save(snapshot)
        source.reloadHealthState()
        let failedNetwork = DashboardNetwork { _ in throw URLError(.notConnectedToInternet) }
        do {
            try await source.history.synchronize(client: GoogleHealthClient(baseURL: URL(string: "https://health.invalid/v4")!, session: failedNetwork.session),
                tokens: f.credentials, state: source.state, at: { self.now }, commit: { try $0() })
            XCTFail("The history request must fail.")
        } catch { }
        for dark in [false, true] {
            for detail in [false, true] {
                let panel = HealthPanelModel(source: source)
                if detail { panel.open(.steps); panel.select(4) }
                var height: CGFloat?
                let view = HealthPanelView(model: panel, onContentHeightChange: { _, measured, _ in height = measured })
                try await capture(view, width: 340, height: 560, name: detail ? "history-offline-detail" : "history-offline",
                                  dark: dark, fittedHeight: { height })
            }
        }
        let emptyDay = today.adding(-3)
        try store.commit(metric: .steps, range: .init(start: emptyDay, end: emptyDay),
                         accountID: "fixture", at: now, today: today)
        source.history.reload()
        for dark in [false, true] {
            let panel = HealthPanelModel(source: source)
            panel.open(.steps)
            panel.select(4)
            var height: CGFloat?
            let view = HealthPanelView(model: panel, onContentHeightChange: { _, measured, _ in height = measured })
            try await capture(view, width: 340, height: 560, name: "history-known-empty", dark: dark, fittedHeight: { height })
        }
        for dark in [false, true] {
            let disconnected = CompanionAppModel(stateStore: HealthStateStore(containerURL:
                f.directory.appendingPathComponent("unconnected")))
            try await capture(CompanionAppView(model: disconnected, preferences: preferences), width: 380, height: 300,
                              name: "settings-unconnected-compact", dark: dark)
        }
        XCTAssertEqual(f.network.requests.count, 0)
    }

}

@MainActor private final class DashboardFixture {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let stateStore: HealthStateStore
    let memory = DashboardMemory()
    let network: DashboardNetwork
    let now: Date
    var credentials: OAuthTokenSet {
        .init(accessToken: "fixture", refreshToken: "fixture", accessTokenExpiration: .distantFuture,
              refreshTokenExpiration: nil, grantedScopes: [GoogleHealthScope.activity, GoogleHealthScope.sleep, GoogleHealthScope.healthMetrics], healthUserID: "fixture")
    }
    var tokens: OAuthTokenStore { OAuthTokenStore(read: { self.memory.read() }, write: { self.memory.write($0) }, delete: { self.memory.write(nil) }) }
    init(now: Date, network: DashboardNetwork = DashboardNetwork { _ in (200, "{}") }) throws {
        self.now = now
        self.network = network
        stateStore = HealthStateStore(containerURL: directory)
        try tokens.save(credentials)
        let sample = Build2MockData.state(at: now)
        try stateStore.save(.init(content: sample.content, permissions: .all, hasVerifiedIdentity: true))
    }
    func engine() -> HealthSync {
        HealthSync(store: stateStore, tokenStore: { self.tokens }, configuration: { .init(clientID: "fixture") }, session: network.session, now: { self.now }, jitter: { 0 })
    }
    func model(history: DashboardHistoryStore, heartRateChartEnabled: Bool = false) -> CompanionAppModel {
        CompanionAppModel(stateStore: stateStore, tokenStore: { self.tokens }, configuration: { .init(clientID: "fixture") }, session: network.session, now: { self.now }, heartRateChartEnabled: heartRateChartEnabled, historyStore: { history })
    }
    func remove() { try? FileManager.default.removeItem(at: directory) }
}

private final class DashboardMemory: @unchecked Sendable {
    private let lock = NSLock()
    private var data: Data?
    func read() -> Data? { lock.withLock { data } }
    func write(_ value: Data?) { lock.withLock { data = value } }
}

private final class DashboardNetwork: @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [URLRequest] = []
    private var storedHandler: @Sendable (URLRequest) throws -> (Int, String)
    var handler: @Sendable (URLRequest) throws -> (Int, String) {
        get { lock.withLock { storedHandler } }
        set { lock.withLock { storedHandler = newValue } }
    }
    let id = UUID().uuidString
    lazy var session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [DashboardProtocol.self]
        config.httpAdditionalHeaders = ["X-Dashboard-Fixture": id]
        DashboardProtocol.lock.withLock { DashboardProtocol.networks[id] = self }
        return URLSession(configuration: config)
    }()
    var requests: [URLRequest] { lock.withLock { recorded } }
    init(handler: @escaping @Sendable (URLRequest) throws -> (Int, String)) { storedHandler = handler }
    func respond(_ request: URLRequest) throws -> (Int, String) {
        lock.withLock { recorded.append(request) }
        return try handler(request)
    }
}

private final class DashboardProtocol: URLProtocol, @unchecked Sendable {
    static let lock = NSLock()
    nonisolated(unsafe) static var networks: [String: DashboardNetwork] = [:]
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        do {
            guard let id = request.value(forHTTPHeaderField: "X-Dashboard-Fixture"),
                  let network = Self.lock.withLock({ Self.networks[id] }) else { throw URLError(.unsupportedURL) }
            var normalized = request
            if normalized.httpBody?.isEmpty != false, let stream = normalized.httpBodyStream {
                stream.open()
                defer { stream.close() }
                var data = Data()
                var buffer = [UInt8](repeating: 0, count: 4096)
                while stream.hasBytesAvailable {
                    let count = stream.read(&buffer, maxLength: buffer.count)
                    guard count >= 0 else { throw URLError(.cannotDecodeRawData) }
                    if count == 0 { break }
                    data.append(buffer, count: count)
                }
                normalized.httpBody = data
            }
            let (status, body) = try network.respond(normalized)
            client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(body.utf8))
            client?.urlProtocolDidFinishLoading(self)
        } catch { client?.urlProtocol(self, didFailWithError: error) }
    }
    override func stopLoading() {}
}
