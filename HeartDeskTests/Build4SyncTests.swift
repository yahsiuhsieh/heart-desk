import Foundation
import XCTest

@MainActor
final class Build4SyncTests: XCTestCase {
    func testDocumentedStepsAndOmittedMetricFieldsCommitOneCompleteBatch() async throws {
        let f = try SyncFixture(); defer { f.clear() }
        f.clock.date = HealthCalendar.local.date(from: DateComponents(year: 2026, month: 2, day: 26, hour: 12))!
        let network = SyncNetwork()
        network.handler = { request in
            let path = request.url!.path
            if path.contains("/steps/") { return .json(200, GoogleHealthFixtures.documentedSteps) }
            if path.contains("/sleep/") { return .json(200, GoogleHealthFixtures.sleepWithOmittedStageMinutes) }
            if path.contains("/daily-resting-heart-rate/") {
                return .json(200, #"{"dataPoints":[{"dailyRestingHeartRate":{"date":{"year":2026,"month":2,"day":26}}}]}"#)
            }
            return .json(200, #"{"dataPoints":[{"dailyHeartRateVariability":{"date":{"year":2026,"month":2,"day":26},"averageHeartRateVariabilityMilliseconds":47.6}}]}"#)
        }
        let result = await f.engine(network).refresh(.manual)
        XCTAssertTrue(result.didCommit)
        XCTAssertEqual(network.calls, 4)
        let saved = try XCTUnwrap(snapshot(result.state))
        XCTAssertEqual(saved.steps, .value(DailyMetricValue(value: 3822, sourceDay: LocalDay(year: 2026, month: 2, day: 26))))
        XCTAssertEqual(saved.restingHeartRate, .noData)
        XCTAssertEqual(saved.hrv, .value(DailyMetricValue(value: 48, sourceDay: LocalDay(year: 2026, month: 2, day: 26))))
        guard case let .value(sleep) = saved.sleep, case let .available(stages) = sleep.stages else {
            return XCTFail("Expected committed sleep")
        }
        XCTAssertNil(stages.deepMinutes)
        XCTAssertEqual(saved.lastSuccessfulUpdate, f.clock.date)
    }

    func testOfflineCooldownNeverEscalatesAndRecovers() async throws {
        let f = try SyncFixture(); defer { f.clear() }
        let before = snapshot(f.store.load())
        let network = SyncNetwork()
        let codes: [URLError.Code] = [.notConnectedToInternet, .timedOut, .dataNotAllowed, .internationalRoamingOff]
        for attempt in 1...8 {
            let code = codes[(attempt - 1) % codes.count]
            network.handler = { _ in throw URLError(code) }
            let result = await f.engine(network).refresh(.manual)
            XCTAssertEqual(result.failure, .offline)
            XCTAssertEqual(result.state.sync.failureCount, 0)
            XCTAssertEqual(result.state.sync.nextAttempt, f.clock.date.addingTimeInterval(30))
            XCTAssertEqual(snapshot(result.state), before)
            _ = await f.engine(network).refresh(.launch)
            XCTAssertEqual(network.calls, attempt, "The offline cooldown prevents duplicate calls")
            let model = CompanionAppModel(stateStore: f.store, now: { f.clock.date })
            XCTAssertFalse(model.canRefresh)
            f.clock.date = f.clock.date.addingTimeInterval(31)
            model.reloadHealthState()
            XCTAssertTrue(model.canRefresh)
        }
        network.handler = { _ in .json(200, "{}") }
        let result = await f.engine(network).refresh(.manual)
        XCTAssertTrue(result.didCommit)
        XCTAssertNil(result.state.sync.nextAttempt)
    }

    func testOfflineTokenRenewalUsesSameShortCooldown() async throws {
        for code in [URLError.networkConnectionLost, .cannotFindHost, .cannotConnectToHost, .dnsLookupFailed,
                     .timedOut, .dataNotAllowed, .internationalRoamingOff] {
            let f = try SyncFixture(); defer { f.clear() }
            try f.tokens.save(f.credentials(expiry: .distantPast))
            let network = SyncNetwork()
            let result = await f.engine(network, renew: { _, _ in throw URLError(code) }).refresh(.manual)
            XCTAssertEqual(result.failure, .offline)
            XCTAssertEqual(result.state.sync.failureCount, 0)
            XCTAssertEqual(result.state.sync.nextAttempt, f.clock.date.addingTimeInterval(30))
            XCTAssertEqual(network.calls, 0)
        }
    }

    func testServerBackoffRemainsExponentialAndCappedAtOneHour() async throws {
        let f = try SyncFixture(); defer { f.clear() }
        f.clock.date = f.clock.date.addingTimeInterval(3601)
        let network = SyncNetwork()
        network.handler = { _ in .json(503, "{}") }
        for delay in [30.0, 60, 120, 240, 480, 960, 1920, 3600, 3600] {
            let result = await f.engine(network, budget: { _ in 2 }).refresh(.launch)
            XCTAssertEqual(result.failure, .updateFailed)
            XCTAssertEqual(result.state.sync.nextAttempt, f.clock.date.addingTimeInterval(delay))
            f.clock.date = f.clock.date.addingTimeInterval(delay + 1)
        }
    }

    func testConcurrentAppWaitsAndCoalescesCompletedCommit() async throws {
        let f = try SyncFixture(); defer { f.clear() }
        f.clock.date = f.clock.date.addingTimeInterval(3601)
        let network = SyncNetwork()
        network.handler = { request in .json(200, "{}", delay: request.url!.path.contains("/steps/") ? 3.3 : 0) }
        let first = f.engine(network)
        let app = f.engine(network)
        let pendingRefresh = Task { await first.refresh(.launch) }
        while network.calls == 0 { await Task.yield() }
        let appResult = await app.refresh(.manual)
        let firstResult = await pendingRefresh.value
        XCTAssertTrue(firstResult.didCommit)
        XCTAssertTrue(appResult.coalesced)
        XCTAssertEqual(appResult.state, firstResult.state)
        XCTAssertEqual(network.calls, 4)
    }

    func testTwoCallersCoalesceIntoOneCompleteCommit() async throws {
        let f = try SyncFixture(); defer { f.clear() }
        let network = SyncNetwork()
        network.handler = { _ in .json(200, "{}", delay: 0.08) }
        let engine = f.engine(network)
        async let first = engine.refresh(.manual)
        async let second = engine.refresh(.manual)
        let results = await [first, second]
        XCTAssertEqual(network.calls, 4)
        XCTAssertTrue(results.allSatisfy(\.didCommit))
        XCTAssertNil(f.store.load().sync.needsFullSnapshot)
        guard case let .data(data) = f.store.load().content else { return XCTFail("Expected snapshot") }
        XCTAssertEqual(data.snapshot.steps, .noData)
        XCTAssertEqual(data.snapshot.lastSuccessfulUpdate, f.clock.date)
    }

    func testRecentCommitSkipsBackgroundCallsButManualRefreshWorks() async throws {
        let f = try SyncFixture(); defer { f.clear() }
        let network = SyncNetwork()
        let engine = f.engine(network)
        let recent = await engine.refresh(.launch)
        XCTAssertFalse(recent.didCommit)
        XCTAssertEqual(network.calls, 0)
        let manual = await engine.refresh(.manual)
        XCTAssertTrue(manual.didCommit)
        XCTAssertEqual(network.calls, 4)
        _ = await engine.refresh(.launch)
        XCTAssertEqual(network.calls, 4)
    }

    func testPermissionAndPreviewStatesNeverTriggerUnauthorizedCalls() async throws {
        let f = try SyncFixture(); defer { f.clear() }
        let network = SyncNetwork()
        try f.store.save(Build2MockData.state())
        _ = await f.engine(network).refresh(.launch)
        XCTAssertEqual(network.calls, 0)
        let verified = SavedHealthState(content: .initialSyncFailed,
                                        permissions: MetricPermissions([.sleep]), hasVerifiedIdentity: true)
        try f.store.save(verified)
        network.handler = { request in
            XCTAssertTrue(request.url!.path.contains("/sleep/"))
            return .json(200, "{}")
        }
        let result = await f.engine(network).refresh(.manual)
        XCTAssertTrue(result.didCommit)
        XCTAssertEqual(network.calls, 1)
        guard case let .data(data) = result.state.content else { return XCTFail("Expected data") }
        XCTAssertEqual(data.snapshot.steps, .permissionRequired)
        XCTAssertEqual(data.snapshot.sleep, .noData)
    }

    func testRateLimitPersistsRetryAfterAcrossEngineInstances() async throws {
        let f = try SyncFixture(); defer { f.clear() }
        let before = f.store.load()
        let network = SyncNetwork()
        network.handler = { _ in .json(429, "{}", headers: ["Retry-After": "90"]) }
        let failed = await f.engine(network).refresh(.manual)
        XCTAssertEqual(failed.failure, .updateFailed)
        XCTAssertEqual(network.calls, 1)
        XCTAssertEqual(failed.state.sync.nextAttempt, f.clock.date.addingTimeInterval(90))
        XCTAssertEqual(snapshot(failed.state), snapshot(before))
        _ = await f.engine(network).refresh(.manual)
        XCTAssertEqual(network.calls, 1, "A new sync engine must honor the saved backoff")
        f.clock.date = f.clock.date.addingTimeInterval(91)
        network.handler = { _ in .json(200, "{}") }
        let recovered = await f.engine(network).refresh(.manual)
        XCTAssertTrue(recovered.didCommit)
        XCTAssertEqual(recovered.state.sync.failureCount, 0)
        XCTAssertNil(recovered.state.sync.nextAttempt)
    }

    func testTransientServerFailureRetriesThenCommitsOnce() async throws {
        let f = try SyncFixture(); defer { f.clear() }
        let network = SyncNetwork()
        network.handler = { _ in .json(network.calls == 1 ? 503 : 200, "{}") }
        let result = await f.engine(network).refresh(.manual)
        XCTAssertTrue(result.didCommit)
        XCTAssertEqual(network.calls, 5)
    }

    func testSecondMetricFailurePreservesEntireSnapshot() async throws {
        let f = try SyncFixture(); defer { f.clear() }
        let before = f.store.load()
        let network = SyncNetwork()
        network.handler = { request in .json(request.url!.path.contains("/sleep/") ? 400 : 200, "{}") }
        let result = await f.engine(network).refresh(.manual)
        XCTAssertFalse(result.didCommit)
        XCTAssertEqual(result.failure, .updateFailed)
        XCTAssertEqual(snapshot(result.state), snapshot(before))
        XCTAssertEqual(network.calls, 2)
    }

    func testOfflinePreservesCacheAndMarksOfflineWithoutImmediateRetry() async throws {
        let f = try SyncFixture(); defer { f.clear() }
        let before = f.store.load()
        let network = SyncNetwork()
        network.handler = { _ in throw URLError(.notConnectedToInternet) }
        let result = await f.engine(network).refresh(.manual)
        XCTAssertEqual(result.failure, .offline)
        XCTAssertEqual(network.calls, 1)
        XCTAssertEqual(snapshot(result.state), snapshot(before))
        guard case let .data(data) = result.state.content else { return XCTFail("Expected cache") }
        XCTAssertEqual(data.lastSyncIssue, .offline)
    }

    func testExpiredTokenIsRenewedAndSavedBeforeFetching() async throws {
        let f = try SyncFixture(); defer { f.clear() }
        let expired = f.credentials(expiry: .distantPast)
        try f.tokens.save(expired)
        let network = SyncNetwork()
        let renewed = f.credentials(expiry: f.clock.date.addingTimeInterval(3600))
        var renewals = 0
        let engine = f.engine(network, renew: { _, token in
            XCTAssertEqual(token, expired)
            renewals += 1
            return renewed // Empty credential fields; only expiry metadata is supplied.
        })
        let result = await engine.refresh(.manual)
        XCTAssertTrue(result.didCommit)
        XCTAssertEqual(renewals, 1)
        XCTAssertEqual(try f.tokens.load(), renewed)
        XCTAssertEqual(network.calls, 4)
    }

    func test401AllowsOnlyOneRenewalThenRequiresReconnect() async throws {
        let f = try SyncFixture(); defer { f.clear() }
        let before = f.store.load()
        let network = SyncNetwork()
        network.handler = { _ in .json(401, "{}") }
        var renewals = 0
        let engine = f.engine(network, renew: { _, tokens in renewals += 1; return tokens })
        let result = await engine.refresh(.manual)
        XCTAssertEqual(result.failure, .reconnectRequired)
        XCTAssertTrue(result.state.sync.reconnectRequired)
        XCTAssertEqual(renewals, 1)
        XCTAssertEqual(network.calls, 2)
        XCTAssertEqual(snapshot(result.state), snapshot(before))
        _ = await engine.refresh(.manual)
        XCTAssertEqual(network.calls, 2, "No automatic calls until reconnection")
    }

    func testRevokedRefreshGrantKeepsValidCacheAndStopsNetwork() async throws {
        let f = try SyncFixture(); defer { f.clear() }
        try f.tokens.save(f.credentials(expiry: .distantPast))
        let before = f.store.load()
        let network = SyncNetwork()
        let result = await f.engine(network, renew: { _, _ in throw GoogleHealthOAuthError.refreshUnavailable }).refresh(.launch)
        // Fresh background state skips refresh; an explicit request must discover the revoked grant.
        XCTAssertNil(result.failure)
        let explicit = await f.engine(network, renew: { _, _ in throw GoogleHealthOAuthError.refreshUnavailable }).refresh(.manual)
        XCTAssertEqual(explicit.failure, .reconnectRequired)
        XCTAssertEqual(snapshot(explicit.state), snapshot(before))
        XCTAssertEqual(network.calls, 0)
    }

    func testResetDuringRequestCannotResurrectCacheOrTokens() async throws {
        let f = try SyncFixture(); defer { f.clear() }
        let network = SyncNetwork()
        let store = f.store
        let memory = f.memory
        network.handler = { _ in
            try store.clear(removingTokens: { memory.write(nil) })
            return .json(200, "{}")
        }
        let result = await f.engine(network).refresh(.manual)
        XCTAssertFalse(result.didCommit)
        XCTAssertEqual(f.store.load(), .initial)
        XCTAssertNil(try f.tokens.load())
    }

    func testNewConnectionDuringRequestCannotReceiveOldAccountResult() async throws {
        let f = try SyncFixture(); defer { f.clear() }
        let newState = SavedHealthState(content: .initialSyncFailed,
                                        permissions: .all, hasVerifiedIdentity: true)
        let store = f.store
        let network = SyncNetwork()
        network.handler = { _ in try store.save(newState); return .json(200, "{}") }
        let result = await f.engine(network).refresh(.manual)
        XCTAssertFalse(result.didCommit)
        XCTAssertEqual(store.load(), newState)
    }

    func testBoundedRefreshPreservesSnapshotOnTimeout() async throws {
        let f = try SyncFixture(); defer { f.clear() }
        f.clock.date = f.clock.date.addingTimeInterval(3601)
        let before = snapshot(f.store.load())
        let network = SyncNetwork()
        network.handler = { _ in .json(200, "{}", delay: 2) }
        let start = Date()
        let result = await f.engine(network, budget: { _ in 0.05 }).refresh(.launch)
        XCTAssertLessThan(Date().timeIntervalSince(start), 1)
        XCTAssertFalse(result.didCommit)
        XCTAssertEqual(snapshot(f.store.load()), before)
        XCTAssertEqual(result.failure, .updateFailed)
        XCTAssertEqual(result.state.sync.failureCount, 1)
        XCTAssertEqual(result.state.sync.nextAttempt, f.clock.date.addingTimeInterval(30))
    }

    func testMidnightRefreshesTodaysSteps() async throws {
        let f = try SyncFixture(); defer { f.clear() }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .autoupdatingCurrent
        let midnight = calendar.date(byAdding: .day, value: 1, to: calendar.startOfDay(for: f.clock.date))!
        f.clock.date = midnight.addingTimeInterval(-1)
        let state = Build2MockData.state(at: f.clock.date, calendar: calendar)
        try f.store.save(SavedHealthState(content: state.content,
                                          permissions: .all, hasVerifiedIdentity: true))
        f.clock.date = midnight
        let network = SyncNetwork()
        let result = await f.engine(network).refresh(.launch)
        XCTAssertTrue(result.didCommit)
        XCTAssertEqual(network.calls, 4)
        XCTAssertEqual(snapshot(result.state)?.steps, .noData)
    }

    func testKernelLeaseExcludesSeparateStoreInstancesAndReleases() throws {
        let f = try SyncFixture(); defer { f.clear() }
        let second = HealthStateStore(containerURL: f.directory)
        var lease = try XCTUnwrap(f.store.acquireSyncLease()) as HealthStoreFileLock?
        XCTAssertNil(try second.acquireSyncLease())
        withExtendedLifetime(lease) {}
        lease = nil
        XCTAssertNotNil(try second.acquireSyncLease())
    }

    func testSeparateEngineUsesCommitFromExistingCrossProcessLease() async throws {
        let f = try SyncFixture(); defer { f.clear() }
        var lease: HealthStoreFileLock? = try XCTUnwrap(f.store.acquireSyncLease())
        let network = SyncNetwork()
        let stale = Build2MockData.state(at: f.clock.date.addingTimeInterval(-600))
        try f.store.update { $0 = $0.replacing(content: stale.content) }
        let engine = f.engine(network)
        let pending = Task { await engine.refresh(.manual) }
        try await Task.sleep(for: .milliseconds(150))
        try f.store.update { current in
            current = current.replacing(content: Build2MockData.state(at: f.clock.date).content, sync: .initial)
        }
        withExtendedLifetime(lease) {}
        lease = nil
        let result = await pending.value
        XCTAssertTrue(result.coalesced)
        XCTAssertEqual(network.calls, 0)
    }

    func testNarrowedRefreshGrantDisablesMetricsBeforeDataFetch() async throws {
        let f = try SyncFixture(); defer { f.clear() }
        try f.tokens.save(f.credentials(expiry: .distantPast))
        let network = SyncNetwork()
        network.handler = { request in
            XCTAssertTrue(request.url!.path.contains("/sleep/"))
            return .json(200, "{}")
        }
        let result = await f.engine(network, renew: { _, token in
            OAuthTokenSet(accessToken: "", refreshToken: "", accessTokenExpiration: .distantFuture,
                          refreshTokenExpiration: nil, grantedScopes: [GoogleHealthScope.sleep], healthUserID: token.healthUserID)
        }).refresh(.manual)
        XCTAssertTrue(result.didCommit)
        XCTAssertEqual(result.state.permissions.grantedMetrics, [.sleep])
        XCTAssertEqual(snapshot(result.state)?.steps, .permissionRequired)
        XCTAssertEqual(network.calls, 1)
    }

    func testCancellationReleasesLeaseWithoutMarkingUpdateFailed() async throws {
        let f = try SyncFixture(); defer { f.clear() }
        let before = f.store.load()
        let network = SyncNetwork()
        network.handler = { _ in .json(200, "{}", delay: 2) }
        let engine = f.engine(network)
        let pending = Task { await engine.refresh(.manual) }
        while network.calls == 0 { await Task.yield() }
        engine.cancel()
        let result = await pending.value
        XCTAssertFalse(result.didCommit)
        XCTAssertNil(result.failure)
        XCTAssertEqual(f.store.load(), before)
        XCTAssertNotNil(try f.store.acquireSyncLease())
    }

    private func snapshot(_ state: SavedHealthState) -> HealthSnapshot? {
        if case let .data(data) = state.content { return data.snapshot }
        return nil
    }
}

@MainActor
private final class SyncFixture {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let store: HealthStateStore
    let memory = SyncMemory()
    let clock = SyncClock()
    var tokens: OAuthTokenStore {
        OAuthTokenStore(read: { self.memory.read() }, write: { self.memory.write($0) }, delete: { self.memory.write(nil) })
    }
    init() throws {
        store = HealthStateStore(containerURL: directory)
        try tokens.save(credentials())
        let sample = Build2MockData.state(at: clock.date)
        try store.save(SavedHealthState(content: sample.content,
                                         permissions: .all, hasVerifiedIdentity: true))
    }
    func credentials(expiry: Date = .distantFuture) -> OAuthTokenSet {
        OAuthTokenSet(accessToken: "", refreshToken: "", accessTokenExpiration: expiry,
                      refreshTokenExpiration: nil, grantedScopes: Set([GoogleHealthScope.activity, GoogleHealthScope.sleep, GoogleHealthScope.healthMetrics]), healthUserID: "health-fixture")
    }
    func engine(_ network: SyncNetwork,
                renew: @escaping @MainActor (GoogleHealthAuthorizer, OAuthTokenSet) async throws -> OAuthTokenSet = { try await $0.refresh($1) },
                budget: @escaping (SyncReason) -> TimeInterval = { $0.budget }) -> HealthSync {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [SyncProtocol.self]
        SyncProtocol.network = network
        return HealthSync(store: store, tokenStore: { self.tokens },
                          configuration: { .init(clientID: "") }, session: URLSession(configuration: config),
                          now: { self.clock.date }, jitter: { 0 }, renew: renew, budget: budget)
    }
    func clear() { try? FileManager.default.removeItem(at: directory) }
}

@MainActor
private final class SyncClock { var date = ISO8601DateFormatter().date(from: "2026-10-30T18:00:00Z")! }

private final class SyncMemory: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Data?
    func read() -> Data? { lock.lock(); defer { lock.unlock() }; return value }
    func write(_ data: Data?) { lock.lock(); defer { lock.unlock() }; value = data }
}

private final class SyncNetwork: @unchecked Sendable {
    struct Reply: Sendable {
        let status: Int
        let body: String
        let headers: [String: String]
        let delay: TimeInterval
        static func json(_ status: Int, _ body: String, headers: [String: String] = [:], delay: TimeInterval = 0) -> Self {
            Self(status: status, body: body, headers: headers, delay: delay)
        }
    }
    private let lock = NSLock()
    private var count = 0
    var handler: @Sendable (URLRequest) throws -> Reply = { _ in .json(200, "{}") }
    var calls: Int { lock.lock(); defer { lock.unlock() }; return count }
    func reply(_ request: URLRequest) throws -> Reply {
        lock.lock(); count += 1; lock.unlock()
        return try handler(request)
    }
}

private final class SyncProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var network: SyncNetwork?
    private let lock = NSLock()
    private var cancelled = false
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        do {
            let reply = try Self.network!.reply(request)
            DispatchQueue.global().asyncAfter(deadline: .now() + reply.delay) { [self] in
                lock.lock(); defer { lock.unlock() }
                guard !cancelled else { return }
                let response = HTTPURLResponse(url: request.url!, statusCode: reply.status, httpVersion: "HTTP/1.1", headerFields: reply.headers)!
                client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                client?.urlProtocol(self, didLoad: Data(reply.body.utf8))
                client?.urlProtocolDidFinishLoading(self)
            }
        } catch { client?.urlProtocol(self, didFailWithError: error) }
    }
    override func stopLoading() { lock.lock(); cancelled = true; lock.unlock() }
}

