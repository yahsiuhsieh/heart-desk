import Foundation
import Darwin

struct HealthStateStore: Sendable {
    let fileURL: URL

    init(containerURL: URL) {
        // Keep the original cache path so existing connections and readings survive updates.
        fileURL = containerURL.appendingPathComponent("widget-state.json", isDirectory: false)
    }

    init?() {
        guard let appGroupIdentifier = Bundle.main.object(forInfoDictionaryKey: "HealthStateAppGroup") as? String,
              !appGroupIdentifier.isEmpty, !appGroupIdentifier.contains("$("),
              let containerURL = FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: appGroupIdentifier
        ) else {
            return nil
        }

        self.init(containerURL: containerURL)
    }

    func load() -> SavedHealthState {
        (try? loadSavedState()) ?? .initial
    }

    // Read-only, with errors preserved so export cannot mistake a broken file for no data.
    func loadSavedState() throws -> SavedHealthState? {
        let data: Data
        do { data = try Data(contentsOf: fileURL) }
        catch CocoaError.fileReadNoSuchFile { return nil }
        let envelope = try Self.decoder.decode(StoredEnvelope.self, from: data)
        guard envelope.schemaVersion == StoredEnvelope.currentSchemaVersion else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return envelope.state
    }

    func save(_ state: SavedHealthState) throws {
        try withStateLock {
            try write(state)
        }
    }

    // Transform and persist under one short cross-process lock. Never await inside this closure.
    @discardableResult
    func update(_ transform: (inout SavedHealthState) throws -> Void) throws -> SavedHealthState {
        try withStateLock {
            let previous = load()
            var current = previous
            try transform(&current)
            if current != previous { try write(current) }
            return current
        }
    }

    func acquireSyncLease() throws -> HealthStoreFileLock? {
        try HealthStoreFileLock(directory: fileURL.deletingLastPathComponent(), name: "sync.lock", wait: false)
    }

    private func withStateLock<T>(_ operation: () throws -> T) throws -> T {
        guard let lease = try HealthStoreFileLock(directory: fileURL.deletingLastPathComponent(), name: "state.lock", wait: true) else {
            throw CocoaError(.fileWriteUnknown)
        }
        defer { withExtendedLifetime(lease) {} }
        return try operation()
    }

    private func write(_ state: SavedHealthState) throws {
        let directoryURL = fileURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(
            at: directoryURL,
            withIntermediateDirectories: true
        )

        let envelope = StoredEnvelope(
            schemaVersion: StoredEnvelope.currentSchemaVersion,
            state: state
        )
        let data = try Self.encoder.encode(envelope)
        try data.write(to: fileURL, options: .atomic)

        var resourceValues = URLResourceValues()
        resourceValues.isExcludedFromBackup = true
        var savedFileURL = fileURL
        try savedFileURL.setResourceValues(resourceValues)
    }

    func clear(removingTokens: () throws -> Void = {}) throws {
        var attemptedTokens = false
        do {
            try withStateLock {
                attemptedTokens = true
                var failure: Error?
                do { try removingTokens() } catch { failure = error }
                do {
                    if FileManager.default.fileExists(atPath: fileURL.path) {
                        do { try FileManager.default.removeItem(at: fileURL) }
                        catch {
                            // Leave no readable cache or live connection if unlink is denied.
                            try write(.initial)
                        }
                    }
                } catch { if failure == nil { failure = error } }
                if let failure { throw failure }
            }
        } catch {
            if !attemptedTokens {
                // A broken/unavailable lock must not prevent either cleanup attempt.
                // Token removal also makes old token-CAS writes fail when it succeeds.
                try? removingTokens()
                if FileManager.default.fileExists(atPath: fileURL.path) {
                    try? FileManager.default.removeItem(at: fileURL)
                }
            }
            throw error
        }
    }

    private static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return encoder
    }()

    private static let decoder = JSONDecoder()
}

private struct StoredEnvelope: Codable {
    static let currentSchemaVersion = 1

    let schemaVersion: Int
    let state: SavedHealthState
}

// flock is released by the kernel on process termination; no persisted lease can become stuck.
final class HealthStoreFileLock: @unchecked Sendable {
    private let descriptor: Int32

    init?(directory: URL, name: String, wait: Bool) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var url = directory.appendingPathComponent(name)
        let fd = Darwin.open(url.path, O_CREAT | O_RDWR | O_CLOEXEC, S_IRUSR | S_IWUSR)
        guard fd >= 0 else { throw CocoaError(.fileWriteUnknown) }
        if flock(fd, LOCK_EX | (wait ? 0 : LOCK_NB)) != 0 {
            let busy = errno == EWOULDBLOCK
            Darwin.close(fd)
            if busy { return nil }
            throw CocoaError(.fileWriteUnknown)
        }
        descriptor = fd
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? url.setResourceValues(values)
    }

    deinit { flock(descriptor, LOCK_UN); Darwin.close(descriptor) }
}
