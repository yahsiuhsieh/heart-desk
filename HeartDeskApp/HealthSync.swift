import Foundation

// Provider Retry-After values are never persisted with an HTTP response or credential.
enum HTTPRetryDelay {
    static func parse(_ value: String?, at now: Date = Date()) -> TimeInterval? {
        guard let value else { return nil }
        if let seconds = Double(value), seconds.isFinite, seconds >= 0 { return seconds }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        return formatter.date(from: value).map { max(0, $0.timeIntervalSince(now)) }
    }
}

enum SyncReason: Sendable {
    case connection, launch, manual
    var budget: TimeInterval { 40 }
    var freshnessInterval: TimeInterval { 300 }
    var forcesFetch: Bool { self == .connection || self == .manual }
}

enum SyncFailure: Equatable, Sendable {
    case offline, updateFailed, reconnectRequired, permissionRequired, configurationUnavailable, storageUnavailable
}

struct SyncResult: Sendable {
    let state: SavedHealthState
    let didCommit: Bool
    let failure: SyncFailure?
    let coalesced: Bool
}

// MainActor protects task ownership. A file lease prevents overlapping work across app instances.
@MainActor
final class HealthSync {
    private enum Target { case metrics, heartRate, history, diagnostics }
    enum FetchError: Error { case permission(MetricKind), noPermission }
    typealias HistoryWork = @MainActor (GoogleHealthClient, OAuthTokenSet, SavedHealthState) async throws -> Void
    private let store: HealthStateStore?
    private let tokenStore: () throws -> OAuthTokenStore
    private let configuration: () throws -> GoogleHealthConfiguration
    private let session: URLSession
    private let now: () -> Date
    private let jitter: () -> TimeInterval
    private let renew: @MainActor (GoogleHealthAuthorizer, OAuthTokenSet) async throws -> OAuthTokenSet
    private let budget: (SyncReason) -> TimeInterval
    private var inFlight: Task<SyncResult, Never>?
    private var flightID = UUID()
    private var activeTarget = Target.metrics
    private var coreCommittedDuringFlight = false
    private(set) var heartRateChartEnabled = true
    private var historyWork: HistoryWork?

    func configureDashboard(historyWork: @escaping HistoryWork) {
        self.historyWork = historyWork
    }

    func setHeartRateChartEnabled(_ enabled: Bool) {
        heartRateChartEnabled = enabled
        // Don't interrupt a core-metric update when only the chart is switched off.
        if !enabled, activeTarget == .heartRate, historyWork == nil { cancel() }
    }

    init(store: HealthStateStore? = HealthStateStore(),
         tokenStore: @escaping () throws -> OAuthTokenStore = { OAuthTokenStore(keychain: try AppKeychain()) },
         configuration: @escaping () throws -> GoogleHealthConfiguration = { try .load() },
         session: URLSession = GoogleHealthHTTP.makeSession(),
         now: @escaping () -> Date = Date.init,
         jitter: @escaping () -> TimeInterval = { Double.random(in: 0...1) },
         renew: @escaping @MainActor (GoogleHealthAuthorizer, OAuthTokenSet) async throws -> OAuthTokenSet = { try await $0.refresh($1) },
         budget: @escaping (SyncReason) -> TimeInterval = { $0.budget }) {
        self.store = store; self.tokenStore = tokenStore; self.configuration = configuration
        self.session = session; self.now = now; self.jitter = jitter
        self.renew = renew; self.budget = budget
    }

    func cancel() { inFlight?.cancel(); inFlight = nil; flightID = UUID() }

    func refresh(_ reason: SyncReason, includeHeartRate: Bool = false, includeHistory: Bool = false) async -> SyncResult {
        if let inFlight { return await inFlight.value }
        let id = UUID()
        flightID = id
        let task = Task { await self.boundedRefresh(reason, includeHeartRate: includeHeartRate,
                                                   includeHistory: includeHistory) }
        inFlight = task
        let result = await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
        if flightID == id { inFlight = nil }
        return result
    }