@MainActor
final class HeartRateChartTests: XCTestCase {
    private func client(_ network: SyncNetwork) -> GoogleHealthClient {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [SyncProtocol.self]
        SyncProtocol.network = network
        return GoogleHealthClient(baseURL: URL(string: "https://health.googleapis.com/v4/")!,
                                  session: URLSession(configuration: config))
    }

    private func point(_ start: Date, average: Double = 72, minimum: Double = 60,
                       maximum: Double = 94, empty: Bool = false) -> [String: Any] {
        let format = ISO8601DateFormatter()
        var result: [String: Any] = ["startTime": format.string(from: start),
                                    "endTime": format.string(from: start.addingTimeInterval(300))]
        if !empty {
            result["heartRate"] = ["beatsPerMinuteAvg": average, "beatsPerMinuteMin": minimum,
                                   "beatsPerMinuteMax": maximum]
        }
        return result
    }

    private func json(_ points: [[String: Any]], token: String? = nil) throws -> String {
        var object: [String: Any] = ["rollupDataPoints": points]
        if let token { object["nextPageToken"] = token }
        return String(decoding: try JSONSerialization.data(withJSONObject: object), as: UTF8.self)
    }

    private func cached(_ fixture: SyncFixture) -> HeartRateChartCache {
        let calendar = HealthCalendar.local
        let start = calendar.startOfDay(for: fixture.clock.date)
        return HeartRateChartCache(reading: HeartRateDay(day: LocalDay(date: start, calendar: calendar),
            timeZoneIdentifier: calendar.timeZone.identifier,
            intervals: [HeartRateInterval(start: start, end: start.addingTimeInterval(300),
                                          average: 72, minimum: 60, maximum: 94)]),
            lastSuccessfulUpdate: fixture.clock.date)
    }

