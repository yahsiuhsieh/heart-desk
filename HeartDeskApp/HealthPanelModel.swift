import AppKit
import Combine
import Foundation

enum PanelScenario { case typical, partial, loading, initialLoadFailed, offline, updateFailed, reconnect, setup }

struct HealthPanelPage {
    let id = UUID()
    var metric: MetricKind?
    var animated = false
}

struct HealthPanelDay: Identifiable {
    let index: Int
    let date: Date
    let isFetched: Bool
    let value: Double?
    let stages: SleepStages?
    let segment: Int
    let timeRange: String?
    let stageStatus: String?
    var id: Int { index }
    var missingText: String { "No data" }
}

struct HealthPanelStatistics {
    let count: Int
    let average: Double
    let minimum: Double
    let maximum: Double

    init?(days: [HealthPanelDay]) {
        let values = days.filter(\.isFetched).compactMap(\.value)
        guard let minimum = values.min(), let maximum = values.max() else { return nil }
        count = values.count
        average = values.reduce(0, +) / Double(count)
        self.minimum = minimum
        self.maximum = maximum
    }
}

@MainActor final class HealthPanelModel: ObservableObject {
    nonisolated static let locale = Locale(identifier: "en_US")
    static var calendar: Calendar { HealthCalendar.local }
    private static var dateFormatters: [String: DateFormatter] = [:]

    var todayDate: Date { Self.calendar.startOfDay(for: source.evaluationDate) }

    static func dateText(_ date: Date, _ format: String) -> String {
        let timeZone = TimeZone.current
        if let formatter = dateFormatters[format], formatter.timeZone == timeZone {
            return formatter.string(from: date)
        }
        let formatter = DateFormatter()
        formatter.locale = locale
        formatter.calendar = calendar
        formatter.timeZone = timeZone
        formatter.dateFormat = format
        dateFormatters[format] = formatter
        return formatter.string(from: date)
    }
    let source: CompanionAppModel
    @Published private(set) var page = HealthPanelPage()
    var detail: MetricKind? { page.metric }
    @Published var selectedIndex = 6
    @Published private(set) var presentationID = UUID()
    private var observations = Set<AnyCancellable>()
    init(source: CompanionAppModel) {
        self.source = source
        source.objectWillChange.sink { [weak self] in
            Task { @MainActor in self?.objectWillChange.send() }
        }.store(in: &observations)
        source.history.objectWillChange.sink { [weak self] in
            Task { @MainActor in self?.objectWillChange.send() }
        }.store(in: &observations)
    }
    var connected: Bool { source.isConnected }
    var refreshing: Bool { source.activity == .refreshing || source.history.isSyncing }
    var metrics: [MetricKind] { MetricKind.allCases.filter { source.state.permissions.allows($0) } }
    var showsHeartRate: Bool { source.showHeartRateChart && metrics.contains(.restingHeartRate) }
    var hasReadings: Bool { source.resolvedSnapshot != nil }
    var syncIssue: SyncIssue? {
        if source.needsReconnection { return .reconnectRequired }
        if case let .data(data) = source.state.content { return data.lastSyncIssue }
        return nil
    }
    var scenario: PanelScenario {
        if !connected { return .setup }
        if source.needsReconnection { return .reconnect }
        if !hasReadings { return refreshing ? .loading : .initialLoadFailed }
        if syncIssue == .offline { return .offline }
        if syncIssue == .updateFailed { return .updateFailed }
        return metrics.count < 4 ? .partial : .typical
    }
    var bannerTitle: String? {
        switch scenario {
        case .offline, .updateFailed: return syncIssue?.title
        case .reconnect: return "Reconnect to update"
        case .initialLoadFailed: return "Unable to Load Data"
        case .loading: return "Loading readings…"
        default: return nil
        }
    }
    var bannerDetail: String {
        switch scenario {
        case .offline, .updateFailed: return "Showing saved readings. Try Refresh Now when available."
        case .reconnect: return hasReadings ? "Your saved readings are still available." : "Open Settings to connect Google Health again."
        case .initialLoadFailed: return "The first update did not complete. Try Refresh Now when available."
        case .loading: return "Readings will appear after the update completes."
        default: return ""
        }
    }
    var currentMissingText: String { !hasReadings && refreshing ? "Loading…" : "No data" }
    var historyFooterText: String? {
        let history = source.history
        if history.storageFailed { return "History unavailable · Open Settings" }
        if let issue = history.issue { return "History: " + issue.title }
        if history.isSyncing { return "Updating history…" }
        if history.notice != nil { return "History update paused" }
        return nil
    }
    var showsDeviceSyncHint: Bool {
        source.state.showsDeviceSyncHint(at: source.evaluationDate, calendar: Self.calendar,
                                        includeHeartRate: showsHeartRate)
    }
    var sleepDayText: String {
        guard case let .value(sleep) = source.resolvedSnapshot?.sleep else { return currentMissingText }
        return sleep.wakeDay == LocalDay(date: source.evaluationDate, calendar: Self.calendar) ? "Today"
            : Self.dateText(sleep.wakeDay.date(in: Self.calendar)!, "MMM d")
    }
    var stageStatus: String? {
        guard case let .value(sleep) = source.resolvedSnapshot?.sleep else { return nil }
        switch sleep.stages {
        case .available: return nil
        case .processing: return "Sleep stages are processing."
        case .unavailable: return "Sleep stages unavailable."
        }
    }
    var latestStages: SleepStages {
        if case let .value(sleep) = source.resolvedSnapshot?.sleep,
           case let .available(stages) = sleep.stages { return stages }
        return SleepStages(awakeMinutes: nil, lightMinutes: nil, remMinutes: nil, deepMinutes: nil)
    }
    func sourceLabel(_ metric: MetricKind) -> String? {
        guard let snapshot = source.resolvedSnapshot else { return nil }
        let value: DailyMetricValue?
        switch metric {
        case .restingHeartRate: if case let .value(v) = snapshot.restingHeartRate { value = v } else { value = nil }
        case .hrv: if case let .value(v) = snapshot.hrv { value = v } else { value = nil }
        default: value = nil
        }
        guard let value, value.sourceDay != LocalDay(date: source.evaluationDate, calendar: Self.calendar) else { return nil }
        return Self.dateText(value.sourceDay.date(in: Self.calendar)!, "MMM d")
    }
    var sleepTimeText: String {
        guard case let .value(sleep) = source.resolvedSnapshot?.sleep else { return "No sleep session available" }
        return Self.sessionTimeText(sleep)
    }
    private static func sessionTimeText(_ sleep: SleepSession) -> String {
        let f = DateFormatter(); f.locale = Self.locale; f.dateFormat = "h:mm a"
        f.timeZone = TimeZone(secondsFromGMT: sleep.start.utcOffsetSeconds)
        let start = f.string(from: sleep.start.instant)
        f.timeZone = TimeZone(secondsFromGMT: sleep.end.utcOffsetSeconds)
        return start + " → " + f.string(from: sleep.end.instant)
    }
    func presentOverview() {
        selectedIndex = 6
        presentationID = UUID()
        returnToOverview()
    }

