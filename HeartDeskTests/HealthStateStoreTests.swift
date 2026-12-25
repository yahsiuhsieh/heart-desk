import Foundation
import XCTest

final class HealthStateStoreTests: XCTestCase {
    private var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "America/Chicago")!
        return calendar
    }

    func testSavedHealthStateEncodingRoundTrip() throws {
        let date = try makeDate(2026, 10, 30, 12)
        let state = Build2MockData.state(
            at: date,
            calendar: calendar
        )

        let data = try JSONEncoder().encode(state)
        let decoded = try JSONDecoder().decode(SavedHealthState.self, from: data)

        XCTAssertEqual(decoded, state)
    }

    func testBuild2StateWithoutPermissionsDecodesSafely() throws {
        let data = Data(#"""
        {
          "selection":["steps","sleep"],
          "content":{"unconnected":{}}
        }
        """#.utf8)
        let decoded = try JSONDecoder().decode(SavedHealthState.self, from: data)

        XCTAssertEqual(decoded.permissions, .none)
    }

    func testLegacyDemoFileDoesNotHideSavedConnection() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }

        let store = HealthStateStore(containerURL: directory)
        let id = UUID()
        let legacy = """
        {"schemaVersion":1,"state":{"selection":["steps"],"content":{"initialSyncFailed":{}},
        "permissions":["steps","sleep"],"hasVerifiedIdentity":true,"connectionID":"\(id.uuidString)",
        "sync":{"lastSyncedSelection":["steps"],"failureCount":0,"reconnectRequired":false}}}
        """
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data(legacy.utf8).write(to: directory.appendingPathComponent("widget-state.json"))
        try Data("{}".utf8).write(to: directory.appendingPathComponent("demo-state.json"))

        let state = store.load()
        XCTAssertTrue(state.hasVerifiedIdentity)
        XCTAssertEqual(state.connectionID, id)
        XCTAssertEqual(state.permissions, MetricPermissions([.steps, .sleep]))
        XCTAssertEqual(state.content, .initialSyncFailed)
        XCTAssertEqual(state.sync.needsFullSnapshot, true)

        try store.save(state)
        let rewritten = try String(contentsOf: store.fileURL, encoding: .utf8)
        XCTAssertFalse(rewritten.contains("selection"))
        XCTAssertFalse(rewritten.contains("lastSyncedSelection"))
        XCTAssertEqual(store.load(), state)
    }

    func testStoreRoundTripAndClear() throws {
        let directoryURL = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directoryURL) }

        let store = HealthStateStore(containerURL: directoryURL)
        let state = Build2MockData.state(at: try makeDate(2026, 10, 30, 12), calendar: calendar)

        XCTAssertEqual(store.load(), .initial)

        try store.save(state)
        XCTAssertEqual(store.load(), state)
        XCTAssertTrue(FileManager.default.fileExists(atPath: store.fileURL.path))
        XCTAssertEqual(
            try store.fileURL.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup,
            true
        )

        try store.clear()
        XCTAssertEqual(store.load(), .initial)
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.fileURL.path))
    }

    func testCorruptAndUnsupportedSnapshotsFallBackToInitialState() throws {
        let directoryURL = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directoryURL) }
        try FileManager.default.createDirectory(at: directoryURL, withIntermediateDirectories: true)

        let store = HealthStateStore(containerURL: directoryURL)
        try Data("not-json".utf8).write(to: store.fileURL)
        XCTAssertEqual(store.load(), .initial)

        try Data(#"{"schemaVersion":2,"state":{}}"#.utf8).write(to: store.fileURL)
        XCTAssertEqual(store.load(), .initial)
    }

    private func makeDate(
        _ year: Int,
        _ month: Int,
        _ day: Int,
        _ hour: Int
    ) throws -> Date {
        try XCTUnwrap(calendar.date(from: DateComponents(
            year: year,
            month: month,
            day: day,
            hour: hour
        )))
    }
}
