import Combine
import Foundation

@MainActor final class DashboardHistoryModel: ObservableObject {
    @Published private(set) var days: [HistoryDay] = []
    @Published private(set) var isSyncing = false
    @Published private(set) var notice: String?
    @Published private(set) var storageFailed = false
    @Published private(set) var progress: String?
    @Published private(set) var issue: SyncIssue?
    private let makeStore: (() throws -> DashboardHistoryStore)?
    private let removeStore: (() throws -> Void)?
    private let now: () -> Date
    private var store: DashboardHistoryStore?
    private var accountID: String?
    var manualRange: HistoryRange? {
        didSet { pendingManualRanges.removeAll() }
    }
    private var pendingManualRanges: [MetricKind: [HistoryRange]] = [:]
    var enabled: Bool { makeStore != nil }
    var statusText: String {
        if let notice { return notice }
        if isSyncing { return progress ?? "Updating history…" }
        return days.isEmpty ? "History is not loaded." : "History is limited to today and seven complete days."
    }

    init(makeStore: (() throws -> DashboardHistoryStore)? = nil,
         removeStore: (() throws -> Void)? = nil, now: @escaping () -> Date = Date.init) {
        self.makeStore = makeStore; self.removeStore = removeStore; self.now = now
    }

    private func openStore() throws -> DashboardHistoryStore? {
        if store == nil { store = try makeStore?() }
        return store
    }

    func load(accountID: String?) {
        self.accountID = accountID
        guard accountID != nil else { days = []; return }
        do {
            let store = try openStore()
            _ = try store?.read(accountID: accountID) // Verify ownership before pruning.
            let today = LocalDay(date: now(), calendar: HealthCalendar.local)
            try store?.prune(to: HistoryRange(start: today.adding(-7), end: today))
            days = try store?.read(accountID: accountID) ?? []
            if storageFailed { notice = nil; issue = nil }
            storageFailed = false
        } catch { failStorage() }
    }

    func clear() throws {
        days = []; accountID = nil; manualRange = nil
        do {
            do { try openStore()?.clear() }
            catch {
                guard let removeStore else { throw error }
                store = nil
                try removeStore()
            }
            storageFailed = false; notice = nil; issue = nil
        } catch { failStorage(); throw error }
    }

    func boundAccountID() throws -> String? { try openStore()?.boundAccountID() }

    func reload() { load(accountID: accountID) }

    func exportDays() throws -> [HistoryDay] {
        if storageFailed { throw CocoaError(.fileReadCorruptFile) }
        guard let accountID else { return [] }
        let store = try openStore()
        _ = try store?.read(accountID: accountID)
        let today = LocalDay(date: now(), calendar: HealthCalendar.local)
        try store?.prune(to: HistoryRange(start: today.adding(-7), end: today))
        return try store?.read(accountID: accountID) ?? []
    }

    private func failStorage() {
        storageFailed = true
        issue = .updateFailed
        days = []
        notice = "Saved history could not be read or written. Try again, or use Sign Out in Settings to remove local data and reconnect."
    }

    func synchronize(client: GoogleHealthClient, tokens: OAuthTokenSet, state: SavedHealthState,
                     at now: @escaping () -> Date,
                     commit: (_ write: () throws -> Void) throws -> Void) async throws {
        guard let owner = tokens.healthUserID, enabled else { return }
        load(accountID: owner)
        guard !storageFailed else { throw CocoaError(.fileReadCorruptFile) }
        guard let store = try openStore() else { return }
        let requested = manualRange
        let date = now()
        let today = LocalDay(date: date, calendar: HealthCalendar.local)
        isSyncing = true; notice = nil; issue = nil
        defer { isSyncing = false; progress = nil }
        do {
            for metric in MetricKind.allCases where state.permissions.allows(metric) {
                let ranges = requested == nil ? HistoryFetchPlan.ranges(days: days, metric: metric, today: today, now: date)
                    : pendingManualRanges[metric] ?? HistoryFetchPlan.ranges(days: days, metric: metric, today: today, now: date, manual: requested)
                if requested != nil { pendingManualRanges[metric] = ranges }
                for range in ranges {
                    try Task.checkCancellation()
                    progress = "Updating \(metric.title) history…"
                    do {
                        let values: [LocalDay: Double]
                        let sleeps: [LocalDay: SleepSession]
                        if metric == .sleep {
                            values = [:]
                            sleeps = try await client.sleepHistory(start: range.start, endExclusive: range.end.adding(1), accessToken: tokens.accessToken)
                        } else {
                            sleeps = [:]
                            values = try await client.dailyHistory(metric: metric, start: range.start, endExclusive: range.end.adding(1), accessToken: tokens.accessToken)
                        }
                        try Task.checkCancellation()
                        try commit {
                            try store.commit(metric: metric, range: range, values: values, sleeps: sleeps,
                                             accountID: owner, at: now(), today: today)
                        }
                        days = try store.read(accountID: owner)
                        if requested != nil { pendingManualRanges[metric]?.removeFirst() }
                    } catch GoogleHealthClientError.missingOAuthScope { throw HealthSync.FetchError.permission(metric) }
                }
            }
            manualRange = nil
        } catch {
            if error is CancellationError {
                notice = "History update paused. Saved dates will be reused on the next refresh."
            } else if GoogleHealthClientError.isOffline(error) {
                issue = .offline
                notice = days.isEmpty ? "History could not be loaded while offline. Try Refresh Now when available."
                    : "You’re offline. Saved history is still available."
            } else if error is CocoaError || error is DashboardHistoryStore.StoreError {
                storageFailed = true
                issue = .updateFailed
                notice = "History could not be saved. Existing records were kept. Try again."
            } else {
                issue = .updateFailed
                notice = days.isEmpty ? "History update did not complete. Try Refresh Now when available."
                    : "History update did not complete. Saved dates were kept. Try Refresh Now when available."
            }
            throw error
        }
    }
}