    func testRollupUsesLocalDayGoogleSourcesPaginationAndSortsWithGaps() async throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "America/Chicago")!
        let date = ISO8601DateFormatter().date(from: "2026-11-02T05:55:00Z")!
        let start = calendar.startOfDay(for: date)
        let network = SyncNetwork()
        let first = try json([point(start.addingTimeInterval(900)), point(start.addingTimeInterval(300), empty: true)], token: "next")
        let second = try json([point(start), point(start.addingTimeInterval(1200))])
        let expectedStart = ISO8601DateFormatter().string(from: start)
        network.handler = { request in
            XCTAssertEqual(request.httpMethod, "POST")
            XCTAssertEqual(request.url?.path, "/v4/users/me/dataTypes/heart-rate/dataPoints:rollUp")
            // URLSession may deliver the JSON body as a stream.
            let object = try Self.readBody(request)
            XCTAssertEqual(object["windowSize"] as? String, "300s")
            XCTAssertEqual(object["pageSize"] as? Int, 4000)
            XCTAssertEqual(object["dataSourceFamily"] as? String, GoogleHealthClient.googleSources)
            XCTAssertEqual((object["range"] as? [String: String])?["startTime"], expectedStart)
            return .json(200, object["pageToken"] == nil ? first : second)
        }
        let reading = try await client(network).heartRateToday(at: date, calendar: calendar, accessToken: "synthetic")
        XCTAssertEqual(network.calls, 2)
        XCTAssertEqual(reading.intervals.map(\.average), [72, 72, 72])
        XCTAssertEqual(reading.intervals.map(\.minimum), [60, 60, 60])
        XCTAssertEqual(reading.intervals.map(\.maximum), [94, 94, 94])
        XCTAssertEqual(reading.segments.map(\.count), [1, 2])
        XCTAssertEqual(reading.timeZoneIdentifier, "America/Chicago")
        XCTAssertTrue(reading.isCurrent(at: date, calendar: calendar))
        XCTAssertFalse(reading.isCurrent(at: calendar.date(byAdding: .day, value: 1, to: date)!, calendar: calendar))
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        XCTAssertFalse(reading.isCurrent(at: date, calendar: calendar))
    }

    // Nonisolated for the URLProtocol's @Sendable handler.
    nonisolated private static func readBody(_ request: URLRequest) throws -> [String: Any] {
        var data = request.httpBody ?? Data()
        if data.isEmpty, let stream = request.httpBodyStream {
            stream.open()
            defer { stream.close() }
            var bytes = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable {
                let count = stream.read(&bytes, maxLength: bytes.count)
                if count <= 0 { break }
                data.append(contentsOf: bytes.prefix(count))
            }
        }
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    func testEmptyRollupAndExactMidnightAreValid() async throws {
        let network = SyncNetwork()
        let api = client(network)
        let date = ISO8601DateFormatter().date(from: "2026-10-30T18:00:00Z")!
        let calendar = HealthCalendar.local
        let empty = try await api.heartRateToday(at: date, calendar: calendar, accessToken: "")
        XCTAssertTrue(empty.intervals.isEmpty)
        let midnight = try await api.heartRateToday(at: calendar.startOfDay(for: date), calendar: calendar, accessToken: "")
        XCTAssertTrue(midnight.intervals.isEmpty)
        XCTAssertEqual(network.calls, 1)
    }

    func testFiveMinuteRollupAcceptsFullFallDSTDayInOnePage() async throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "America/Chicago")!
        let date = ISO8601DateFormatter().date(from: "2026-11-02T05:59:59Z")!
        let start = calendar.startOfDay(for: date)
        var points = (0..<300).map { point(start.addingTimeInterval(Double($0 * 300))) }
        points[299]["endTime"] = ISO8601DateFormatter().string(from: date)
        let payload = try json(points)
        let network = SyncNetwork()
        network.handler = { _ in .json(200, payload) }
        let reading = try await client(network).heartRateToday(at: date, calendar: calendar, accessToken: "")
        XCTAssertEqual(reading.intervals.count, 300)
        XCTAssertEqual(reading.intervals.last?.end, date)
        XCTAssertEqual(reading.aggregationSeconds, 300)
        XCTAssertEqual(network.calls, 1)
    }

    func testLegacyUnversionedChartDecodesButRequiresResolutionRefresh() throws {
        let f = try SyncFixture(); defer { f.clear() }
        let cache = cached(f)
        XCTAssertTrue(cache.isFresh(at: f.clock.date, calendar: HealthCalendar.local))
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(cache)) as? [String: Any])
        var reading = try XCTUnwrap(object["reading"] as? [String: Any])
        reading.removeValue(forKey: "aggregationSeconds")
        object["reading"] = reading
        let legacy = try JSONDecoder().decode(HeartRateChartCache.self,
            from: JSONSerialization.data(withJSONObject: object))
        XCTAssertNil(legacy.reading?.aggregationSeconds)
        XCTAssertFalse(legacy.isFresh(at: f.clock.date, calendar: HealthCalendar.local))
    }

    func testInvalidExtremaAndOverlappingBucketsAreRejected() async throws {
        let calendar = HealthCalendar.local
        let date = ISO8601DateFormatter().date(from: "2026-10-30T18:00:00Z")!
        let start = calendar.startOfDay(for: date)
        for points in [[point(start, average: 100)], [point(start), point(start)]] {
            let network = SyncNetwork()
            let payload = try json(points)
            network.handler = { _ in .json(200, payload) }
            do {
                _ = try await client(network).heartRateToday(at: date, calendar: calendar, accessToken: "")
                XCTFail("Expected invalid response")
            } catch { XCTAssertEqual(error as? GoogleHealthClientError, .invalidResponse) }
        }
    }

    func testRepeatedPageTokenAndDisableBeforeNextPageStopFetch() async throws {
        let date = ISO8601DateFormatter().date(from: "2026-10-30T18:00:00Z")!
        let network = SyncNetwork()
        network.handler = { _ in .json(200, #"{"nextPageToken":"repeat"}"#) }
        do {
            _ = try await client(network).heartRateToday(at: date, calendar: HealthCalendar.local, accessToken: "")
            XCTFail("Expected repeated-token rejection")
        } catch { XCTAssertEqual(error as? GoogleHealthClientError, .invalidResponse) }
        XCTAssertEqual(network.calls, 2)
        let stopped = SyncNetwork()
        stopped.handler = { _ in .json(200, #"{"nextPageToken":"next"}"#) }
        do {
            _ = try await client(stopped).heartRateToday(at: date, calendar: HealthCalendar.local,
                                                       accessToken: "", shouldContinue: { stopped.calls == 0 })
            XCTFail("Expected cancellation")
        } catch { XCTAssertTrue(error is CancellationError) }
        XCTAssertEqual(stopped.calls, 1)
    }

    func testChartFailureDoesNotRollBackMetricsAndHasIndependentCooldown() async throws {
        let f = try SyncFixture(); defer { f.clear() }
        let old = cached(f)
        try f.store.save(f.store.load().replacing(heartRateChart: old))
        let network = SyncNetwork()
        network.handler = { request in .json(request.url!.path.contains("/heart-rate/") ? 400 : 200, "{}") }
        let result = await f.engine(network).refresh(.manual, includeHeartRate: true)
        XCTAssertTrue(result.didCommit)
        XCTAssertNil(result.failure)
        XCTAssertEqual(result.state.heartRateChart?.reading, old.reading)
        XCTAssertEqual(result.state.heartRateChart?.lastSyncIssue, .updateFailed)
        XCTAssertEqual(result.state.heartRateChart?.nextAttempt, f.clock.date.addingTimeInterval(30))
        guard case let .data(data) = result.state.content else { return XCTFail("Expected metrics") }
        XCTAssertNil(data.lastSyncIssue)
        XCTAssertEqual(data.snapshot.lastSuccessfulUpdate, f.clock.date)
        XCTAssertNil(result.state.sync.nextAttempt)
        XCTAssertEqual(network.calls, 5)
    }

    func testChartRefreshesEvenWhenCoreIsFreshThenUsesOwnFiveMinuteCache() async throws {
        let f = try SyncFixture(); defer { f.clear() }
        let network = SyncNetwork()
        let engine = f.engine(network)
        _ = await engine.refresh(.manual)
        let calls = network.calls
        _ = await engine.refresh(.launch, includeHeartRate: true)
        XCTAssertEqual(network.calls, calls + 1, "A fresh snapshot must not suppress a missing chart")
        XCTAssertNotNil(f.store.load().heartRateChart?.lastSuccessfulUpdate)
        _ = await engine.refresh(.launch, includeHeartRate: true)
        XCTAssertEqual(network.calls, calls + 1)
        f.clock.date = f.clock.date.addingTimeInterval(301)
        _ = await engine.refresh(.launch, includeHeartRate: true)
        XCTAssertEqual(network.calls, calls + 6)
    }

    func testUnrequestedAndDisabledChartNeverFetchAndPreserveCache() async throws {
        let f = try SyncFixture(); defer { f.clear() }
        let old = cached(f)
        try f.store.save(f.store.load().replacing(heartRateChart: old))
        let network = SyncNetwork()
        network.handler = { request in
            XCTAssertFalse(request.url!.path.contains("/heart-rate/"))
            return .json(200, "{}")
        }
        let engine = f.engine(network)
        f.clock.date = f.clock.date.addingTimeInterval(3601)
        _ = await engine.refresh(.launch)
        engine.setHeartRateChartEnabled(false)
        _ = await engine.refresh(.manual, includeHeartRate: true)
        XCTAssertEqual(f.store.load().heartRateChart, old)
        XCTAssertEqual(network.calls, 8)
    }

    func testChartRateLimitHonorsSyncRetryAfterWithoutInvalidatingMetrics() async throws {
        let f = try SyncFixture(); defer { f.clear() }
        let network = SyncNetwork()
        network.handler = { request in
            request.url!.path.contains("/heart-rate/")
                ? .json(429, "{}", headers: ["Retry-After": "120"]) : .json(200, "{}")
        }
        let engine = f.engine(network)
        let result = await engine.refresh(.manual, includeHeartRate: true)
        XCTAssertEqual(result.state.sync.nextAttempt, f.clock.date.addingTimeInterval(120))
        XCTAssertEqual(result.state.heartRateChart?.nextAttempt, f.clock.date.addingTimeInterval(120))
        _ = await engine.refresh(.manual, includeHeartRate: true)
        XCTAssertEqual(network.calls, 5)
        guard case let .data(data) = result.state.content else { return XCTFail("Expected metrics") }
        XCTAssertNil(data.lastSyncIssue)
    }

    func testChartUnauthorizedRecoversTokenWithoutRefetchingCore() async throws {
        let f = try SyncFixture(); defer { f.clear() }
        let network = SyncNetwork()
        network.handler = { request in
            .json(request.url!.path.contains("/heart-rate/") && network.calls == 5 ? 401 : 200, "{}")
        }
        var renewals = 0
        let engine = f.engine(network, renew: { _, _ in renewals += 1; return f.credentials() })
        let result = await engine.refresh(.manual, includeHeartRate: true)
        XCTAssertEqual(network.calls, 6)
        XCTAssertEqual(renewals, 1)
        XCTAssertNotNil(result.state.heartRateChart?.lastSuccessfulUpdate)
        XCTAssertNil(result.state.heartRateChart?.lastSyncIssue)
    }

    func testChartPermissionRevocationMasksChartAndHeartMetrics() async throws {
        let f = try SyncFixture(); defer { f.clear() }
        try f.store.save(f.store.load().replacing(heartRateChart: cached(f)))
        let network = SyncNetwork()
        network.handler = { request in
            request.url!.path.contains("/heart-rate/") ? .json(403,
                #"{"error":{"details":[{"@type":"type.googleapis.com/google.rpc.ErrorInfo","domain":"health.googleapis.com","reason":"MISSING_OAUTH_SCOPE"}]}}"#)
                : .json(200, "{}")
        }
        let result = await f.engine(network).refresh(.manual, includeHeartRate: true)
        XCTAssertFalse(result.state.permissions.allows(.restingHeartRate))
        XCTAssertFalse(result.state.permissions.allows(.hrv))
        XCTAssertTrue(result.state.permissions.allows(.steps))
    }

    func testDisableAndSignOutDuringChartCannotCommitLateData() async throws {
        for signOut in [false, true] {
            let f = try SyncFixture(); defer { f.clear() }
            let network = SyncNetwork()
            network.handler = { request in
                .json(200, "{}", delay: request.url!.path.contains("/heart-rate/") ? 0.2 : 0)
            }
            let engine = f.engine(network)
            let pending = Task { await engine.refresh(.manual, includeHeartRate: true) }
            let deadline = Date().addingTimeInterval(2)
            while network.calls < 5 && Date() < deadline { await Task.yield() }
            XCTAssertEqual(network.calls, 5)
            if signOut { try f.store.clear(removingTokens: { try f.tokens.clear() }) }
            else { engine.setHeartRateChartEnabled(false) }
            _ = await pending.value
            XCTAssertNil(f.store.load().heartRateChart)
            if signOut { XCTAssertEqual(f.store.load(), .initial) }
        }
    }

    func testOldCacheAndPreferenceDefaultsRemainCompatible() throws {
        let f = try SyncFixture(); defer { f.clear() }
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: f.store.fileURL)) as? [String: Any])
        var state = try XCTUnwrap(object["state"] as? [String: Any])
        state.removeValue(forKey: "heartRateChart")
        object["state"] = state
        try JSONSerialization.data(withJSONObject: object).write(to: f.store.fileURL)
        XCTAssertTrue(f.store.load().hasVerifiedIdentity)
        XCTAssertNil(f.store.load().heartRateChart)
        let suite = "HeartRate.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let preferences = AppPreferences(defaults: defaults, status: { .notRegistered })
        XCTAssertTrue(preferences.showHeartRateChartInMenuBar)
        preferences.showHeartRateChartInMenuBar = false
        XCTAssertFalse(AppPreferences(defaults: defaults, status: { .notRegistered }).showHeartRateChartInMenuBar)
    }

    func testDayRolloverPrunesChartWithoutFetchingOrClearingPreferences() throws {
        let f = try SyncFixture(); defer { f.clear() }
        try f.store.save(f.store.load().replacing(heartRateChart: cached(f)))
        let model = CompanionAppModel(stateStore: f.store,
            tokenStore: { throw CocoaError(.fileReadUnknown) }, now: { f.clock.date }, heartRateChartEnabled: true)
        f.clock.date = HealthCalendar.local.date(byAdding: .day, value: 1, to: f.clock.date)!
        model.reloadHealthState()
        XCTAssertNil(model.state.heartRateChart?.reading)
        XCTAssertNil(f.store.load().heartRateChart?.reading)
        XCTAssertTrue(model.showHeartRateChart)
        XCTAssertEqual(model.activity, .idle)
        XCTAssertNil(model.message)
    }

    func testChartWorksWithPartialCoreAuthorization() async throws {
        let f = try SyncFixture(); defer { f.clear() }
        try f.store.save(f.store.load().replacing(permissions: MetricPermissions([.restingHeartRate, .hrv])))
        let network = SyncNetwork()
        network.handler = { request in
            XCTAssertFalse(request.url!.path.contains("/steps/"))
            XCTAssertFalse(request.url!.path.contains("/sleep/"))
            return .json(200, "{}")
        }
        let result = await f.engine(network).refresh(.manual, includeHeartRate: true)
        XCTAssertEqual(network.calls, 3)
        XCTAssertNotNil(result.state.heartRateChart?.lastSuccessfulUpdate)
        XCTAssertNil(result.failure)
    }

    func testChartTimeoutPreservesSuccessfulCoreAndRecordsChartError() async throws {
        let f = try SyncFixture(); defer { f.clear() }
        let network = SyncNetwork()
        network.handler = { request in
            .json(200, "{}", delay: request.url!.path.contains("/heart-rate/") ? 0.3 : 0)
        }
        let result = await f.engine(network, budget: { _ in 0.1 }).refresh(.manual, includeHeartRate: true)
        guard case let .data(data) = result.state.content else { return XCTFail("Expected core snapshot") }
        XCTAssertEqual(data.snapshot.lastSuccessfulUpdate, f.clock.date)
        XCTAssertNil(data.lastSyncIssue)
        XCTAssertEqual(result.state.heartRateChart?.lastSyncIssue, .updateFailed)
        XCTAssertTrue(result.didCommit)
        XCTAssertNil(result.failure)
        XCTAssertNotNil(try f.store.acquireSyncLease())
    }

    func testOpeningPopoverDuringActivationRefreshStillLoadsChart() async throws {
        let f = try SyncFixture(); defer { f.clear() }
        let stale = Build2MockData.state(at: f.clock.date.addingTimeInterval(-600))
        try f.store.save(f.store.load().replacing(content: stale.content))
        let network = SyncNetwork()
        network.handler = { request in .json(200, "{}", delay: request.url!.path.contains("/steps/") ? 0.1 : 0) }
        let model = CompanionAppModel(stateStore: f.store, tokenStore: { f.tokens },
            configuration: { .init(clientID: "synthetic-client") }, session: client(network).session,
            now: { f.clock.date }, heartRateChartEnabled: true)
        model.syncOnLaunch()
        let deadline = Date().addingTimeInterval(3)
        while network.calls == 0 && Date() < deadline { await Task.yield() }
        model.setPopoverVisible(true)
        while (model.state.heartRateChart == nil || model.activity != .idle) && Date() < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertNotNil(model.state.heartRateChart?.lastSuccessfulUpdate)
        XCTAssertEqual(network.calls, 5, "The activation request and deferred chart request must each run once")
        model.setPopoverVisible(false)
    }
}

// Build #5 tests use the production App model, sync engine, URLSession interception,
// flock leases and temporary on-disk stores. No real account is read or revoked.
@MainActor
final class Build5SignOutTests: XCTestCase {
    private func session(_ network: SyncNetwork) -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [SyncProtocol.self]
        SyncProtocol.network = network
        return URLSession(configuration: configuration)
    }

    private func model(_ fixture: SyncFixture, _ network: SyncNetwork,
                       tokens: OAuthTokenStore? = nil) -> CompanionAppModel {
        CompanionAppModel(stateStore: fixture.store, tokenStore: { tokens ?? fixture.tokens },
                          configuration: { throw GoogleHealthOAuthError.missingConfiguration },
                          session: session(network))
    }

    private func prepare(_ fixture: SyncFixture, expired: Bool = false) throws {
        try fixture.tokens.save(OAuthTokenSet(accessToken: "synthetic-access", refreshToken: "synthetic-refresh+&",
            accessTokenExpiration: expired ? .distantPast : .distantFuture,
            refreshTokenExpiration: nil, grantedScopes: Set(GoogleHealthScope.requested), healthUserID: "fixture"))
    }

    func testSignOutRevokesBeforeCleanupAndPreservesBehaviorPreferences() async throws {
        let fixture = try SyncFixture(); defer { fixture.clear() }
        try prepare(fixture)
        let network = SyncNetwork()
        let bytes = fixture.memory
        let disk = fixture.store
        network.handler = { request in
            XCTAssertEqual(request.url?.absoluteString, "https://oauth2.googleapis.com/revoke")
            XCTAssertNil(request.url?.query)
            XCTAssertEqual(request.httpMethod, "POST")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "application/x-www-form-urlencoded")
            XCTAssertLessThanOrEqual(request.timeoutInterval, 10)
            var body = request.httpBody ?? Data()
            if body.isEmpty, let stream = request.httpBodyStream {
                stream.open()
                defer { stream.close() }
                var buffer = [UInt8](repeating: 0, count: 1024)
                while stream.hasBytesAvailable {
                    let count = stream.read(&buffer, maxLength: buffer.count)
                    if count <= 0 { break }
                    body.append(contentsOf: buffer.prefix(count))
                }
            }
            let form = try XCTUnwrap(String(data: body, encoding: .utf8))
            let parts = try XCTUnwrap(URLComponents(string: "https://fixture.invalid/?" + form)?.queryItems)
            XCTAssertEqual(parts.count, 1)
            XCTAssertEqual(parts.first?.name, "token")
            XCTAssertEqual(parts.first?.value, "synthetic-refresh+&")
            XCTAssertNotNil(bytes.read(), "Revocation must precede local credential deletion")
            XCTAssertTrue(disk.load().sync.reconnectRequired, "Fence new syncs before awaiting revocation")
            return .json(200, "")
        }
        let suite = "Build5.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var registrations = 0
        let preferences = AppPreferences(defaults: defaults, status: { .enabled }, register: { registrations += 1 }, unregister: { registrations += 1 })
        let app = model(fixture, network)
        await app.signOut()
        XCTAssertEqual(network.calls, 1)
        XCTAssertNil(try fixture.tokens.load())
        XCTAssertEqual(fixture.store.load(), .initial)
        XCTAssertEqual(app.state, .initial)
        XCTAssertFalse(app.needsManualRevocation)
        XCTAssertTrue(app.signOutNotice?.contains("Signed out") == true)
        XCTAssertEqual(preferences.loginStatus, .enabled)
        XCTAssertEqual(registrations, 0)
    }

    func testRevocationOfflineAndHTTPFailureStillClearAllLocalState() async throws {
        for offline in [true, false] {
            let fixture = try SyncFixture(); defer { fixture.clear() }
            try prepare(fixture)
            let network = SyncNetwork()
            network.handler = { _ in
                if offline { throw URLError(.notConnectedToInternet) }
                return .json(503, "ignored provider response")
            }
            let app = model(fixture, network)
            await app.signOut()
            XCTAssertNil(try fixture.tokens.load())
            XCTAssertEqual(fixture.store.load(), .initial)
            XCTAssertTrue(app.needsManualRevocation)
            XCTAssertTrue(app.signOutNotice?.contains("Third-party connections") == true)
            XCTAssertFalse(app.signOutNotice?.contains("ignored provider") == true)
        }
    }

    func testTokenDeleteFailureStillClearsSnapshotAndCanBeRetried() async throws {
        let fixture = try SyncFixture(); defer { fixture.clear() }
        try prepare(fixture)
        let network = SyncNetwork()
        var failDelete = true
        let tokens = OAuthTokenStore(read: { fixture.memory.read() }, write: { fixture.memory.write($0) }, delete: {
            if failDelete { throw CocoaError(.fileWriteNoPermission) }
            fixture.memory.write(nil)
        })
        let app = model(fixture, network, tokens: tokens)
        await app.signOut()
        XCTAssertEqual(fixture.store.load(), .initial)
        XCTAssertNotNil(try fixture.tokens.load())
        XCTAssertTrue(app.signOutNotice?.contains("could not be removed") == true)
        failDelete = false
        await app.signOut()
        XCTAssertNil(try fixture.tokens.load())
        XCTAssertTrue(app.signOutNotice?.contains("Signed out") == true)
    }

    func testSnapshotCleanupFailureStillAttemptsTokenDeletion() async throws {
        let fixture = try SyncFixture(); defer { fixture.clear() }
        try prepare(fixture)
        let network = SyncNetwork()
        let app = model(fixture, network)
        // Deny atomic replacement/unlink in this real temporary directory, not the app's store.
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: fixture.directory.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: fixture.directory.path) }
        await app.signOut()
        XCTAssertNil(try fixture.tokens.load())
        XCTAssertTrue(app.signOutNotice?.contains("could not be removed") == true)
        XCTAssertFalse(app.canRefresh, "A connection with no credentials cannot restore data")
    }

    func testMissingCredentialsForConnectedAccountShowsManualRevocationInstructions() async throws {
        let fixture = try SyncFixture(); defer { fixture.clear() }
        try fixture.tokens.clear()
        let network = SyncNetwork()
        let app = model(fixture, network)
        await app.signOut()
        XCTAssertEqual(network.calls, 0)
        XCTAssertEqual(fixture.store.load(), .initial)
        XCTAssertTrue(app.needsManualRevocation)
        XCTAssertTrue(app.signOutNotice?.contains("Third-party connections") == true)
    }

    func testCredentialReadFailureStillAttemptsBothCleanupBoundaries() async throws {
        let fixture = try SyncFixture(); defer { fixture.clear() }
        let network = SyncNetwork()
        var deletions = 0
        let tokens = OAuthTokenStore(read: { throw CocoaError(.fileReadUnknown) }, write: { _ in }, delete: { deletions += 1 })
        let app = model(fixture, network, tokens: tokens)
        await app.signOut()
        XCTAssertEqual(deletions, 1)
        XCTAssertEqual(fixture.store.load(), .initial)
        XCTAssertEqual(network.calls, 0)
        XCTAssertTrue(app.needsManualRevocation)
    }

    func testStateLockFailureStillAttemptsBothCleanupBoundaries() async throws {
        let fixture = try SyncFixture(); defer { fixture.clear() }
        try prepare(fixture)
        let lock = fixture.directory.appendingPathComponent("state.lock")
        try FileManager.default.removeItem(at: lock)
        try FileManager.default.createDirectory(at: lock, withIntermediateDirectories: false)
        let network = SyncNetwork()
        let app = model(fixture, network)
        await app.signOut()
        XCTAssertNil(try fixture.tokens.load())
        XCTAssertEqual(fixture.store.load(), .initial)
        XCTAssertTrue(app.signOutCleanupFailed, "An unavailable state lock must still be reported")
        XCTAssertEqual(network.calls, 1, "Lock failure must not prevent the revocation attempt")
    }

    func testConcurrentRefreshCannotRestoreSignedOutSnapshot() async throws {
        for fails in [false, true] {
            let fixture = try SyncFixture(); defer { fixture.clear() }
            try prepare(fixture)
            let network = SyncNetwork()
            network.handler = { request in
                request.url!.path == "/revoke" ? .json(200, "") : .json(fails ? 503 : 200, "{}", delay: 0.2)
            }
            let concurrentSync = fixture.engine(network)
            let pending = Task { await concurrentSync.refresh(.manual) }
            while network.calls == 0 { await Task.yield() }
            let app = model(fixture, network)
            await app.signOut()
            let result = await pending.value
            XCTAssertFalse(result.didCommit)
            XCTAssertNil(try fixture.tokens.load())
            XCTAssertEqual(fixture.store.load(), .initial)
        }
    }

    func testSignOutCancelsAppOwnedRefreshWithoutRestoringData() async throws {
        let fixture = try SyncFixture(); defer { fixture.clear() }
        try prepare(fixture)
        let network = SyncNetwork()
        network.handler = { request in
            request.url!.path == "/revoke" ? .json(200, "") : .json(200, "{}", delay: 0.2)
        }
        let app = CompanionAppModel(stateStore: fixture.store, tokenStore: { fixture.tokens },
            configuration: { .init(clientID: "synthetic-client") }, session: session(network))
        app.refresh()
        let deadline = Date().addingTimeInterval(2)
        while network.calls == 0 && Date() < deadline { await Task.yield() }
        XCTAssertEqual(app.activity, .refreshing)
        await app.signOut()
        try await Task.sleep(for: .milliseconds(250))
        XCTAssertNil(try fixture.tokens.load())
        XCTAssertEqual(fixture.store.load(), .initial)
        XCTAssertEqual(app.state, .initial)
        XCTAssertEqual(app.activity, .idle)
        XCTAssertFalse(app.signOutCleanupFailed)
    }

    func testConcurrentRenewalCannotRestoreTokensEvenWhenDeletionFails() async throws {
        for failDelete in [false, true] {
            let fixture = try SyncFixture(); defer { fixture.clear() }
            try prepare(fixture, expired: true)
            let network = SyncNetwork()
            network.handler = { _ in .json(200, "", delay: 0.15) }
            var resume: CheckedContinuation<OAuthTokenSet, Never>?
            let concurrentSync = fixture.engine(network, renew: { _, _ in
                await withCheckedContinuation { resume = $0 }
            })
            let pending = Task { await concurrentSync.refresh(.manual) }
            let deadline = Date().addingTimeInterval(2)
            while resume == nil && Date() < deadline { await Task.yield() }
            guard let renewal = resume else { return XCTFail("Expected an in-flight renewal") }
            let original = try fixture.tokens.load()
            let tokens = OAuthTokenStore(read: { fixture.memory.read() }, write: { fixture.memory.write($0) }, delete: {
                if failDelete { throw CocoaError(.fileWriteNoPermission) }
                fixture.memory.write(nil)
            })
            let app = model(fixture, network, tokens: tokens)
            let signingOut = Task { await app.signOut() }
            while network.calls == 0 { await Task.yield() }
            renewal.resume(returning: fixture.credentials())
            let result = await pending.value
            XCTAssertEqual(try fixture.tokens.load(), original, "The fence must reject renewal before cleanup runs")
            await signingOut.value
            XCTAssertFalse(result.didCommit)
            XCTAssertEqual(try fixture.tokens.load(), failDelete ? original : nil)
            XCTAssertEqual(fixture.store.load(), .initial)
            XCTAssertEqual(network.calls, 1, "Only revocation may run; the stale renewal must not fetch")
        }
    }
}

