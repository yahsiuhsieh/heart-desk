import Foundation

enum MetricKind: String, CaseIterable, Codable, Identifiable, Hashable, Sendable {
    case steps
    case sleep
    case restingHeartRate
    case hrv

    var id: Self { self }

    var title: String {
        switch self {
        case .steps: "Steps"
        case .sleep: "Sleep"
        case .restingHeartRate: "Resting Heart Rate"
        case .hrv: "HRV"
        }
    }

    var symbolName: String {
        switch self {
        case .steps: "figure.walk"
        case .sleep: "moon.stars.fill"
        case .restingHeartRate: "heart.fill"
        case .hrv: "waveform.path.ecg"
        }
    }

    static func canonicalOrder(for selection: Set<Self>) -> [Self] {
        allCases.filter(selection.contains)
    }
}

enum MetricState<Value: Equatable & Sendable>: Equatable, Sendable {
    case value(Value)
    case noData
    case permissionRequired
}

extension MetricState: Codable where Value: Codable {}

struct MetricPermissions: Equatable, Sendable {
    let grantedMetrics: [MetricKind]

    init(_ metrics: some Sequence<MetricKind>) {
        grantedMetrics = MetricKind.canonicalOrder(for: Set(metrics))
    }

    static let none = MetricPermissions([] as [MetricKind])
    static let all = MetricPermissions(MetricKind.allCases)

    func allows(_ metric: MetricKind) -> Bool {
        grantedMetrics.contains(metric)
    }

    var isPartial: Bool {
        !grantedMetrics.isEmpty && grantedMetrics.count < MetricKind.allCases.count
    }
}

extension MetricPermissions: Codable {
    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let decodedMetrics = try container.decode([MetricKind].self)

        guard Set(decodedMetrics).count == decodedMetrics.count,
              MetricKind.canonicalOrder(for: Set(decodedMetrics)) == decodedMetrics else {
            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "Granted metrics must be unique and in canonical order."
            )
        }

        self.init(decodedMetrics)
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(grantedMetrics)
    }
}

enum HealthCalendar {
    // API source dates use Gregorian civil days; rendering still follows the user's locale.
    static var local: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .autoupdatingCurrent
        return calendar
    }
}

struct LocalDay: Codable, Equatable, Hashable, Sendable {
    let year: Int
    let month: Int
    let day: Int

    init(year: Int, month: Int, day: Int) {
        self.year = year
        self.month = month
        self.day = day
    }

    init(date: Date, calendar: Calendar) {
        let components = calendar.dateComponents([.year, .month, .day], from: date)
        year = components.year ?? 1
        month = components.month ?? 1
        day = components.day ?? 1
    }

    func date(in calendar: Calendar) -> Date? {
        calendar.date(from: DateComponents(year: year, month: month, day: day))
    }
}

struct DailyMetricValue: Codable, Equatable, Sendable {
    let value: Int
    let sourceDay: LocalDay
}

// A bounded, normalized current-day chart, never raw samples or a history archive.
struct HeartRateInterval: Codable, Equatable, Sendable {
    let start: Date
    let end: Date
    let average: Double
    let minimum: Double
    let maximum: Double
}

struct HeartRateDay: Codable, Equatable, Sendable {
    static let windowSeconds = 300
    // Missing in older caches, which must refresh before claiming the new resolution.
    var aggregationSeconds: Int? = Self.windowSeconds
    let day: LocalDay
    let timeZoneIdentifier: String
    let intervals: [HeartRateInterval]

    func isCurrent(at date: Date, calendar: Calendar) -> Bool {
        day == LocalDay(date: date, calendar: calendar)
            && timeZoneIdentifier == calendar.timeZone.identifier
    }

    // Segment by actual bucket boundaries so missing measurements remain visible gaps.
    var segments: [[HeartRateInterval]] {
        intervals.reduce(into: [[HeartRateInterval]]()) { segments, interval in
            if let previous = segments.last?.last,
               abs(interval.start.timeIntervalSince(previous.end)) < 0.001 {
                segments[segments.count - 1].append(interval)
            } else { segments.append([interval]) }
        }
    }
}

struct HeartRateChartCache: Codable, Equatable, Sendable {
    var reading: HeartRateDay?
    var lastSuccessfulUpdate: Date?
    var lastSyncIssue: SyncIssue?
    var failureCount = 0
    var nextAttempt: Date?

