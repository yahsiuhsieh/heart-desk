import Foundation
import SwiftData

// Calendar labels, not instants. UTC is used only to order/advance labels without DST drift.
extension LocalDay {
    static var labelCalendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        return calendar
    }
    var key: String { String(format: "%04d-%02d-%02d", year, month, day) }
    var labelDate: Date { date(in: Self.labelCalendar)! }
    func adding(_ days: Int) -> LocalDay {
        LocalDay(date: Self.labelCalendar.date(byAdding: .day, value: days, to: labelDate)!, calendar: Self.labelCalendar)
    }
    static func labels(from start: LocalDay, through end: LocalDay) -> [LocalDay] {
        guard start.key <= end.key else { return [] }
        let count = Self.labelCalendar.dateComponents([.day], from: start.labelDate, to: end.labelDate).day ?? 0
        return (0...count).map { start.adding($0) }
    }
}

struct HistoryDay: Equatable, Sendable, Identifiable {
    let day: LocalDay
    var values: [MetricKind: Double] = [:]
    var sleep: SleepSession?
    var fetchedAt: [MetricKind: Date] = [:]
    var id: String { day.key }
    func value(_ metric: MetricKind) -> Double? {
        metric == .sleep ? sleep.map { Double($0.minutesAsleep) } : values[metric]
    }
}

struct HistoryRange: Equatable, Sendable {
    let start: LocalDay
    let end: LocalDay
    var days: [LocalDay] { LocalDay.labels(from: start, through: end) }
}


enum DashboardHistorySchema: VersionedSchema {
    static var versionIdentifier: Schema.Version { .init(1, 0, 0) }
    static var models: [any PersistentModel.Type] { [DailySummary.self] }

    @Model final class DailySummary {
        @Attribute(.unique) var dateKey: String
        var accountID: String
        var year: Int
        var month: Int
        var day: Int
        var steps: Double?
        var restingHeartRate: Double?
        var hrv: Double?
        var sleepData: Data?
        var stepsFetchedAt: Date?
        var sleepFetchedAt: Date?
        var rhrFetchedAt: Date?
        var hrvFetchedAt: Date?

        init(day: LocalDay, accountID: String) {
            dateKey = day.key; year = day.year; month = day.month; self.day = day.day
            self.accountID = accountID
        }

        func decoded() throws -> HistoryDay {
            let label = LocalDay(year: year, month: month, day: day)
            guard (1...9999).contains(year), (1...12).contains(month), (1...31).contains(day),
                  let date = label.date(in: LocalDay.labelCalendar),
                  LocalDay(date: date, calendar: LocalDay.labelCalendar) == label,
                  dateKey == label.key, [steps, restingHeartRate, hrv].compactMap({ $0 }).allSatisfy({ $0.isFinite && $0 >= 0 }) else {
                throw DashboardHistoryStore.StoreError.invalidReading
            }
            var result = HistoryDay(day: label)
            result.values = [.steps: steps, .restingHeartRate: restingHeartRate, .hrv: hrv].compactMapValues { $0 }
            result.sleep = try sleepData.map { try JSONDecoder().decode(SleepSession.self, from: $0) }
            result.fetchedAt = [.steps: stepsFetchedAt, .sleep: sleepFetchedAt,
                                .restingHeartRate: rhrFetchedAt, .hrv: hrvFetchedAt].compactMapValues { $0 }
            return result
        }
    }
}

enum DashboardHistoryMigrationPlan: SchemaMigrationPlan {
    static var schemas: [any VersionedSchema.Type] { [DashboardHistorySchema.self] }
    static var stages: [MigrationStage] { [] }
}

// MainActor serializes all access to the SwiftData context.
@MainActor final class DashboardHistoryStore {
    enum StoreError: Error { case accountMismatch, invalidReading }
    private let container: ModelContainer
    private let context: ModelContext

    init(url: URL? = nil, inMemory: Bool = false) throws {
        let schema = Schema(versionedSchema: DashboardHistorySchema.self)
        let configuration: ModelConfiguration
        if let url {
            configuration = ModelConfiguration(schema: schema, url: url, cloudKitDatabase: .none)
        } else {
            configuration = ModelConfiguration(schema: schema, isStoredInMemoryOnly: inMemory, cloudKitDatabase: .none)
        }
        container = try ModelContainer(for: schema, migrationPlan: DashboardHistoryMigrationPlan.self,
                                       configurations: [configuration])
        context = ModelContext(container)
        context.autosaveEnabled = false
    }

    static func live() throws -> DashboardHistoryStore {
        let url = try liveStoreURL()
        var directory = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try directory.setResourceValues(values)
        return try DashboardHistoryStore(url: url)
    }

