import AppKit
import Foundation
import UniformTypeIdentifiers

// This is an export allowlist, deliberately separate from the persisted state schema.
// Do not add credentials, connection/permission identifiers, or sync/retry metadata here.
struct HealthDataExport: Encodable {
    let formatVersion = 2
    let exportedAt: String
    let dateNotes = "Timestamps include a UTC offset. sourceDate is a Gregorian calendar date; daily metric source time zones were not stored. Missing values are omitted, never estimated."
    let snapshotUpdatedAt: String?
    let steps: DailyMetric
    let sleep: SleepMetric
    let restingHeartRate: DailyMetric
    let hrv: DailyMetric
    let heartRate: HeartRate?
    let history: [HistoryRecord]
    let historyUnits = ["steps": "steps", "restingHeartRate": "bpm", "hrv": "ms", "sleep": "minutes"]

    struct HistoryRecord: Encodable {
        let sourceDate: String
        let steps: Double?
        let restingHeartRate: Double?
        let hrv: Double?
        let sleep: SleepMetric?

        init(_ day: HistoryDay) {
            sourceDate = day.day.key
            steps = day.values[.steps]
            restingHeartRate = day.values[.restingHeartRate]
            hrv = day.values[.hrv]
            sleep = day.sleep.map { SleepMetric(.value($0)) }
        }
    }

    struct DailyMetric: Encodable {
        let name: String
        let unit: String
        let status: String
        let sourceDate: String?
        let value: Int?

        init(name: String, unit: String, metric: MetricState<DailyMetricValue>) {
            self.name = name
            self.unit = unit
            status = HealthDataExport.status(metric)
            if case let .value(reading) = metric {
                sourceDate = HealthDataExport.day(reading.sourceDay)
                value = reading.value
            } else {
                sourceDate = nil
                value = nil
            }
        }
    }

    struct SleepMetric: Encodable {
        let name = "Sleep"
        let unit = "minutes"
        let status: String
        let sourceDate: String?
        let minutesAsleep: Int?
        let start: String?
        let end: String?
        let stages: Stages?

        init(_ metric: MetricState<SleepSession>) {
            status = HealthDataExport.status(metric)
            if case let .value(reading) = metric {
                sourceDate = HealthDataExport.day(reading.wakeDay)
                minutesAsleep = reading.minutesAsleep
                start = HealthDataExport.timestamp(reading.start.instant, offset: reading.start.utcOffsetSeconds)
                end = HealthDataExport.timestamp(reading.end.instant, offset: reading.end.utcOffsetSeconds)
                stages = Stages(reading.stages)
            } else {
                sourceDate = nil; minutesAsleep = nil; start = nil; end = nil; stages = nil
            }
        }
    }

    struct Stages: Encodable {
        let unit = "minutes"
        let status: String
        let awake: Int?
        let light: Int?
        let rem: Int?
        let deep: Int?

        init(_ state: SleepStageState) {
            switch state {
            case let .available(values):
                status = "available"
                awake = values.awakeMinutes; light = values.lightMinutes
                rem = values.remMinutes; deep = values.deepMinutes
            case .processing:
                status = "processing"
                awake = nil; light = nil; rem = nil; deep = nil
            case .unavailable:
                status = "unavailable"
                awake = nil; light = nil; rem = nil; deep = nil
            }
        }
    }

    struct HeartRate: Encodable {
        let name = "Heart Rate"
        let unit = "bpm"
        let sourceDate: String
        let timeZoneIdentifier: String
        let aggregationSeconds: Int?
        let updatedAt: String?
        let intervals: [Interval]

        struct Interval: Encodable {
            let start: String
            let end: String
            let average: Double
            let minimum: Double
            let maximum: Double
        }

        init(reading: HeartRateDay, updatedAt: Date?) {
            sourceDate = HealthDataExport.day(reading.day)
            timeZoneIdentifier = reading.timeZoneIdentifier
            aggregationSeconds = reading.aggregationSeconds
            self.updatedAt = updatedAt.map { HealthDataExport.timestamp($0) }
            intervals = reading.intervals.map {
                Interval(start: HealthDataExport.timestamp($0.start), end: HealthDataExport.timestamp($0.end),
                         average: $0.average, minimum: $0.minimum, maximum: $0.maximum)
            }
        }
    }

    init(state: SavedHealthState, exportedAt: Date, history: [HistoryDay] = []) throws {
        let snapshot: HealthSnapshot?
        if case let .data(data) = state.content { snapshot = data.snapshot } else { snapshot = nil }
        let reading = state.heartRateChart?.reading
        guard snapshot.map({ Self.hasValue($0.steps) || Self.hasValue($0.sleep)
            || Self.hasValue($0.restingHeartRate) || Self.hasValue($0.hrv) }) == true
            || reading?.intervals.isEmpty == false
            || history.contains(where: { !$0.values.isEmpty || $0.sleep != nil }) else { throw ExportError.noData }

        self.exportedAt = Self.timestamp(exportedAt)
        snapshotUpdatedAt = snapshot.map { Self.timestamp($0.lastSuccessfulUpdate) }
        steps = DailyMetric(name: "Steps", unit: "steps", metric: snapshot?.steps ?? .noData)
        sleep = SleepMetric(snapshot?.sleep ?? .noData)
        restingHeartRate = DailyMetric(name: "Resting Heart Rate", unit: "bpm", metric: snapshot?.restingHeartRate ?? .noData)
        hrv = DailyMetric(name: "Heart Rate Variability", unit: "ms", metric: snapshot?.hrv ?? .noData)
        heartRate = reading.map { HeartRate(reading: $0, updatedAt: state.heartRateChart?.lastSuccessfulUpdate) }
        self.history = history.sorted { $0.day.key < $1.day.key }.map(HistoryRecord.init)
    }

    enum ExportError: Error { case noData }

    static func prepare(store: HealthStateStore?, exportedAt: Date, history: [HistoryDay] = []) throws -> Data {
        guard let store else { throw CocoaError(.fileReadUnknown) }
        // Strict disk read only. Never resolve display expiry, clean the cache, or sync.
        let saved = try store.loadSavedState()
        guard saved != nil || !history.isEmpty else { throw ExportError.noData }
        return try encode(state: saved ?? .initial, exportedAt: exportedAt, history: history)
    }

    static func encode(state: SavedHealthState, exportedAt: Date, history: [HistoryDay]) throws -> Data {
        let document = try Self(state: state, exportedAt: exportedAt, history: history)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(document)
    }

    @MainActor
    static func chooseDestination() -> URL? {
        let panel = NSSavePanel()
        panel.title = "Export My Data"
        panel.message = "Save the health data currently stored by HeartDesk as readable JSON."
        panel.nameFieldStringValue = "HeartDesk-Health-Data.json"
        panel.allowedContentTypes = [.json]
        panel.canCreateDirectories = true
        panel.isExtensionHidden = false
        return panel.runModal() == .OK ? panel.url : nil
    }

    private static func hasValue<T>(_ metric: MetricState<T>) -> Bool {
        if case .value = metric { return true }
        return false
    }

    private static func status<T>(_ metric: MetricState<T>) -> String {
        switch metric {
        case .value: "available"
        case .noData: "noData"
        case .permissionRequired: "permissionRequired"
        }
    }

    private static func day(_ value: LocalDay) -> String {
        String(format: "%04d-%02d-%02d", value.year, value.month, value.day)
    }

    private static func timestamp(_ date: Date, offset: Int = 0) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        formatter.timeZone = TimeZone(secondsFromGMT: offset)
        return formatter.string(from: date)
    }
}