    func isFresh(at date: Date, calendar: Calendar) -> Bool {
        guard let reading, reading.aggregationSeconds == HeartRateDay.windowSeconds,
              reading.isCurrent(at: date, calendar: calendar),
              let updated = lastSuccessfulUpdate, lastSyncIssue == nil else { return false }
        return (0..<300).contains(date.timeIntervalSince(updated))
    }
}

struct ZonedInstant: Codable, Equatable, Sendable {
    let instant: Date
    let utcOffsetSeconds: Int
}

enum SleepStageKind: String, CaseIterable, Codable, Identifiable, Sendable {
    case awake
    case light
    case rem
    case deep

    var id: Self { self }

    var title: String {
        self == .rem ? "REM" : rawValue.capitalized
    }
}

struct SleepStages: Codable, Equatable, Sendable {
    let awakeMinutes: Int?
    let lightMinutes: Int?
    let remMinutes: Int?
    let deepMinutes: Int?

    func minutes(for stage: SleepStageKind) -> Int? {
        switch stage {
        case .awake: awakeMinutes
        case .light: lightMinutes
        case .rem: remMinutes
        case .deep: deepMinutes
        }
    }
}

enum SleepStageState: Codable, Equatable, Sendable {
    case available(SleepStages)
    case processing
    case unavailable
}

struct SleepSession: Codable, Equatable, Sendable {
    let minutesAsleep: Int
    let start: ZonedInstant
    let end: ZonedInstant
    let stages: SleepStageState

    var wakeDay: LocalDay {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: end.utcOffsetSeconds) ?? TimeZone(secondsFromGMT: 0)!
        return LocalDay(date: end.instant, calendar: calendar)
    }
}

struct HealthSnapshot: Codable, Equatable, Sendable {
    let steps: MetricState<DailyMetricValue>
    let sleep: MetricState<SleepSession>
    let restingHeartRate: MetricState<DailyMetricValue>
    let hrv: MetricState<DailyMetricValue>
    let lastSuccessfulUpdate: Date

    func applyingPermissions(_ permissions: MetricPermissions) -> Self {
        Self(steps: permissions.allows(.steps) ? steps : .permissionRequired,
             sleep: permissions.allows(.sleep) ? sleep : .permissionRequired,
             restingHeartRate: permissions.allows(.restingHeartRate) ? restingHeartRate : .permissionRequired,
             hrv: permissions.allows(.hrv) ? hrv : .permissionRequired,
             lastSuccessfulUpdate: lastSuccessfulUpdate)
    }

    func resolved(at evaluationDate: Date, calendar: Calendar) -> ResolvedHealthSnapshot {
        ResolvedHealthSnapshot(
            steps: resolveSteps(at: evaluationDate, calendar: calendar),
            sleep: resolveSleep(at: evaluationDate),
            restingHeartRate: resolveRecentDailyMetric(
                restingHeartRate,
                at: evaluationDate,
                calendar: calendar
            ),
            hrv: resolveRecentDailyMetric(hrv, at: evaluationDate, calendar: calendar),
            lastSuccessfulUpdate: lastSuccessfulUpdate,
            isStale: evaluationDate.timeIntervalSince(lastSuccessfulUpdate) > Self.staleInterval
        )
    }

    func transitionDates(after date: Date, calendar: Calendar) -> [Date] {
        var transitions = Set<Date>()

        addTransition(lastSuccessfulUpdate.addingTimeInterval(Self.staleInterval + 1), after: date, to: &transitions)

        if case .value = steps,
           let midnight = calendar.date(byAdding: .day, value: 1, to: calendar.startOfDay(for: date)) {
            addTransition(midnight, after: date, to: &transitions)
        }

        if case let .value(session) = sleep {
            addTransition(
                session.end.instant.addingTimeInterval(Self.sleepValidityInterval + 1),
                after: date,
                to: &transitions
            )
        }

        addDailyMetricExpiration(restingHeartRate, after: date, calendar: calendar, to: &transitions)
        addDailyMetricExpiration(hrv, after: date, calendar: calendar, to: &transitions)

        return transitions.sorted()
    }

    private static let staleInterval: TimeInterval = 6 * 60 * 60
    private static let sleepValidityInterval: TimeInterval = 36 * 60 * 60

    private func resolveSteps(at date: Date, calendar: Calendar) -> MetricState<DailyMetricValue> {
        guard case let .value(value) = steps else { return steps }
        return value.sourceDay == LocalDay(date: date, calendar: calendar) ? .value(value) : .noData
    }