    private func boundedRefresh(_ reason: SyncReason, includeHeartRate: Bool, includeHistory: Bool) async -> SyncResult {
        guard let store else { return result(.initial, failure: .storageUnavailable) }
        let initial = store.load()
        guard initial.hasVerifiedIdentity else { return result(initial) }
        activeTarget = .metrics
        coreCommittedDuringFlight = false
        let work = Task { try await self.perform(reason, includeHeartRate: includeHeartRate, includeHistory: includeHistory, store: store) }
        let timer = Task {
            try? await Task.sleep(for: .seconds(budget(reason)))
            if !Task.isCancelled { work.cancel() }
        }
        defer { timer.cancel() }
        do {
            return try await withTaskCancellationHandler { try await work.value } onCancel: { work.cancel() }
        } catch {
            if Task.isCancelled { return result(store.load()) }
            if activeTarget == .diagnostics || activeTarget == .history {
                return SyncResult(state: store.load(), didCommit: coreCommittedDuringFlight, failure: nil, coalesced: false)
            }
            if activeTarget == .heartRate {
                let current = store.load()
                guard current.connectionID == initial.connectionID, !current.needsReconnection,
                      heartRateChartEnabled else { return result(current) }
                return chartFailure(GoogleHealthClientError.requestFailed, expected: current, store: store,
                                    didCommit: coreCommittedDuringFlight)
            }
            // The bounded operation timed out. A reset/new connection cannot receive this error.
            return recordFailure(.updateFailed, expected: initial, permissions: nil, retryAfter: nil, store: store)
        }
    }

