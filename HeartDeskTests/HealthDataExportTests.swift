import Foundation
import XCTest

@MainActor
final class HealthDataExportTests: XCTestCase {
    private let instant = Date(timeIntervalSince1970: 1_793_664_000.125)
    private let day = LocalDay(year: 2026, month: 1, day: 2)

    private func fixture() -> SavedHealthState {
        let sleep = SleepSession(minutesAsleep: 400,
                                 start: ZonedInstant(instant: instant, utcOffsetSeconds: -21600),
                                 end: ZonedInstant(instant: instant.addingTimeInterval(28800), utcOffsetSeconds: -18000),
                                 stages: .available(SleepStages(awakeMinutes: 0, lightMinutes: 240, remMinutes: nil, deepMinutes: 80)))
        let snapshot = HealthSnapshot(steps: .value(DailyMetricValue(value: 0, sourceDay: day)),
                                      sleep: .value(sleep), restingHeartRate: .permissionRequired,
                                      hrv: .value(DailyMetricValue(value: 47, sourceDay: day)),
                                      lastSuccessfulUpdate: instant)
        let reading = HeartRateDay(aggregationSeconds: nil, day: day, timeZoneIdentifier: "America/Chicago", intervals: [
            HeartRateInterval(start: instant, end: instant.addingTimeInterval(300), average: 71.25, minimum: 60.5, maximum: 90.75),
            HeartRateInterval(start: instant.addingTimeInterval(900), end: instant.addingTimeInterval(1200), average: 74, minimum: 65, maximum: 95)
        ])
        return SavedHealthState(content: .data(CurrentHealthData(snapshot: snapshot, lastSyncIssue: .offline)),
                                 permissions: .none, hasVerifiedIdentity: true,
                                 sync: SyncMetadata(failureCount: 7, nextAttempt: instant, reconnectRequired: true),
                                 connectionID: UUID(),
                                 heartRateChart: HeartRateChartCache(reading: reading, lastSuccessfulUpdate: instant,
                                                                   lastSyncIssue: .updateFailed, failureCount: 9, nextAttempt: instant))
    }