    private func resolveSleep(at date: Date) -> MetricState<SleepSession> {
        guard case let .value(session) = sleep else { return sleep }
        let age = date.timeIntervalSince(session.end.instant)
        return (0...Self.sleepValidityInterval).contains(age) ? .value(session) : .noData
    }

    private func resolveRecentDailyMetric(
        _ metric: MetricState<DailyMetricValue>,
        at date: Date,
        calendar: Calendar
    ) -> MetricState<DailyMetricValue> {
        guard case let .value(value) = metric,
              let sourceDate = value.sourceDay.date(in: calendar),
              let evaluationDay = LocalDay(date: date, calendar: calendar).date(in: calendar),
              let ageInDays = calendar.dateComponents([.day], from: sourceDate, to: evaluationDay).day,
              (0...3).contains(ageInDays) else {
            if case .value = metric { return .noData }
            return metric
        }

        return .value(value)
    }

    private func addDailyMetricExpiration(
        _ metric: MetricState<DailyMetricValue>,
        after date: Date,
        calendar: Calendar,
        to transitions: inout Set<Date>
    ) {
        guard case let .value(value) = metric,
              let sourceDate = value.sourceDay.date(in: calendar),
              let expiration = calendar.date(byAdding: .day, value: 4, to: sourceDate) else {
            return
        }

        addTransition(expiration, after: date, to: &transitions)
    }

    private func addTransition(_ transition: Date, after date: Date, to transitions: inout Set<Date>) {
        if transition > date {
            transitions.insert(transition)
        }
    }
}

struct ResolvedHealthSnapshot: Equatable, Sendable {
    let steps: MetricState<DailyMetricValue>
    let sleep: MetricState<SleepSession>
    let restingHeartRate: MetricState<DailyMetricValue>
    let hrv: MetricState<DailyMetricValue>
    let lastSuccessfulUpdate: Date
    let isStale: Bool
}

enum SyncIssue: Codable, Equatable, Sendable {
    case offline
    case updateFailed
    case reconnectRequired
}

struct CurrentHealthData: Codable, Equatable, Sendable {
    let snapshot: HealthSnapshot
    let lastSyncIssue: SyncIssue?
}

enum HealthStateContent: Codable, Equatable, Sendable {
    case unconnected
    case accountNotLinked
    case initialSyncFailed
    case data(CurrentHealthData)
}

struct SyncMetadata: Codable, Equatable, Sendable {
    var failureCount = 0
    var nextAttempt: Date?
    // Older snapshots may cover only a subset of authorized metrics. Refresh those
    // snapshots before applying the normal freshness interval.
    var needsFullSnapshot: Bool?
    var reconnectRequired = false
    static let initial = SyncMetadata()

    private enum CodingKeys: String, CodingKey {
        case failureCount, nextAttempt, needsFullSnapshot, reconnectRequired
    }

    private enum LegacyKeys: String, CodingKey {
        case lastSyncedSelection
    }
}

extension SyncMetadata {
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        failureCount = try container.decodeIfPresent(Int.self, forKey: .failureCount) ?? 0
        nextAttempt = try container.decodeIfPresent(Date.self, forKey: .nextAttempt)
        reconnectRequired = try container.decodeIfPresent(Bool.self, forKey: .reconnectRequired) ?? false
        needsFullSnapshot = try container.decodeIfPresent(Bool.self, forKey: .needsFullSnapshot)
        let legacy = try decoder.container(keyedBy: LegacyKeys.self)
        if legacy.contains(.lastSyncedSelection), try !legacy.decodeNil(forKey: .lastSyncedSelection) {
            needsFullSnapshot = true
        }
    }
}

// Only normalized sync metadata is retained, never device identifiers or raw responses.
struct DeviceSyncDiagnostic: Codable, Equatable, Sendable {
    let lastSyncTime: Date?
    let checkedAt: Date
    let isComplete: Bool

    func isCurrent(at date: Date, calendar: Calendar) -> Bool {
        let age = date.timeIntervalSince(checkedAt)
        return isComplete && lastSyncTime.map { $0 <= checkedAt } == true
            && age >= 0 && age < 3600 && calendar.isDate(checkedAt, inSameDayAs: date)
    }
}

struct SavedHealthState: Codable, Equatable, Sendable {
    let content: HealthStateContent
    let permissions: MetricPermissions
    // Set only after users/me/identity succeeds; sample/Build #2 state stays unverified.
    let hasVerifiedIdentity: Bool
    let sync: SyncMetadata
    let connectionID: UUID?
    let heartRateChart: HeartRateChartCache?
    let deviceSync: DeviceSyncDiagnostic?