    func open(_ metric: MetricKind, animated: Bool = false) {
        guard metrics.contains(metric) else { return }
        selectedIndex = 6
        page = HealthPanelPage(metric: metric, animated: animated)
    }

    func returnToOverview(animated: Bool = false) {
        page = HealthPanelPage(animated: animated)
    }
    func select(_ index: Int) { let next = min(6, max(0, index)); if next != selectedIndex { selectedIndex = next } }
    func refresh() { source.refreshDashboard() }
    func current(_ metric: MetricKind) -> Double? {
        guard let snapshot = source.resolvedSnapshot else { return nil }
        switch metric {
        case .sleep: if case let .value(sleep) = snapshot.sleep { return Double(sleep.minutesAsleep) }
        case .steps: if case let .value(value) = snapshot.steps { return Double(value.value) }
        case .restingHeartRate: if case let .value(value) = snapshot.restingHeartRate { return Double(value.value) }
        case .hrv: if case let .value(value) = snapshot.hrv { return Double(value.value) }
        }
        return nil
    }
    func days(_ metric: MetricKind) -> [HealthPanelDay] {
        let today = LocalDay(date: source.evaluationDate, calendar: Self.calendar)
        var segment = 0
        return (0..<7).map { index in
            let day = today.adding(index - 7)
            let saved = source.history.days.first { $0.day == day }
            let isFetched = source.state.permissions.allows(metric) && saved?.fetchedAt[metric] != nil
            let value = isFetched ? saved?.value(metric) : nil
            if value == nil { segment += 1 }
            let sleep = metric == .sleep && isFetched ? saved?.sleep : nil
            var stages: SleepStages?
            var stageStatus: String?
            if case let .available(data) = sleep?.stages { stages = data }
            if case .processing = sleep?.stages { stageStatus = "Sleep stages are processing." }
            if case .unavailable = sleep?.stages { stageStatus = "Sleep stages unavailable." }
            return HealthPanelDay(index: index, date: day.date(in: Self.calendar)!, isFetched: isFetched, value: value,
                stages: stages, segment: segment, timeRange: sleep.map(Self.sessionTimeText), stageStatus: stageStatus)
        }
    }
}
func panelValue(_ value: Double?, metric: MetricKind) -> String {
    guard let value else { return "—" }
    return metric == .sleep ? durationText(Int(value.rounded())) : Int(value.rounded()).formatted(.number.locale(HealthPanelModel.locale))
}

func panelReading(_ value: Double, metric: MetricKind) -> String {
    let reading = panelValue(value, metric: metric)
    return metric == .sleep ? reading : reading + " " + metric.unit
}