    private func perform(_ reason: SyncReason, includeHeartRate: Bool, includeHistory: Bool, store: HealthStateStore) async throws -> SyncResult {
        let started = now()
        let original = store.load()
        var lease: HealthStoreFileLock?
        var waited = false
        // Another app instance may be finishing a sync against the same cache.
        for _ in 0..<150 {
            try Task.checkCancellation()
            lease = try store.acquireSyncLease()
            if lease != nil { break }
            waited = true
            try await Task.sleep(for: .milliseconds(100))
        }
        guard let lease else { return result(store.load(), coalesced: true) }
        defer { withExtendedLifetime(lease) {} }
        var baseline = store.load()
        guard baseline.hasVerifiedIdentity else { return result(baseline) }
        if waited, baseline != original, baseline.connectionID == original.connectionID,
           case let .data(data) = baseline.content, data.snapshot.lastSuccessfulUpdate >= started,
           isFresh(baseline, reason: .launch),
           !needsHeartRate(baseline, reason: .launch, requested: includeHeartRate), !includeHistory {
            return result(baseline, coalesced: true)
        }
        if baseline.sync.reconnectRequired { return result(baseline, failure: .reconnectRequired) }
        if let next = baseline.sync.nextAttempt, next > now() { return result(baseline) }
        var targets: [Target] = []
        if reason.forcesFetch || !isFresh(baseline, reason: reason) {
            if MetricKind.allCases.contains(where: baseline.permissions.allows) { targets.append(.metrics) }
        }
        if needsHeartRate(baseline, reason: reason, requested: includeHeartRate) { targets.append(.heartRate) }
        if includeHistory, historyWork != nil { targets.append(.history) }
        guard !targets.isEmpty else { return result(baseline) }

        var permissions = baseline.permissions
        var tokens: OAuthTokenSet
        let credentials: OAuthTokenStore
        let config: GoogleHealthConfiguration
        do {
            credentials = try tokenStore()
            guard let stored = try credentials.load(), stored.healthUserID != nil else {
                return recordFailure(.reconnectRequired, expected: baseline, permissions: nil, retryAfter: nil, store: store)
            }
            tokens = stored
            config = try configuration()
        } catch GoogleHealthOAuthError.missingConfiguration, GoogleHealthOAuthError.missingClientSecret {
            return recordFailure(.configurationUnavailable, expected: baseline, permissions: nil, retryAfter: nil, store: store)
        } catch {
            return recordFailure(.updateFailed, expected: baseline, permissions: nil, retryAfter: nil, store: store)
        }
        let authorizer = GoogleHealthAuthorizer(configuration: config, session: session)
        let client = GoogleHealthClient(baseURL: config.healthAPIBaseURL, session: session)
        var recoveredAuthentication = false
        var retries = 0
        var didCommit = false
        while let target = targets.first {
            activeTarget = target
            if target == .heartRate, !heartRateChartEnabled || !permissions.allows(.restingHeartRate) {
                targets.removeFirst()
                continue
            }
            try Task.checkCancellation()
            do {
                if tokens.accessTokenExpiration <= now().addingTimeInterval(60) {
                    if let expiry = tokens.refreshTokenExpiration, expiry <= now() {
                        throw GoogleHealthOAuthError.refreshUnavailable
                    }
                    let previousTokens = tokens
                    let refreshed = try await renew(authorizer, tokens)
                    try Task.checkCancellation()
                    var accepted = false
                    baseline = try store.update { current in
                        guard current == baseline, try credentials.load() == previousTokens else { return }
                        try credentials.save(refreshed)
                        let granted = GoogleHealthScope.permissions(from: refreshed.grantedScopes)
                        permissions = MetricPermissions(Set(current.permissions.grantedMetrics).intersection(granted.grantedMetrics))
                        current = current.replacing(permissions: permissions)
                        accepted = true
                    }
                    guard accepted else { return result(store.load(), coalesced: true) }
                    tokens = refreshed
                    recoveredAuthentication = true
                }
                let snapshot: HealthSnapshot?
                let chart: HeartRateChartCache?
                if target == .metrics {
                    snapshot = try await fetch(client: client, tokens: tokens, state: baseline)
                    chart = nil
                } else if target == .heartRate {
                    snapshot = nil
                    let reading = try await client.heartRateToday(at: now(), calendar: HealthCalendar.local,
                        accessToken: tokens.accessToken, shouldContinue: { self.heartRateChartEnabled })
                    if !heartRateChartEnabled { targets.removeFirst(); continue }
                    chart = HeartRateChartCache(reading: reading, lastSuccessfulUpdate: now())
                } else {
                    try await historyWork?(client, tokens, baseline)
                    try Task.checkCancellation()
                    guard store.load() == baseline, try credentials.load() == tokens else { return result(store.load(), coalesced: true) }
                    targets.removeFirst()
                    continue
                }
                try Task.checkCancellation()
                var committed = false
                let updated = try store.update { current in
                    guard current == baseline, try credentials.load() == tokens else { return }
                    if let snapshot {
                        current = current.replacing(content: .data(CurrentHealthData(snapshot: snapshot, lastSyncIssue: nil)), sync: .initial)
                    } else if let chart, heartRateChartEnabled {
                        current = current.replacing(heartRateChart: chart)
                    } else { return }
                    committed = true
                }
                guard committed else { return result(updated, coalesced: true) }
                if target == .metrics {
                    coreCommittedDuringFlight = true
                }
                didCommit = true
                baseline = updated
                targets.removeFirst()
                retries = 0
            } catch is CancellationError {
                if target == .heartRate, !heartRateChartEnabled, !Task.isCancelled {
                    targets.removeFirst()
                    continue
                }
                throw CancellationError()
            }
            catch GoogleHealthClientError.authenticationRequired where !recoveredAuthentication {
                // Exactly one on-demand token recovery, never an endless 401/refresh loop.
                recoveredAuthentication = true
                do {
                    let previous = tokens
                    guard store.load() == baseline, try credentials.load() == previous else { return result(store.load(), coalesced: true) }
                    let refreshed = try await renew(authorizer, previous)
                    try Task.checkCancellation()
                    var accepted = false
                    baseline = try store.update { current in
                        guard current == baseline, try credentials.load() == previous else { return }
                        try credentials.save(refreshed)
                        permissions = MetricPermissions(Set(current.permissions.grantedMetrics).intersection(GoogleHealthScope.permissions(from: refreshed.grantedScopes).grantedMetrics))
                        current = current.replacing(permissions: permissions)
                        accepted = true
                    }
                    guard accepted else { return result(store.load(), coalesced: true) }
                    tokens = refreshed
                    continue
                } catch is CancellationError { throw CancellationError() }
                catch {
                    if target == .history { return historyFailure(error, expected: baseline, store: store, didCommit: didCommit) }
                    if target == .heartRate {
                        return chartFailure(error, expected: baseline, store: store, didCommit: didCommit)
                    }
                    return handle(error, baseline: baseline, permissions: permissions, store: store)
                }
            } catch {
                if target == .history { return historyFailure(error, expected: baseline, store: store, didCommit: didCommit) }
                if target == .heartRate, (error as? GoogleHealthClientError) == .missingOAuthScope {
                    return handle(FetchError.permission(.restingHeartRate), baseline: baseline,
                                  permissions: permissions, store: store)
                }
                let delay = retryDelay(error)
                // Retry transient server failures up to twice within the refresh budget.
                // Keep rate limits and longer Retry-After values for the next refresh.
                if let delay, retries < 2,
                   delay < 5, now().timeIntervalSince(started) + pow(2, Double(retries)) + 2 < budget(reason) {
                    let pause = max(delay, pow(2, Double(retries))) + jitter()
                    retries += 1
                    try await Task.sleep(for: .seconds(pause))
                    continue
                }
                if target == .heartRate {
                    return chartFailure(error, expected: baseline, store: store, didCommit: didCommit)
                }
                return handle(error, baseline: baseline, permissions: permissions, store: store)
            }
        }
        activeTarget = .diagnostics
        await updateDeviceSync(client: client, tokens: tokens, credentials: credentials,
                               expected: baseline, reason: reason, includeHeartRate: includeHeartRate, store: store)
        return SyncResult(state: store.load(), didCommit: didCommit, failure: nil, coalesced: false)
    }

