import Combine
import AppKit
import Foundation

@MainActor
final class CompanionAppModel: ObservableObject {
    enum Activity: Equatable { case idle, connecting, refreshing, signingOut }

    @Published private(set) var state: SavedHealthState
    @Published private(set) var activity = Activity.idle
    @Published var message: String?
    @Published private(set) var exportNotice: String?
    @Published private(set) var signOutNotice: String?
    @Published private(set) var needsManualRevocation = false
    @Published private(set) var signOutCleanupFailed = false
    static let googleAccountConnectionsURL = URL(string: "https://myaccount.google.com/connections")!
    @Published private(set) var evaluationDate: Date
    @Published private(set) var showHeartRateChart: Bool
    let history: DashboardHistoryModel

    private let stateStore: HealthStateStore?
    private let tokenStore: () throws -> OAuthTokenStore
    private let configuration: () throws -> GoogleHealthConfiguration
    private let session: URLSession
    private let authorize: @MainActor (GoogleHealthAuthorizer) async throws -> OAuthTokenSet?
    private let now: () -> Date
    private let syncer: HealthSync
    private var task: Task<Void, Never>?
    private var operationID = UUID()
    private var stateObserver: HealthStateObserver?
    private var observations = Set<AnyCancellable>()
    private var presentationTask: Task<Void, Never>?
    private var isPopoverVisible = false
    private var isSettingsVisible = false
    private var isObserving = false
    private var wantsChartRefresh = false
    private var isExportingData = false

    init(
        stateStore: HealthStateStore? = HealthStateStore(),
        tokenStore: @escaping () throws -> OAuthTokenStore = { OAuthTokenStore(keychain: try AppKeychain()) },
        configuration: @escaping () throws -> GoogleHealthConfiguration = { try .load() },
        session: URLSession = GoogleHealthHTTP.makeSession(),
        authorize: @escaping @MainActor (GoogleHealthAuthorizer) async throws -> OAuthTokenSet? = { try await $0.authorize() },
        now: @escaping () -> Date = Date.init,
        heartRateChartEnabled: Bool = false,
        historyStore: (() throws -> DashboardHistoryStore)? = nil,
        removeHistoryStore: (() throws -> Void)? = nil
    ) {
        self.stateStore = stateStore
        self.tokenStore = tokenStore
        self.configuration = configuration
        self.session = session
        self.authorize = authorize
        self.now = now
        history = DashboardHistoryModel(makeStore: historyStore, removeStore: removeHistoryStore, now: now)
        showHeartRateChart = heartRateChartEnabled
        evaluationDate = now()
        state = stateStore?.load() ?? .initial
        syncer = HealthSync(store: stateStore, tokenStore: tokenStore, configuration: configuration,
                            session: session, now: now)
        syncer.setHeartRateChartEnabled(heartRateChartEnabled)
        if historyStore != nil {
            syncer.configureDashboard { [weak self] client, tokens, expected in
                guard let self, let stateStore = self.stateStore else { throw CancellationError() }
                try await self.history.synchronize(client: client, tokens: tokens, state: expected, at: self.now) { write in
                    _ = try stateStore.update { current in
                        guard current.connectionID == expected.connectionID, current.hasVerifiedIdentity,
                              !current.needsReconnection, try self.tokenStore().load() == tokens else { throw CancellationError() }
                        try write()
                    }
                }
            }
            loadHistoryIdentity()
        }
    }

    private var isPreview: Bool { ProcessInfo.processInfo.environment["XCODE_RUNNING_FOR_PREVIEWS"] == "1" }
    var hasStateStore: Bool { stateStore != nil && !isPreview }
    var isConnected: Bool { state.hasVerifiedIdentity }
    var needsReconnection: Bool { state.needsReconnection }

    var lastSuccessfulUpdate: Date? {
        guard state.hasVerifiedIdentity, case let .data(data) = state.content else { return nil }
        return data.snapshot.lastSuccessfulUpdate
    }