    private static func liveStoreURL() throws -> URL {
        let root = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                              appropriateFor: nil, create: false)
        return root.appendingPathComponent("HeartDesk/History/history.store")
    }

    static func removeLiveStore() throws { try removeStore(at: liveStoreURL()) }

    // Only for explicit local-data cleanup, after releasing the App's container.
    // Opening a corrupt/incompatible store must never silently delete it.
    static func removeStore(at url: URL) throws {
        var failure: Error?
        for suffix in ["", "-wal", "-shm"] {
            do { try FileManager.default.removeItem(at: URL(fileURLWithPath: url.path + suffix)) }
            catch CocoaError.fileNoSuchFile { }
            catch { if failure == nil { failure = error } }
        }
        if let failure { throw failure }
    }

    func boundAccountID() throws -> String? {
        let rows = try context.fetch(FetchDescriptor<DashboardHistorySchema.DailySummary>())
        let owner = rows.first?.accountID
        guard rows.allSatisfy({ $0.accountID == owner }) else { throw StoreError.accountMismatch }
        return owner
    }

    func read(accountID: String? = nil) throws -> [HistoryDay] {
        let rows = try context.fetch(FetchDescriptor<DashboardHistorySchema.DailySummary>(sortBy: [SortDescriptor(\.dateKey)]))
        if let accountID, rows.contains(where: { $0.accountID != accountID }) { throw StoreError.accountMismatch }
        return try rows.map { try $0.decoded() }
    }

    func commit(metric: MetricKind, range: HistoryRange, values: [LocalDay: Double] = [:],
                sleeps: [LocalDay: SleepSession] = [:], accountID: String, at date: Date,
                today: LocalDay) throws {
        guard values.values.allSatisfy({ $0.isFinite && $0 >= 0 }) else { throw StoreError.invalidReading }
        do {
            let rows = try context.fetch(FetchDescriptor<DashboardHistorySchema.DailySummary>())
            guard rows.allSatisfy({ $0.accountID == accountID }) else { throw StoreError.accountMismatch }
            var indexed = Dictionary(uniqueKeysWithValues: rows.map { ($0.dateKey, $0) })
            let cutoff = today.adding(-7).key
            for day in range.days where day.key >= cutoff && day.key <= today.key {
                let row = indexed[day.key] ?? DashboardHistorySchema.DailySummary(day: day, accountID: accountID)
                if indexed[day.key] == nil { context.insert(row); indexed[day.key] = row }
                switch metric {
                case .steps: row.steps = values[day]; row.stepsFetchedAt = date
                case .restingHeartRate: row.restingHeartRate = values[day]; row.rhrFetchedAt = date
                case .hrv: row.hrv = values[day]; row.hrvFetchedAt = date
                case .sleep:
                    row.sleepData = try sleeps[day].map { try JSONEncoder().encode($0) }
                    row.sleepFetchedAt = date
                }
            }
            for row in rows where row.dateKey < cutoff || row.dateKey > today.key { context.delete(row) }
            try context.save()
        } catch { context.rollback(); throw error }
    }

    func clear() throws {
        do {
            for row in try context.fetch(FetchDescriptor<DashboardHistorySchema.DailySummary>()) { context.delete(row) }
            try context.save()
        } catch { context.rollback(); throw error }
    }

    func prune(to range: HistoryRange) throws {
        do {
            for row in try context.fetch(FetchDescriptor<DashboardHistorySchema.DailySummary>())
                where row.dateKey < range.start.key || row.dateKey > range.end.key {
                context.delete(row)
            }
            try context.save()
        } catch { context.rollback(); throw error }
    }
}

enum HistoryFetchPlan {
    // Fetch the eight-date window newest first. Successful empty dates count as fetched.
    static func ranges(days: [HistoryDay], metric: MetricKind, today: LocalDay, now: Date,
                       manual: HistoryRange? = nil) -> [HistoryRange] {
        let indexed = Dictionary(uniqueKeysWithValues: days.map { ($0.day.key, $0) })

        let lower = today.adding(-7)
        let wanted = LocalDay.labels(from: lower, through: today).filter { day in
            if manual != nil { return true }
            guard let fetched = indexed[day.key]?.fetchedAt[metric] else { return true }
            return now.timeIntervalSince(fetched) >= 300 || fetched > now
        }.reversed()
        var result: [HistoryRange] = []
        for day in wanted {
            if let last = result.last, day.adding(1) == last.start {
                result[result.count - 1] = HistoryRange(start: day, end: last.end)
            } else { result.append(HistoryRange(start: day, end: day)) }
        }
        return result
    }
}