    private func updateDeviceSync(client: GoogleHealthClient, tokens: OAuthTokenSet,
                                  credentials: OAuthTokenStore, expected: SavedHealthState,
                                  reason: SyncReason, includeHeartRate: Bool, store: HealthStateStore) async {
        let date = now()
        let calendar = HealthCalendar.local
        guard !Task.isCancelled else { return }
        let explicitCheck = reason == .connection || reason == .manual
        guard explicitCheck || expected.hasMissingData(at: date, calendar: calendar,
                                                       includeHeartRate: includeHeartRate) else { return }
        let permitted = tokens.grantedScopes.contains(GoogleHealthScope.settings)
        if !permitted && expected.deviceSync == nil { return }
        if permitted, !explicitCheck, expected.deviceSync?.isCurrent(at: date, calendar: calendar) == true { return }
        // Invalidate first: cancellation, timeout and failed diagnostics must not expose an old hint.
        let unknown = DeviceSyncDiagnostic(lastSyncTime: nil, checkedAt: date, isComplete: false)
        var invalidated = false
        guard let baseline = try? store.update({ current in
            guard current == expected, try credentials.load() == tokens else { return }
            current = current.replacing(deviceSync: unknown)
            invalidated = true
        }), invalidated else { return }
        guard permitted else { return }
        let diagnostic = await withTaskGroup(of: DeviceSyncDiagnostic?.self) { group in
            group.addTask { try? await client.deviceSync(at: date, accessToken: tokens.accessToken) }
            group.addTask {
                try? await Task.sleep(for: .seconds(3))
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
        guard !Task.isCancelled, let diagnostic else { return }
        _ = try? store.update { current in
            guard current == baseline, try credentials.load() == tokens else { return }
            current = current.replacing(deviceSync: diagnostic)
        }
    }

    private func needsHeartRate(_ state: SavedHealthState, reason: SyncReason, requested: Bool) -> Bool {
        guard requested, heartRateChartEnabled, state.permissions.allows(.restingHeartRate),
              !(state.heartRateChart?.nextAttempt.map { $0 > now() } ?? false) else { return false }
        return reason == .manual || !(state.heartRateChart?.isFresh(at: now(), calendar: HealthCalendar.local) ?? false)
    }

    private func chartFailure(_ error: Error, expected: SavedHealthState, store: HealthStateStore,
                              didCommit: Bool = false) -> SyncResult {
        if (error as? GoogleHealthClientError) == .authenticationRequired
            || (error as? GoogleHealthClientError) == .accountNotLinked
            || (error as? GoogleHealthOAuthError) == .refreshUnavailable {
            return handle(error, baseline: expected, permissions: expected.permissions, store: store)
        }
        do {
            let state = try store.update { current in
                guard current == expected, heartRateChartEnabled else { return }
                var chart = current.heartRateChart ?? HeartRateChartCache()
                chart.lastSyncIssue = GoogleHealthClientError.isOffline(error) ? .offline : .updateFailed
                chart.failureCount = min(chart.failureCount + 1, 20)
                let delay = GoogleHealthClientError.isOffline(error) ? 30
                    : max(retryDelay(error) ?? 0, min(3600, 30 * pow(2, Double(chart.failureCount - 1))))
                chart.nextAttempt = now().addingTimeInterval(delay)
                // A provider Retry-After applies to all requests sharing this account.
                var sync = current.sync
                if let delay = retryDelay(error) {
                    sync.nextAttempt = max(sync.nextAttempt ?? .distantPast, now().addingTimeInterval(max(30, delay)))
                }
                current = current.replacing(sync: sync, heartRateChart: chart)
            }
            return SyncResult(state: state, didCommit: didCommit, failure: nil, coalesced: false)
        } catch { return result(store.load(), failure: .storageUnavailable) }
    }

    private func historyFailure(_ error: Error, expected: SavedHealthState, store: HealthStateStore,
                                didCommit: Bool) -> SyncResult {
        if case FetchError.permission = error { return handle(error, baseline: expected, permissions: expected.permissions, store: store) }
        if (error as? GoogleHealthClientError) == .authenticationRequired
            || (error as? GoogleHealthClientError) == .accountNotLinked
            || (error as? GoogleHealthOAuthError) == .refreshUnavailable {
            return handle(error, baseline: expected, permissions: expected.permissions, store: store)
        }
        // History errors have their own UI/freshness. Only the shared cooldown crosses surfaces.
        _ = try? store.update { current in
            guard current == expected else { return }
            var sync = current.sync
            let offline = GoogleHealthClientError.isOffline(error)
            sync.failureCount = offline ? 0 : min(sync.failureCount + 1, 20)
            let backoff = offline ? 30 : min(3600, 30 * pow(2, Double(sync.failureCount - 1)) + jitter() * 15)
            let delay = max(backoff, retryDelay(error) ?? 0)
            sync.nextAttempt = max(sync.nextAttempt ?? .distantPast, now().addingTimeInterval(delay))
            current = current.replacing(sync: sync)
        }
        return SyncResult(state: store.load(), didCommit: didCommit, failure: nil, coalesced: false)
    }

    private func fetch(client: GoogleHealthClient, tokens: OAuthTokenSet, state: SavedHealthState) async throws -> HealthSnapshot {
        let metrics = MetricKind.allCases
        guard metrics.contains(where: state.permissions.allows) else { throw FetchError.noPermission }
        let date = now()
        let calendar = HealthCalendar.local
        var steps: MetricState<DailyMetricValue> = .noData
        var sleep: MetricState<SleepSession> = .noData
        var rhr: MetricState<DailyMetricValue> = .noData
        var hrv: MetricState<DailyMetricValue> = .noData
        for metric in metrics where state.permissions.allows(metric) {
            try Task.checkCancellation()
            do {
                switch metric {
                case .steps: steps = try await client.steps(for: LocalDay(date: date, calendar: calendar), calendar: calendar, accessToken: tokens.accessToken)
                case .sleep: sleep = try await client.sleep(at: date, calendar: calendar, accessToken: tokens.accessToken)
                case .restingHeartRate: rhr = try await client.restingHeartRate(at: date, calendar: calendar, accessToken: tokens.accessToken)
                case .hrv: hrv = try await client.hrv(at: date, calendar: calendar, accessToken: tokens.accessToken)
                }
            } catch GoogleHealthClientError.missingOAuthScope { throw FetchError.permission(metric) }
        }
        return HealthSnapshot(steps: steps, sleep: sleep, restingHeartRate: rhr, hrv: hrv,
                              lastSuccessfulUpdate: now()).applyingPermissions(state.permissions)
    }

    private func handle(_ error: Error, baseline: SavedHealthState, permissions: MetricPermissions, store: HealthStateStore) -> SyncResult {
        if Task.isCancelled { return result(store.load()) }
        if (error as? GoogleHealthClientError) == .accountNotLinked {
            do {
                var state = store.load()
                state = try store.update { current in
                    guard current == baseline else { return }
                    try? tokenStore().clear()
                    current = SavedHealthState(content: .accountNotLinked)
                }
                return result(state)
            } catch { return result(store.load(), failure: .storageUnavailable) }
        }
        if case let FetchError.permission(metric) = error {
            let remaining = Set(permissions.grantedMetrics).subtracting(GoogleHealthScope.metrics(for: metric))
            return recordFailure(.permissionRequired, expected: baseline, permissions: MetricPermissions(remaining), retryAfter: nil, store: store)
        }
        if case FetchError.noPermission = error { return result(store.load(), failure: .permissionRequired) }
        if (error as? GoogleHealthClientError) == .authenticationRequired || (error as? GoogleHealthOAuthError) == .refreshUnavailable {
            return recordFailure(.reconnectRequired, expected: baseline, permissions: permissions, retryAfter: nil, store: store)
        }
        let offline = GoogleHealthClientError.isOffline(error)
        return recordFailure(offline ? .offline : .updateFailed, expected: baseline, permissions: permissions,
                             retryAfter: retryDelay(error), store: store)
    }

    private func recordFailure(_ failure: SyncFailure, expected: SavedHealthState, permissions: MetricPermissions?,
                               retryAfter: TimeInterval?, store: HealthStateStore) -> SyncResult {
        do {
            let state = try store.update { current in
                guard current == expected else { return }
                var metadata = current.sync
                metadata.reconnectRequired = failure == .reconnectRequired
                if failure == .offline {
                    // A short shared cooldown prevents request storms without turning a
                    // flight or lost Wi-Fi into an hour-long lockout after reconnection.
                    metadata.failureCount = 0
                    metadata.nextAttempt = now().addingTimeInterval(30)
                } else {
                    metadata.failureCount = min(max(0, metadata.failureCount), 19) + 1
                    let backoff = min(3600, 30 * pow(2, Double(metadata.failureCount - 1)) + jitter() * 15)
                    metadata.nextAttempt = failure == .permissionRequired ? nil : now().addingTimeInterval(max(retryAfter ?? 0, backoff))
                }
                var content = current.content
                if case let .data(data) = content {
                    let issue: SyncIssue = failure == .offline ? .offline : failure == .reconnectRequired ? .reconnectRequired : .updateFailed
                    content = .data(CurrentHealthData(snapshot: data.snapshot, lastSyncIssue: issue))
                }
                current = current.replacing(content: content, permissions: permissions, sync: metadata)
            }
            return result(state, failure: failure)
        } catch { return result(store.load(), failure: .storageUnavailable) }
    }

    private func retryDelay(_ error: Error) -> TimeInterval? {
        if case let GoogleHealthClientError.retryable(after) = error { return after ?? 1 }
        if case let GoogleHealthOAuthError.retryable(after) = error { return after ?? 1 }
        return nil
    }

    private func isFresh(_ state: SavedHealthState, reason: SyncReason) -> Bool {
        guard case let .data(data) = state.content, data.lastSyncIssue == nil,
              now().timeIntervalSince(data.snapshot.lastSuccessfulUpdate) >= 0,
              now().timeIntervalSince(data.snapshot.lastSuccessfulUpdate) < reason.freshnessInterval,
              state.sync.needsFullSnapshot != true else { return false }
        let calendar = HealthCalendar.local
        // A recent pre-midnight commit must not suppress today's first Steps request.
        if state.permissions.allows(.steps),
           LocalDay(date: data.snapshot.lastSuccessfulUpdate, calendar: calendar) != LocalDay(date: now(), calendar: calendar) { return false }
        return true
    }

    private func result(_ state: SavedHealthState, failure: SyncFailure? = nil, coalesced: Bool = false) -> SyncResult {
        SyncResult(state: state, didCommit: false, failure: failure, coalesced: coalesced)
    }
}