    var resolvedSnapshot: ResolvedHealthSnapshot? {
        guard case let .data(data) = state.content else { return nil }
        let snapshot = data.snapshot.applyingPermissions(state.permissions)
        return snapshot.resolved(at: evaluationDate, calendar: HealthCalendar.local)
    }

    var canRefresh: Bool {
        !isExportingData && activity == .idle && !signOutCleanupFailed && hasStateStore && isConnected && !needsReconnection
            && MetricKind.allCases.contains(where: state.permissions.allows)
            && (state.sync.nextAttempt.map { $0 <= evaluationDate } ?? true)
    }

    var refreshHelp: String {
        if needsReconnection { return "Reconnect in Settings to refresh." }
        if let retry = state.sync.nextAttempt, retry > evaluationDate {
            return "Try again after \(retry.formatted(date: .omitted, time: .shortened))."
        }
        return history.enabled ? "Refresh authorized health metrics and saved history." : "Refresh authorized Google Health metrics."
    }

    // Dependencies are injectable for synthetic/temp-file tests; production uses NSSavePanel.
    func exportMyData(
        chooseDestination: @MainActor () -> URL? = HealthDataExport.chooseDestination,
        write: (Data, URL) throws -> Void = { try $0.write(to: $1, options: .atomic) }
    ) {
        guard activity == .idle, !isExportingData else { return }
        isExportingData = true
        defer { isExportingData = false }
        exportNotice = nil
        let data: Data
        do {
            data = try HealthDataExport.prepare(store: stateStore, exportedAt: now(), history: history.exportDays())
        }
        catch HealthDataExport.ExportError.noData {
            exportNotice = "No saved health data to export."
            return
        } catch {
            exportNotice = "Saved health data could not be read for export. Try again."
            return
        }
        guard let destination = chooseDestination() else { return }
        do {
            try write(data, destination)
            exportNotice = "Health data exported successfully."
        } catch {
            exportNotice = "The export could not be saved. Choose a writable location and check available disk space, then try again."
        }
    }