    private func withStore(_ body: (HealthStateStore, URL) throws -> Void) throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try body(HealthStateStore(containerURL: directory), directory)
    }

    private func object(_ data: Data) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    func testAllowlistDatesUnitsAndHiddenExpiredReadingsFromDisk() throws {
        try withStore { store, directory in
            let saved = fixture()
            try store.save(saved)
            let before = try Data(contentsOf: store.fileURL)
            let bytes = try HealthDataExport.prepare(store: store, exportedAt: instant)
            let file = directory.appendingPathComponent("export.json")
            try bytes.write(to: file, options: .atomic)
            let json = try object(Data(contentsOf: file))
            XCTAssertEqual(Set(json.keys), ["formatVersion", "exportedAt", "dateNotes", "snapshotUpdatedAt", "steps", "sleep", "restingHeartRate", "hrv", "heartRate", "history", "historyUnits"])
            XCTAssertEqual(json["formatVersion"] as? Int, 2)
            let timestamp = try XCTUnwrap(json["exportedAt"] as? String)
            XCTAssertTrue(timestamp.hasSuffix("Z"))
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            XCTAssertEqual(formatter.date(from: timestamp), instant)
            let steps = try XCTUnwrap(json["steps"] as? [String: Any])
            XCTAssertEqual(steps["sourceDate"] as? String, "2026-01-02")
            XCTAssertEqual(steps["value"] as? Int, 0, "Actual zero is preserved")
            XCTAssertEqual(steps["unit"] as? String, "steps")
            let hrv = try XCTUnwrap(json["hrv"] as? [String: Any])
            XCTAssertEqual(hrv["value"] as? Int, 47, "Unselected and unauthorized stored values remain exportable")
            XCTAssertEqual(hrv["unit"] as? String, "ms")
            let sleep = try XCTUnwrap(json["sleep"] as? [String: Any])
            XCTAssertTrue((sleep["start"] as? String)?.hasSuffix("-06:00") == true)
            XCTAssertTrue((sleep["end"] as? String)?.hasSuffix("-05:00") == true)
            XCTAssertEqual(sleep["minutesAsleep"] as? Int, 400)
            XCTAssertEqual(sleep["unit"] as? String, "minutes")
            let stages = try XCTUnwrap(sleep["stages"] as? [String: Any])
            XCTAssertNil(stages["rem"])
            XCTAssertEqual(stages["awake"] as? Int, 0)
            let rhr = try XCTUnwrap(json["restingHeartRate"] as? [String: Any])
            XCTAssertEqual(rhr["status"] as? String, "permissionRequired")
            XCTAssertEqual(rhr["unit"] as? String, "bpm")
            XCTAssertNil(rhr["value"])
            let chart = try XCTUnwrap(json["heartRate"] as? [String: Any])
            XCTAssertNil(chart["aggregationSeconds"], "Unknown resolution must not be invented")
            XCTAssertEqual(chart["timeZoneIdentifier"] as? String, "America/Chicago")
            XCTAssertEqual(chart["unit"] as? String, "bpm")
            let intervals = try XCTUnwrap(chart["intervals"] as? [[String: Any]])
            XCTAssertEqual(intervals.count, 2, "Do not fill missing buckets")
            XCTAssertEqual(Set(intervals[0].keys), ["start", "end", "average", "minimum", "maximum"])
            XCTAssertEqual(intervals[0]["average"] as? Double, 71.25)
            XCTAssertEqual(intervals[0]["minimum"] as? Double, 60.5)
            XCTAssertEqual(intervals[0]["maximum"] as? Double, 90.75)
            let text = String(decoding: bytes, as: UTF8.self)
            for forbidden in ["token", "OAuth", "userID", "connectionID", "permissions", "selection", "failureCount", "nextAttempt", "lastSyncIssue", "hasVerifiedIdentity", saved.connectionID!.uuidString] {
                XCTAssertFalse(text.localizedCaseInsensitiveContains(forbidden), forbidden)
            }
            XCTAssertTrue(text.contains("\n  "))
            XCTAssertEqual(try Data(contentsOf: store.fileURL), before, "Export must not clean expired disk data")
        }
    }

    func testChartOnlyExportDoesNotRequireCoreSnapshotOrConnection() throws {
        let state = SavedHealthState(content: .unconnected, heartRateChart: fixture().heartRateChart)
        let bytes = try JSONEncoder().encode(HealthDataExport(state: state, exportedAt: instant))
        let json = try object(bytes)
        XCTAssertNotNil(json["heartRate"])
        XCTAssertNil(json["snapshotUpdatedAt"])
        XCTAssertEqual((json["steps"] as? [String: Any])?["status"] as? String, "noData")
        XCTAssertNil((json["steps"] as? [String: Any])?["value"])
    }

    func testNoDataAndMissingFileNeverOpenSavePanel() throws {
        try withStore { store, _ in
            let model = CompanionAppModel(stateStore: store)
            model.exportMyData(chooseDestination: { XCTFail("No data"); return nil })
            XCTAssertEqual(model.exportNotice, "No saved health data to export.")
            let empty = HealthSnapshot(steps: .noData, sleep: .permissionRequired, restingHeartRate: .noData,
                                       hrv: .noData, lastSuccessfulUpdate: instant)
            try store.save(SavedHealthState(content: .data(CurrentHealthData(snapshot: empty, lastSyncIssue: nil))))
            model.exportMyData(chooseDestination: { XCTFail("No measurements"); return nil })
            XCTAssertEqual(model.exportNotice, "No saved health data to export.")
        }
    }

    func testCancellationWriteFailureAndSuccessOrderingWithoutNetworkOrKeychain() throws {
        try withStore { store, directory in
            // Model starts with no data: export must load the disk, not its published state.
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [ExportRejectNetworkProtocol.self]
            let model = CompanionAppModel(stateStore: store,
                tokenStore: { XCTFail("Export accessed Keychain"); throw CocoaError(.fileReadUnknown) },
                configuration: { XCTFail("Export loaded OAuth configuration"); throw CocoaError(.fileReadUnknown) },
                session: URLSession(configuration: config),
                authorize: { _ in XCTFail("Export started OAuth"); return nil },
                now: { self.instant })
            try store.save(fixture())
            let file = directory.appendingPathComponent("export.json")
            let before = try Data(contentsOf: store.fileURL)
            model.exportMyData(chooseDestination: {
                // Simulate native events while NSSavePanel runs its modal loop.
                model.syncOnLaunch()
                model.setSettingsVisible(true)
                model.refresh()
                return nil
            }, write: { _, _ in XCTFail("Cancelled") })
            XCTAssertEqual(try Data(contentsOf: store.fileURL), before)
            XCTAssertNil(model.exportNotice)
            model.exportMyData(chooseDestination: { file }, write: { _, _ in
                XCTAssertNil(model.exportNotice, "No premature success")
                throw CocoaError(.fileWriteNoPermission)
            })
            XCTAssertTrue(model.exportNotice?.contains("could not be saved") == true)
            model.exportMyData(chooseDestination: { file }, write: { bytes, url in
                XCTAssertNil(model.exportNotice)
                try bytes.write(to: url, options: .atomic)
            })
            XCTAssertEqual(model.exportNotice, "Health data exported successfully.")
            XCTAssertNotNil(try object(Data(contentsOf: file))["heartRate"])
            model.exportMyData(chooseDestination: { nil })
            XCTAssertNil(model.exportNotice, "Cancellation clears previous notice")
            let missingDirectory = directory.appendingPathComponent("missing/export.json")
            model.exportMyData(chooseDestination: { missingDirectory })
            XCTAssertTrue(model.exportNotice?.contains("could not be saved") == true)
            XCTAssertEqual(model.activity, .idle)
            XCTAssertEqual(model.state, .initial)
        }
    }

    func testSavePanelActivationCannotRefreshAnEligibleConnectedAccount() throws {
        try withStore { store, _ in
            try store.save(fixture().replacing(permissions: .all, sync: .initial))
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [ExportRejectNetworkProtocol.self]
            let model = CompanionAppModel(stateStore: store,
                tokenStore: { XCTFail("Activation during export accessed tokens"); throw CocoaError(.fileReadUnknown) },
                configuration: { XCTFail("Activation during export loaded OAuth"); throw CocoaError(.fileReadUnknown) },
                session: URLSession(configuration: config), now: { self.instant })
            XCTAssertTrue(model.canRefresh)
            let before = try Data(contentsOf: store.fileURL)
            model.exportMyData(chooseDestination: {
                XCTAssertFalse(model.canRefresh)
                model.syncOnLaunch()
                model.refresh()
                model.reloadHealthState()
                return nil
            })
            XCTAssertEqual(model.activity, .idle)
            XCTAssertTrue(model.canRefresh)
            XCTAssertEqual(try Data(contentsOf: store.fileURL), before)
        }
    }

    func testCorruptAndUnsupportedSnapshotsReportReadError() throws {
        try withStore { store, _ in
            let model = CompanionAppModel(stateStore: store)
            try store.save(fixture())
            var unsupported = try object(Data(contentsOf: store.fileURL))
            unsupported["schemaVersion"] = 999
            for data in [Data("broken".utf8), try JSONSerialization.data(withJSONObject: unsupported)] {
                try data.write(to: store.fileURL)
                model.exportMyData(chooseDestination: { XCTFail("Unreadable file"); return nil })
                XCTAssertTrue(model.exportNotice?.contains("could not be read") == true)
            }
        }
    }

    func testMissingSleepStageStatesStayMissing() throws {
        for stages in [SleepStageState.processing, .unavailable] {
            let sleep = SleepSession(minutesAsleep: 1, start: ZonedInstant(instant: instant, utcOffsetSeconds: 0),
                                     end: ZonedInstant(instant: instant, utcOffsetSeconds: 0), stages: stages)
            let snapshot = HealthSnapshot(steps: .noData, sleep: .value(sleep), restingHeartRate: .noData,
                                          hrv: .noData, lastSuccessfulUpdate: instant)
            let state = SavedHealthState(content: .data(CurrentHealthData(snapshot: snapshot, lastSyncIssue: nil)))
            let json = try object(JSONEncoder().encode(HealthDataExport(state: state, exportedAt: instant)))
            let exported = try XCTUnwrap((json["sleep"] as? [String: Any])?["stages"] as? [String: Any])
            XCTAssertEqual(Set(exported.keys), ["status", "unit"])
        }
    }
}

private final class ExportRejectNetworkProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool {
        XCTFail("Export must never issue a network request")
        return true
    }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() { client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet)) }
    override func stopLoading() {}
}