@MainActor
final class DeviceSyncTests: XCTestCase {
    private func client(_ network: SyncNetwork) -> GoogleHealthClient {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [SyncProtocol.self]
        SyncProtocol.network = network
        return GoogleHealthClient(baseURL: URL(string: "https://health.googleapis.com/v4/")!,
                                  session: URLSession(configuration: config))
    }

    private func enableDiagnostics(_ f: SyncFixture) throws {
        try f.tokens.save(OAuthTokenSet(accessToken: "", refreshToken: "", accessTokenExpiration: .distantFuture,
            refreshTokenExpiration: nil, grantedScopes: Set(GoogleHealthScope.requested), healthUserID: "health-fixture"))
    }

    private func state(at date: Date, calendar: Calendar, sync: Date?, complete: Bool = true,
                       steps: MetricState<DailyMetricValue> = .noData,
                       restingHeartRate: MetricState<DailyMetricValue> = .noData,
                       permissions: MetricPermissions = MetricPermissions([.steps])) -> SavedHealthState {
        let snapshot = HealthSnapshot(steps: steps, sleep: .noData, restingHeartRate: restingHeartRate,
                                      hrv: .noData, lastSuccessfulUpdate: date)
        return SavedHealthState(content: .data(CurrentHealthData(snapshot: snapshot, lastSyncIssue: nil)), permissions: permissions,
            hasVerifiedIdentity: true,
            deviceSync: DeviceSyncDiagnostic(lastSyncTime: sync, checkedAt: date, isComplete: complete))
    }