    func startObserving() {
        guard !isObserving, !isPreview else { return }
        isObserving = true
        if let stateStore {
            do {
                stateObserver = try HealthStateObserver(directory: stateStore.fileURL.deletingLastPathComponent()) { [weak self] in
                    self?.reloadHealthState()
                }
            } catch { message = "Could not watch for changes to saved readings. Reopen the popover to load the latest data." }
        }
        reloadHealthState()
        for name in [Notification.Name.NSSystemTimeZoneDidChange, .NSSystemClockDidChange] {
            NotificationCenter.default.publisher(for: name)
                .sink { [weak self] _ in Task { @MainActor in self?.reloadHealthState() } }
                .store(in: &observations)
        }
        NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didWakeNotification)
            .sink { [weak self] _ in Task { @MainActor in self?.reloadHealthState() } }
            .store(in: &observations)
    }

    func reloadHealthState() {
        // The modal save panel can deliver activation/window/observer events. Export
        // must not turn those into cache cleanup or an activation-triggered sync.
        guard !isExportingData else { return }
        var latest = stateStore?.load() ?? .initial
        // Remove an expired chart on the next cache access, not with a background timer.
        if let reading = latest.heartRateChart?.reading,
           !reading.isCurrent(at: now(), calendar: HealthCalendar.local), let stateStore {
            let expired = latest.heartRateChart
            if let cleaned = try? stateStore.update({ current in
                guard current.heartRateChart == expired else { return }
                var chart = current.heartRateChart ?? HeartRateChartCache()
                chart.reading = nil
                chart.lastSuccessfulUpdate = nil
                current = current.replacing(heartRateChart: chart)
            }) { latest = cleaned }
        }
        let identityChanged = latest.connectionID != state.connectionID || latest.hasVerifiedIdentity != state.hasVerifiedIdentity
            || (latest.content == .accountNotLinked && state.content != .accountNotLinked)
        if latest != state { state = latest; message = nil }
        if identityChanged { loadHistoryIdentity() }
        evaluationDate = now()
        schedulePresentationTransition()
    }

    func setPopoverVisible(_ visible: Bool) {
        guard isPopoverVisible != visible else { return }
        isPopoverVisible = visible
        if visible {
            // Activation can start a core refresh before the native popover becomes key.
            // Finish that refresh, then fetch a missing chart rather than losing this open event.
            if activity != .idle, showHeartRateChart { wantsChartRefresh = true }
            syncOnLaunch()
        }
        else { schedulePresentationTransition() }
    }

    func setHeartRateChartEnabled(_ enabled: Bool) {
        guard showHeartRateChart != enabled else { return }
        showHeartRateChart = enabled
        syncer.setHeartRateChartEnabled(enabled)
        wantsChartRefresh = enabled
        if enabled, canRefresh { refresh(.launch) }
    }

    func setSettingsVisible(_ visible: Bool) {
        isSettingsVisible = visible
        reloadHealthState()
    }

    private func loadHistoryIdentity() {
        guard history.enabled else { return }
        if case .accountNotLinked = state.content {
            do { try history.clear() }
            catch {
                signOutCleanupFailed = true
                message = "Google Health is not linked. Saved history could not be removed. Try Sign Out in Settings."
            }
            return
        }
        guard state.hasVerifiedIdentity else { history.load(accountID: nil); return }
        do { history.load(accountID: try tokenStore().load()?.healthUserID) }
        catch { history.load(accountID: nil); message = "Saved history is unavailable until the connection can be verified." }
    }

    func refreshDashboard(range: HistoryRange? = nil) {
        guard canRefresh else { return }
        history.manualRange = range
        refresh(.manual)
    }

    private func schedulePresentationTransition() {
        presentationTask?.cancel()
        presentationTask = nil
        guard isPopoverVisible || isSettingsVisible else { return }
        var dates: [Date] = []
        if isPopoverVisible, case let .data(data) = state.content {
            dates = data.snapshot.transitionDates(after: evaluationDate, calendar: HealthCalendar.local)
        }
        if isPopoverVisible {
            let calendar = HealthCalendar.local
            if let midnight = calendar.date(byAdding: .day, value: 1, to: calendar.startOfDay(for: evaluationDate)) {
                dates.append(midnight) // The header date also changes when every reading is missing.
            }
            if showHeartRateChart, let update = state.heartRateChart?.lastSuccessfulUpdate {
                let stale = update.addingTimeInterval(6 * 3600 + 1)
                if stale > evaluationDate { dates.append(stale) }
            }
        }
        if let diagnostic = state.deviceSync {
            let expiry = diagnostic.checkedAt.addingTimeInterval(3600)
            if expiry > evaluationDate { dates.append(expiry) }
            let calendar = HealthCalendar.local
            if let midnight = calendar.date(byAdding: .day, value: 1, to: calendar.startOfDay(for: evaluationDate)) {
                dates.append(midnight)
            }
        }
        if let retry = state.sync.nextAttempt, retry > evaluationDate { dates.append(retry) }
        if showHeartRateChart, let retry = state.heartRateChart?.nextAttempt, retry > evaluationDate {
            dates.append(retry)
        }
        guard let next = dates.min() else { return }
        let delay = max(0, next.timeIntervalSince(now())) + 0.05
        presentationTask = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(delay)) }
            catch { return }
            self?.reloadHealthState() // Presentation only; never a scheduled API request.
        }
    }

    var connectionTitle: String {
        if activity == .signingOut { return "Signing Out…" }
        if activity == .connecting { return "Connecting…" }
        if activity == .refreshing { return "Refreshing…" }
        if needsReconnection { return "Reconnect Required" }
        if case let .data(data) = state.content, let issue = data.lastSyncIssue {
            return issue == .offline ? "Offline" : "Update Failed"
        }
        switch state.content {
        case .unconnected: return "Not Connected"
        case .accountNotLinked: return "Google Health Profile Required"
        case .initialSyncFailed: return "Connected · Initial Load Failed"
        case .data:
            if !isConnected { return "Not Connected" }
            if state.permissions.grantedMetrics.isEmpty { return "Connected · Permission Required" }
            return state.permissions.isPartial ? "Connected · Partial Authorization" : "Connected"
        }
    }

    var connectionDetail: String {
        guard hasStateStore else {
            return "HeartDesk cannot open its local health storage. Reinstall the app and try again."
        }
        if activity == .signingOut { return "Removing Google access and this Mac’s saved connection and health data." }
        if activity == .connecting { return "Complete authorization in your browser." }
        if activity == .refreshing { return "Loading authorized Google Health metrics." }
        if needsReconnection { return "Connect Google Health again to continue updating your health data." }
        if case let .data(data) = state.content, let issue = data.lastSyncIssue {
            return issue == .offline
                ? "You’re offline. Valid cached metrics remain available in the menu bar."
                : "The last update failed. Valid cached metrics were kept; try Refresh Now when available."
        }
        switch state.content {
        case .unconnected: return "Connect Google Health to see your metrics in the menu bar."
        case .accountNotLinked:
            return "Use the same Google Account to set up Google Health on a compatible phone, then connect again."
        case .initialSyncFailed:
            return "Your Google Health profile was verified, but the initial data request did not complete."
        case .data:
            if !isConnected { return "Connect Google Health to see your metrics in the menu bar." }
            if state.permissions.grantedMetrics.count < 4 {
                return "Granted metrics remain available. Other metrics require permission."
            }
            return "Open the menu bar panel to check for updates."
        }
    }

    func startConnection() {
        guard activity == .idle, !signOutCleanupFailed, hasStateStore else { return }
        message = nil
        signOutNotice = nil
        needsManualRevocation = false
        activity = .connecting
        let id = UUID()
        operationID = id
        task = Task { [weak self] in await self?.connect(id: id) }
    }

    func cancelActivity() {
        guard activity != .signingOut else { return }
        operationID = UUID()
        task?.cancel()
        syncer.cancel()
        task = nil
        history.manualRange = nil
        activity = .idle
        message = nil
    }

    func syncOnLaunch() {
        guard !isExportingData else { return }
        reloadHealthState()
        if isConnected { history.reload() } // Local retention still runs while offline or in cooldown.
        if canRefresh { refresh(.launch) }
    }

    func refresh(_ reason: SyncReason = .manual) {
        reloadHealthState()
        guard canRefresh else { return }
        message = nil
        activity = .refreshing
        let id = UUID()
        operationID = id
        task = Task { [weak self] in await self?.refreshData(id: id, reason: reason) }
    }

    func signOut() async {
        guard activity != .signingOut else { return }
        cancelActivity()
        activity = .signingOut
        defer { activity = .idle }
        signOutNotice = nil
        needsManualRevocation = false
        var credentials: OAuthTokenStore?
        var tokens: OAuthTokenSet?
        var credentialReadFailed = false
        var hadConnection = state.hasVerifiedIdentity
        do { credentials = try tokenStore() } catch { credentialReadFailed = true }

        // Fence concurrent sync before the first suspension. Keep the cache until revocation
        // is attempted, but reject old whole-state CAS/token-renewal results and new syncs.
        do {
            if let stateStore {
                state = try stateStore.update { current in
                    hadConnection = current.hasVerifiedIdentity
                    do { tokens = try credentials?.load() } catch { credentialReadFailed = true }
                    if current.hasVerifiedIdentity {
                        var metadata = current.sync
                        metadata.reconnectRequired = true
                        current = SavedHealthState(content: current.content,
                            permissions: current.permissions, hasVerifiedIdentity: true, sync: metadata)
                    }
                }
            } else {
                tokens = try credentials?.load()
            }
        } catch {
            // Still attempt revocation and both cleanup boundaries if the state lock fails.
            do { tokens = try credentials?.load() } catch { credentialReadFailed = true }
        }
        needsManualRevocation = credentialReadFailed || (hadConnection && tokens == nil)
        if let tokens {
            do { try await GoogleHealthAuthorizer.revoke(tokens, session: session) }
            catch { needsManualRevocation = true }
        }
        var cleanupFailed = false
        do { try history.clear() } catch { cleanupFailed = true }
        do {
            let removeTokens = {
                // Retry construction even if the initial Keychain lookup failed.
                try (credentials ?? self.tokenStore()).clear()
            }
            if let stateStore { try stateStore.clear(removingTokens: removeTokens) }
            else { try removeTokens() }
        } catch { cleanupFailed = true }
        signOutCleanupFailed = cleanupFailed
        reloadHealthState()
        let local = cleanupFailed
            ? "Some local data could not be removed. Try Sign Out again."
            : "Signed out. This Mac’s saved connection and health data were removed."
        signOutNotice = local + (needsManualRevocation
            ? " Google access removal could not be confirmed. When online, open Google Account → Third-party connections, select this app, and remove its access."
            : "")
    }

    private func finishActivity(id: UUID) {
        guard operationID == id else { return }
        activity = .idle
        task = nil
        if wantsChartRefresh, canRefresh { refresh(.launch) }
    }

    private func connect(id: UUID) async {
        defer { finishActivity(id: id) }
        var verified = false
        var checkingIdentity = false
        do {
            let configuration = try configuration()
            let store = try tokenStore()
            let priorTokens = try store.load()
            guard let tokens = try await authorize(GoogleHealthAuthorizer(configuration: configuration, session: session)) else {
                return // Provider cancellation leaves the previous unconnected/connected state unchanged.
            }
            try Task.checkCancellation()
            let permissions = GoogleHealthScope.permissions(from: tokens.grantedScopes)
            guard !permissions.grantedMetrics.isEmpty else {
                message = "At least one Google Health permission is required to connect."
                return
            }
            let client = GoogleHealthClient(baseURL: configuration.healthAPIBaseURL, session: session)
            checkingIdentity = true
            let identity = try await client.identity(accessToken: tokens.accessToken)
            try Task.checkCancellation()
            state = stateStore?.load() ?? .initial
            let sameAccount = isConnected && priorTokens?.healthUserID == identity.healthUserID
            // History has its own verified owner. A lost snapshot or cleared
            // token must not erase same-account history on a verified reconnect.
            let keepHistory = (try? history.boundAccountID()) == identity.healthUserID
            verified = true
            if !sameAccount || !keepHistory {
                // Attempt every old-account cleanup boundary before storing the new identity.
                // A failure blocks the switch instead of mixing the accounts' saved data.
                var cleanupFailed = false
                if !keepHistory {
                    do { try history.clear() } catch { cleanupFailed = true }
                }
                if !sameAccount {
                    do { try stateStore?.clear(removingTokens: { try store.clear() }) } catch { cleanupFailed = true }
                    state = .initial
                }
                if cleanupFailed {
                    signOutCleanupFailed = true
                    message = history.storageFailed
                        ? "Saved history could not be removed. Try Sign Out in Settings, then connect again."
                        : "The previous connection could not be removed. Try Sign Out in Settings, then connect again."
                    return
                }
            }
            guard let stateStore else { throw GoogleHealthClientError.requestFailed }
            state = try stateStore.update { current in
                try store.save(tokens.verified(for: identity.healthUserID))
                var content: HealthStateContent = .initialSyncFailed
                if sameAccount {
                    content = current.content
                    if case let .data(data) = content {
                        content = .data(CurrentHealthData(snapshot: data.snapshot, lastSyncIssue: nil))
                    }
                }
                current = SavedHealthState(content: content,
                                            permissions: permissions, hasVerifiedIdentity: true)
            }
            history.load(accountID: identity.healthUserID)
            let result = await syncer.refresh(.connection, includeHistory: history.enabled)
            try Task.checkCancellation()
            apply(result)
        } catch {
            if Task.isCancelled || error is CancellationError { return }
            handle(error, connecting: !verified)
            if checkingIdentity && !verified && (error as? GoogleHealthClientError) != .accountNotLinked {
                message = "Google authorization completed, but Google Health profile verification failed. Confirm Google Health API is enabled for this project and try again."
            }
        }
    }

    private func refreshData(id: UUID, reason: SyncReason) async {
        defer { finishActivity(id: id) }
        let includeChart = showHeartRateChart && (isPopoverVisible || reason == .manual || wantsChartRefresh)
        wantsChartRefresh = false
        let result = await syncer.refresh(reason, includeHeartRate: includeChart,
                                         includeHistory: history.enabled)
        guard !Task.isCancelled else { return }
        apply(result)
    }

    private func apply(_ result: SyncResult) {
        // Another process may have changed/reset state after this result was formed.
        reloadHealthState()
        guard state == result.state, !signOutCleanupFailed else { return }
        switch result.failure {
        case .offline: message = "You’re offline. Existing health data was kept."
        case .updateFailed: message = "The update did not complete. Existing health data was kept."
        case .reconnectRequired: message = "Connect Google Health again to continue updating your health data."
        case .permissionRequired: message = "Permission Required. Review access or select a granted metric."
        case .configurationUnavailable: message = "Connection is unavailable in this build. Ask the developer to configure Google Health."
        case .storageUnavailable: message = "Changes could not be saved. Try again."
        case nil:
            message = state.sync.nextAttempt.map { $0 > now() ? "An update will be attempted later. Existing health data was kept." : nil } ?? nil
        }
    }

    private func handle(_ error: Error, connecting: Bool) {
        do {
            switch error {
            case GoogleHealthClientError.accountNotLinked:
                // Clear even if one boundary fails. Surface the local failure for recovery.
                var failed = false
                do { try tokenStore().clear() } catch { failed = true }
                do { try history.clear() } catch { failed = true; signOutCleanupFailed = true }
                try persist(SavedHealthState(content: .accountNotLinked))
                if failed { message = "Google Health is not linked. Local connection removal failed; try Sign Out." }
            case GoogleHealthOAuthError.missingConfiguration, GoogleHealthOAuthError.missingClientSecret:
                message = "Connection is unavailable in this build. Ask the developer to configure Google Health."
            case GoogleHealthClientError.authenticationRequired, GoogleHealthOAuthError.refreshUnavailable:
                try markIssue(.reconnectRequired)
                message = "Connect Google Health again to continue updating your health data."
            case GoogleHealthOAuthError.clientSecretRequired:
                message = "Google rejected the connection configuration. Ask the developer to check the matching Desktop client credentials."
            case GoogleHealthOAuthError.tokenRequestRejected(let status, let reason):
                message = "Google authorization exchange was rejected (\(status), \(reason)). Profile verification has not started."
            case GoogleHealthOAuthError.tokenExchangeFailed:
                message = "Google authorization exchange returned an unusable response. Profile verification has not started."
            case GoogleHealthOAuthError.invalidTokenResponse:
                message = "Google did not provide a refresh token. Connect Google Health again to review consent."
            case GoogleHealthOAuthError.timedOut:
                message = "Connection timed out. Choose Connect Google Health to try again."
            default:
                if !connecting {
                    try markIssue((error as? GoogleHealthClientError) == .offline ? .offline : .updateFailed)
                    message = "The data request did not complete. Existing health data was kept. Try Refresh Now."
                } else {
                    message = "Google Health connection or profile verification failed. Try Connect Google Health again."
                }
            }
        } catch { message = "Changes could not be saved. Try again." }
    }

    private func markIssue(_ issue: SyncIssue) throws {
        guard let stateStore else { return }
        state = try stateStore.update { current in
            guard case let .data(data) = current.content else { return }
            current = current.replacing(content: .data(CurrentHealthData(snapshot: data.snapshot, lastSyncIssue: issue)))
        }
    }

    private func persist(_ newState: SavedHealthState) throws {
        guard let stateStore else { throw GoogleHealthClientError.requestFailed }
        try stateStore.save(newState)
        state = newState
        message = nil
    }
}