    static let deviceSyncHint = "Open Google Health on your phone to sync, then refresh"

    func hasMissingData(at date: Date, calendar: Calendar, includeHeartRate: Bool) -> Bool {
        guard case let .data(data) = content else { return false }
        let snapshot = data.snapshot.applyingPermissions(permissions).resolved(at: date, calendar: calendar)
        let missingMetric = permissions.grantedMetrics.contains { metric in
            switch metric {
            case .steps: return snapshot.steps == .noData
            case .sleep: return snapshot.sleep == .noData
            case .restingHeartRate: return snapshot.restingHeartRate == .noData
            case .hrv: return snapshot.hrv == .noData
            }
        }
        let missingChart = includeHeartRate && permissions.allows(.restingHeartRate)
            && heartRateChart?.lastSyncIssue == nil
            && heartRateChart?.reading.map {
                $0.day == LocalDay(date: date, calendar: calendar) && $0.intervals.isEmpty
            } == true
        return missingMetric || missingChart
    }

    func showsDeviceSyncHint(at date: Date, calendar: Calendar, includeHeartRate: Bool) -> Bool {
        guard hasVerifiedIdentity, !needsReconnection, case let .data(data) = content, data.lastSyncIssue == nil,
              sync.nextAttempt == nil, let diagnostic = deviceSync,
              diagnostic.isCurrent(at: date, calendar: calendar),
              let lastSync = diagnostic.lastSyncTime, lastSync < calendar.startOfDay(for: date),
              data.snapshot.lastSuccessfulUpdate <= date else { return false }
        if includeHeartRate, heartRateChart?.lastSyncIssue != nil { return false }
        return hasMissingData(at: date, calendar: calendar, includeHeartRate: includeHeartRate)
    }

    var needsReconnection: Bool {
        if sync.reconnectRequired { return true }
        guard case let .data(data) = content else { return false }
        return data.lastSyncIssue == .reconnectRequired
    }

    init(
        content: HealthStateContent,
        permissions: MetricPermissions = .none,
        hasVerifiedIdentity: Bool = false,
        sync: SyncMetadata = .initial,
        connectionID: UUID? = nil,
        heartRateChart: HeartRateChartCache? = nil,
        deviceSync: DeviceSyncDiagnostic? = nil
    ) {
        self.content = content
        self.permissions = permissions
        self.hasVerifiedIdentity = hasVerifiedIdentity
        self.sync = sync
        self.connectionID = hasVerifiedIdentity ? (connectionID ?? UUID()) : nil
        self.heartRateChart = heartRateChart
        self.deviceSync = deviceSync
    }

    func replacing(content: HealthStateContent? = nil,
                   permissions: MetricPermissions? = nil, sync: SyncMetadata? = nil,
                   heartRateChart: HeartRateChartCache? = nil,
                   deviceSync: DeviceSyncDiagnostic? = nil) -> Self {
        Self(content: content ?? self.content,
             permissions: permissions ?? self.permissions, hasVerifiedIdentity: hasVerifiedIdentity,
             sync: sync ?? self.sync, connectionID: connectionID,
             heartRateChart: heartRateChart ?? self.heartRateChart, deviceSync: deviceSync ?? self.deviceSync)
    }

    static let initial = SavedHealthState(
        content: .unconnected,
        permissions: .none
    )

    private enum CodingKeys: String, CodingKey {
        case content
        case permissions
        case hasVerifiedIdentity
        case sync
        case connectionID
        case heartRateChart
        case deviceSync
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        content = try container.decode(HealthStateContent.self, forKey: .content)
        permissions = try container.decodeIfPresent(
            MetricPermissions.self,
            forKey: .permissions
        ) ?? .none
        hasVerifiedIdentity = try container.decodeIfPresent(Bool.self, forKey: .hasVerifiedIdentity) ?? false
        sync = try container.decodeIfPresent(SyncMetadata.self, forKey: .sync) ?? .initial
        connectionID = try container.decodeIfPresent(UUID.self, forKey: .connectionID)
        heartRateChart = try container.decodeIfPresent(HeartRateChartCache.self, forKey: .heartRateChart)
        deviceSync = try container.decodeIfPresent(DeviceSyncDiagnostic.self, forKey: .deviceSync)
    }
}