    func testHintRequiresCompleteCurrentDiagnosticAndMissingAuthorizedData() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "America/Chicago")!
        let date = calendar.date(from: DateComponents(year: 2026, month: 11, day: 3, hour: 10))!
        let yesterday = calendar.startOfDay(for: date).addingTimeInterval(-1)
        let missing = state(at: date, calendar: calendar, sync: yesterday)
        XCTAssertTrue(missing.showsDeviceSyncHint(at: date, calendar: calendar, includeHeartRate: false))
        for lastSync in [date, date.addingTimeInterval(1)] {
            XCTAssertFalse(state(at: date, calendar: calendar, sync: lastSync)
                .showsDeviceSyncHint(at: date, calendar: calendar, includeHeartRate: false))
        }
        XCTAssertFalse(state(at: date, calendar: calendar, sync: yesterday, complete: false)
            .showsDeviceSyncHint(at: date, calendar: calendar, includeHeartRate: false))
        XCTAssertFalse(missing.showsDeviceSyncHint(at: date.addingTimeInterval(3600), calendar: calendar, includeHeartRate: false))
        let tomorrow = calendar.date(byAdding: .day, value: 1, to: calendar.startOfDay(for: date))!
        XCTAssertFalse(missing.showsDeviceSyncHint(at: tomorrow, calendar: calendar, includeHeartRate: false))
        XCTAssertFalse(missing.replacing(permissions: MetricPermissions.none)
            .showsDeviceSyncHint(at: date, calendar: calendar, includeHeartRate: false))
        let zero = state(at: date, calendar: calendar, sync: yesterday,
                         steps: .value(DailyMetricValue(value: 0, sourceDay: LocalDay(date: date, calendar: calendar))))
        XCTAssertFalse(zero.showsDeviceSyncHint(at: date, calendar: calendar, includeHeartRate: false))
        let issue = missing.replacing(content: .data(CurrentHealthData(snapshot: HealthSnapshot(steps: .noData,
            sleep: .noData, restingHeartRate: .noData, hrv: .noData, lastSuccessfulUpdate: date), lastSyncIssue: .offline)))
        XCTAssertFalse(issue.showsDeviceSyncHint(at: date, calendar: calendar, includeHeartRate: false))
        let yesterdayRHR = missing.replacing(content: .data(CurrentHealthData(snapshot: HealthSnapshot(steps: .noData, sleep: .noData,
                restingHeartRate: .value(DailyMetricValue(value: 60, sourceDay: LocalDay(date: yesterday, calendar: calendar))),
                hrv: .noData, lastSuccessfulUpdate: date), lastSyncIssue: nil)),
            permissions: MetricPermissions([.restingHeartRate]))
        XCTAssertFalse(yesterdayRHR.hasMissingData(at: date, calendar: calendar, includeHeartRate: false))
    }

    func testChartOnlyMissingDataCanShowDiagnostic() throws {
        let f = try SyncFixture(); defer { f.clear() }
        let date = f.clock.date
        let calendar = HealthCalendar.local
        let state = state(at: date, calendar: calendar, sync: date.addingTimeInterval(-86400),
                          steps: .value(DailyMetricValue(value: 10, sourceDay: LocalDay(date: date, calendar: calendar))),
                          restingHeartRate: .value(DailyMetricValue(value: 60, sourceDay: LocalDay(date: date, calendar: calendar))),
                          permissions: MetricPermissions([.steps, .restingHeartRate]))
            .replacing(heartRateChart: HeartRateChartCache(reading: HeartRateDay(aggregationSeconds: 300, day: LocalDay(date: date, calendar: calendar),
                timeZoneIdentifier: calendar.timeZone.identifier, intervals: []), lastSuccessfulUpdate: date))
        XCTAssertTrue(state.showsDeviceSyncHint(at: date, calendar: calendar, includeHeartRate: true))
        XCTAssertFalse(state.showsDeviceSyncHint(at: date, calendar: calendar, includeHeartRate: false))
    }

    func testScalesDoNotAffectTrackerSyncAndUnknownDeviceTypesAreIncomplete() async throws {
        let date = ISO8601DateFormatter().date(from: "2026-11-03T16:00:00Z")!
        let network = SyncNetwork()
        network.handler = { _ in .json(200, #"{"pairedDevices":[{"deviceType":"SCALE"},{"deviceType":"TRACKER","lastSyncTime":"2026-11-02T15:00:00Z"}]}"#) }
        let diagnostic = try await client(network).deviceSync(at: date, accessToken: "")
        XCTAssertTrue(diagnostic.isComplete)
        network.handler = { _ in .json(200, #"{"pairedDevices":[{"deviceType":"NEW_TYPE","lastSyncTime":"2026-11-02T15:00:00Z"}]}"#) }
        let unknown = try await client(network).deviceSync(at: date, accessToken: "")
        XCTAssertFalse(unknown.isComplete)
    }

    func testPaginationUsesLatestDeviceAndDoesNotPersistIdentifiers() async throws {
        let network = SyncNetwork()
        network.handler = { request in
            XCTAssertEqual(request.httpMethod, "GET")
            XCTAssertEqual(request.url?.path, "/v4/users/me/pairedDevices")
            if request.url!.query!.contains("pageToken=next") {
                return .json(200, #"{"pairedDevices":[{"deviceType":"TRACKER","lastSyncTime":"2026-11-03T15:00:00.123Z","macAddress":"private","name":"private"}]}"#)
            }
            return .json(200, #"{"pairedDevices":[{"deviceType":"TRACKER","lastSyncTime":"2026-11-02T15:00:00Z"}],"nextPageToken":"next"}"#)
        }
        let date = ISO8601DateFormatter().date(from: "2026-11-03T16:00:00Z")!
        let diagnostic = try await client(network).deviceSync(at: date, accessToken: "")
        XCTAssertTrue(diagnostic.isComplete)
        XCTAssertEqual(diagnostic.lastSyncTime!.timeIntervalSince(date), -3599.877, accuracy: 0.001)
        XCTAssertEqual(network.calls, 2)
        let saved = String(decoding: try JSONEncoder().encode(diagnostic), as: UTF8.self)
        XCTAssertFalse(saved.contains("private"))
        XCTAssertFalse(saved.contains("macAddress"))
    }

    func testEmptyIncompleteMalformedAndFutureDeviceTimesAreUnknown() async throws {
        let date = ISO8601DateFormatter().date(from: "2026-11-03T16:00:00Z")!
        for body in ["{}", #"{"pairedDevices":[]}"#,
                     #"{"pairedDevices":[{}]}"#,
                     #"{"pairedDevices":[{"deviceType":"TRACKER","lastSyncTime":"bad"}]}"#,
                     #"{"pairedDevices":[{"deviceType":"TRACKER","lastSyncTime":"2026-11-04T15:00:00Z"}]}"#,
                     #"{"pairedDevices":[{"deviceType":"TRACKER","lastSyncTime":"2026-11-02T15:00:00Z"},{}]}"#] {
            let network = SyncNetwork()
            network.handler = { _ in .json(200, body) }
            let diagnostic = try await client(network).deviceSync(at: date, accessToken: "")
            XCTAssertFalse(diagnostic.isComplete)
        }
    }

    func testRepeatedPageTokenFailsWithoutLooping() async throws {
        let network = SyncNetwork()
        network.handler = { _ in .json(200, #"{"nextPageToken":"same"}"#) }
        do {
            _ = try await client(network).deviceSync(at: Date(), accessToken: "")
            XCTFail("Expected invalid pagination")
        } catch { XCTAssertEqual(error as? GoogleHealthClientError, .invalidResponse) }
        XCTAssertEqual(network.calls, 2)
    }

    func testConnectionAndManualRefreshCheckDeviceSyncWithCompleteAuthorizedData() async throws {
        let f = try SyncFixture(); defer { f.clear() }
        f.clock.date = HealthCalendar.local.date(from: DateComponents(year: 2026, month: 2, day: 26, hour: 12))!
        try enableDiagnostics(f)
        try f.store.update { $0 = $0.replacing(permissions: MetricPermissions([.steps])) }
        let network = SyncNetwork()
        network.handler = { request in
            request.url!.path.hasSuffix("pairedDevices")
                ? .json(200, #"{"pairedDevices":[{"deviceType":"TRACKER","lastSyncTime":"2026-02-25T12:00:00Z"}]}"#)
                : .json(200, GoogleHealthFixtures.documentedSteps)
        }
        let engine = f.engine(network)
        for reason in [SyncReason.connection, .manual] {
            let result = await engine.refresh(reason)
            XCTAssertTrue(result.didCommit)
            XCTAssertTrue(result.state.deviceSync?.isComplete == true)
            XCTAssertFalse(result.state.hasMissingData(at: f.clock.date, calendar: HealthCalendar.local, includeHeartRate: false))
            XCTAssertFalse(result.state.showsDeviceSyncHint(at: f.clock.date, calendar: HealthCalendar.local, includeHeartRate: false))
        }
        XCTAssertEqual(network.calls, 4, "Each explicit update checks health and device sync, even with a current diagnostic")
        f.clock.date = f.clock.date.addingTimeInterval(301)
        _ = await engine.refresh(.launch)
        XCTAssertEqual(network.calls, 5, "Automatic updates with complete readings skip device diagnostics")
    }

    func testSuccessfulDiagnosticCacheAndManualRefresh() async throws {
        let f = try SyncFixture(); defer { f.clear() }
        try enableDiagnostics(f)
        let network = SyncNetwork()
        network.handler = { request in
            request.url!.path.hasSuffix("pairedDevices")
                ? .json(200, #"{"pairedDevices":[{"deviceType":"TRACKER","lastSyncTime":"2026-10-29T12:00:00Z"}]}"#) : .json(200, "{}")
        }
        let engine = f.engine(network)
        let first = await engine.refresh(.manual)
        XCTAssertTrue(first.didCommit)
        XCTAssertNil(first.failure)
        XCTAssertTrue(first.state.showsDeviceSyncHint(at: f.clock.date, calendar: HealthCalendar.local, includeHeartRate: false))
        XCTAssertEqual(network.calls, 5)
        f.clock.date = f.clock.date.addingTimeInterval(301)
        _ = await engine.refresh(.launch)
        XCTAssertEqual(network.calls, 9, "An automatic health update can reuse a current diagnostic")
        _ = await engine.refresh(.manual)
        XCTAssertEqual(network.calls, 14, "Manual refresh must recheck device sync")
        f.clock.date = f.clock.date.addingTimeInterval(3601)
        _ = await engine.refresh(.launch)
        XCTAssertEqual(network.calls, 19)
    }

    func testDiagnosticFailureAndTimeoutPreserveHealthCommitAndInvalidateHint() async throws {
        for delay in [0.0, 4.0] {
            let f = try SyncFixture(); defer { f.clear() }
            try enableDiagnostics(f)
            let previous = DeviceSyncDiagnostic(lastSyncTime: f.clock.date.addingTimeInterval(-86400), checkedAt: f.clock.date, isComplete: true)
            try f.store.update { $0 = $0.replacing(deviceSync: previous) }
            let network = SyncNetwork()
            network.handler = { request in
                request.url!.path.hasSuffix("pairedDevices") ? .json(delay == 0 ? 403 : 200, "{}", delay: delay) : .json(200, "{}")
            }
            let start = Date()
            let result = await f.engine(network).refresh(.manual)
            XCTAssertLessThan(Date().timeIntervalSince(start), 3.8)
            XCTAssertTrue(result.didCommit)
            XCTAssertNil(result.failure)
            XCTAssertEqual(result.state.sync.failureCount, 0)
            XCTAssertFalse(result.state.deviceSync?.isComplete ?? true)
            XCTAssertFalse(result.state.showsDeviceSyncHint(at: f.clock.date, calendar: HealthCalendar.local, includeHeartRate: false))
            guard case let .data(data) = result.state.content else { return XCTFail("Missing successful snapshot") }
            XCTAssertEqual(data.snapshot.lastSuccessfulUpdate, f.clock.date)
            XCTAssertNil(data.lastSyncIssue)
        }
    }

    func testMissingSettingsScopeSkipsRequestAndClearsOldDiagnostic() async throws {
        let f = try SyncFixture(); defer { f.clear() }
        try f.store.update { $0 = $0.replacing(deviceSync: DeviceSyncDiagnostic(lastSyncTime: f.clock.date.addingTimeInterval(-86400), checkedAt: f.clock.date, isComplete: true)) }
        let network = SyncNetwork()
        let result = await f.engine(network).refresh(.manual)
        XCTAssertTrue(result.didCommit)
        XCTAssertNil(result.failure)
        XCTAssertEqual(network.calls, 4)
        XCTAssertFalse(result.state.deviceSync?.isComplete ?? true)
    }

    func testSignOutDuringDiagnosticRejectsLateResult() async throws {
        let f = try SyncFixture(); defer { f.clear() }
        try enableDiagnostics(f)
        let network = SyncNetwork()
        network.handler = { request in
            request.url!.path.hasSuffix("pairedDevices")
                ? .json(200, #"{"pairedDevices":[{"deviceType":"TRACKER","lastSyncTime":"2026-10-29T12:00:00Z"}]}"#, delay: 0.2) : .json(200, "{}")
        }
        let engine = f.engine(network)
        let task = Task { await engine.refresh(.manual) }
        let deadline = Date().addingTimeInterval(2)
        while network.calls < 5 && Date() < deadline { await Task.yield() }
        XCTAssertEqual(network.calls, 5)
        try f.store.clear(removingTokens: { try f.tokens.clear() })
        _ = await task.value
        XCTAssertEqual(f.store.load(), .initial)
    }

    func testLegacyStateDecodesWithoutDiagnostic() throws {
        let f = try SyncFixture(); defer { f.clear() }
        let data = try JSONEncoder().encode(f.store.load())
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        json.removeValue(forKey: "deviceSync")
        let old = try JSONDecoder().decode(SavedHealthState.self, from: JSONSerialization.data(withJSONObject: json))
        XCTAssertNil(old.deviceSync)
    }
}
