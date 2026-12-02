import Foundation
#if canImport(SQLite3)
import SQLite3
#else
import CSQLite
#endif

public struct BatteryEpoch: Identifiable, Equatable {
    public let id: UUID
    public let createdAt: Date
    public let number: Int64
    public let sampleCount: Int64
}

public struct HistorySample: Identifiable, Equatable {
    public let id: Int64
    public let snapshot: BatterySnapshot
    public let session: UUID?
}

public enum HistoryEventKind: String, Codable {
    case recordingStarted, recordingStopped, sleep, telemetryUnavailable, clockChange, replacement, appQuit, manualSMC
}

public struct HistoryEvent: Identifiable, Equatable, Codable {
    public let id: Int64
    public let capturedAt: Date
    public let kind: HistoryEventKind
    public let detail: String
    public let session: UUID?
}

public enum HistoryError: Error {
    case sqlite(Int32), unsupportedSchema, invalidSample, unknownEpoch, activeEpoch, unsafeExportDestination
}

// One connection, serialized by the lock. No hardware access.
public final class BatteryHistory {
    private let db: OpaquePointer
    private let databaseURL: URL
    private let lock = NSLock()
    public convenience init(url: URL) throws {
        try self.init(url: url, readOnly: false)
    }
    private init(url: URL, readOnly: Bool) throws {
        var handle: OpaquePointer?
        let result = sqlite3_open_v2(url.path, &handle,
            (readOnly ? SQLITE_OPEN_READONLY : (SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE)) | SQLITE_OPEN_FULLMUTEX, nil)
        guard result == SQLITE_OK, let opened = handle else {
            if let handle = handle { sqlite3_close(handle) }
            throw HistoryError.sqlite(result)
        }
        db = opened
        databaseURL = url
        do {
            try check(sqlite3_busy_timeout(db, 2000))
            try execute("PRAGMA foreign_keys=ON")
            if readOnly {
                guard try scalar("PRAGMA user_version") == 6 else { throw HistoryError.unsupportedSchema }
                return
            }
            // Reject unsupported databases before changing their journal mode.
            guard (0...6).contains(try scalar("PRAGMA user_version")) else {
                throw HistoryError.unsupportedSchema
            }
            try statement("PRAGMA journal_mode=WAL") { stmt in
                let result = sqlite3_step(stmt)
                guard result == SQLITE_ROW, let mode = sqlite3_column_text(stmt, 0),
                      String(cString: mode).lowercased() == "wal" else {
                    throw HistoryError.sqlite(result == SQLITE_ROW ? SQLITE_ERROR : result)
                }
            }
            try execute("BEGIN IMMEDIATE")
            do {
                let version = try scalar("PRAGMA user_version")
                if version == 0 {
                    try execute("CREATE TABLE battery_epoch(id TEXT PRIMARY KEY, created_at REAL NOT NULL)")
                    try execute("CREATE TABLE sample(id INTEGER PRIMARY KEY, epoch TEXT NOT NULL REFERENCES battery_epoch(id), captured_at REAL NOT NULL, payload TEXT NOT NULL, UNIQUE(epoch,captured_at))")
                    try execute("PRAGMA user_version=1")
                }
                if version == 0 || version == 1 {
                    try execute("CREATE TABLE history_event(id INTEGER PRIMARY KEY, epoch TEXT NOT NULL REFERENCES battery_epoch(id), captured_at REAL NOT NULL, kind TEXT NOT NULL, detail TEXT NOT NULL, session TEXT)")
                    try execute("CREATE INDEX history_event_epoch ON history_event(epoch,id)")
                    try execute("PRAGMA user_version=2")
                }
                if (0...2).contains(version) {
                    try execute("ALTER TABLE sample ADD COLUMN session TEXT")
                    try execute("PRAGMA user_version=3")
                }
                if (0...3).contains(version) {
                    try execute("ALTER TABLE battery_epoch ADD COLUMN identity TEXT")
                    try execute("PRAGMA user_version=4")
                }
                if (0...4).contains(version) {
                    try execute("CREATE TABLE history_current(epoch TEXT REFERENCES battery_epoch(id))")
                    try execute("INSERT INTO history_current SELECT id FROM battery_epoch ORDER BY rowid DESC LIMIT 1")
                    try execute("CREATE INDEX battery_identity_lookup ON battery_epoch(identity)")
                    try execute("PRAGMA user_version=5")
                }
                if (0...5).contains(version) {
                    try execute("CREATE TABLE sample_v6(id INTEGER PRIMARY KEY, epoch TEXT NOT NULL REFERENCES battery_epoch(id), captured_at REAL NOT NULL, payload TEXT NOT NULL, session TEXT)")
                    try execute("INSERT INTO sample_v6(id,epoch,captured_at,payload,session) SELECT id,epoch,captured_at,payload,session FROM sample")
                    try execute("DROP TABLE sample")
                    try execute("ALTER TABLE sample_v6 RENAME TO sample")
                    try execute("CREATE UNIQUE INDEX sample_legacy_timestamp ON sample(epoch,captured_at) WHERE session IS NULL")
                    try execute("CREATE UNIQUE INDEX sample_session_timestamp ON sample(epoch,session,captured_at) WHERE session IS NOT NULL")
                    try execute("CREATE INDEX sample_epoch_timestamp ON sample(epoch,captured_at,id)")
                    try execute("PRAGMA user_version=6")
                } else if version != 6 { throw HistoryError.unsupportedSchema }
                try execute("COMMIT")
            } catch { try? execute("ROLLBACK"); throw error }
        } catch { sqlite3_close(db); throw error }
    }
    deinit { sqlite3_close(db) }

    private func check(_ result: Int32) throws {
        guard result == SQLITE_OK else { throw HistoryError.sqlite(result) }
    }
    private func execute(_ sql: String) throws {
        try check(sqlite3_exec(db, sql, nil, nil, nil))
    }
    private func statement<T>(_ sql: String, _ work: (OpaquePointer) throws -> T) throws -> T {
        var stmt: OpaquePointer?
        try check(sqlite3_prepare_v2(db, sql, -1, &stmt, nil))
        guard let stmt = stmt else { throw HistoryError.sqlite(SQLITE_ERROR) }
        defer { sqlite3_finalize(stmt) }
        return try work(stmt)
    }
    private func scalar(_ sql: String) throws -> Int64 {
        try statement(sql) { stmt in
            let result = sqlite3_step(stmt)
            guard result == SQLITE_ROW else { throw HistoryError.sqlite(result) }
            return sqlite3_column_int64(stmt, 0)
        }
    }
    private func bind(_ value: String, _ index: Int32, _ stmt: OpaquePointer) throws {
        try check(sqlite3_bind_text(stmt, index, value, -1,
            unsafeBitCast(-1, to: sqlite3_destructor_type.self)))
    }
    private func done(_ stmt: OpaquePointer) throws {
        let result = sqlite3_step(stmt)
        guard result == SQLITE_DONE else { throw HistoryError.sqlite(result) }
    }
    // Legacy epochs have no identity. Never automatically attach new observations
    // to them: preserve them as separate archives.
    private func resolveUnlocked(identity: String?, at date: Date) throws -> UUID {
        if let identity = identity {
            let existing: UUID? = try statement("SELECT id FROM battery_epoch WHERE identity=? ORDER BY rowid DESC LIMIT 1") { stmt in
                try bind(identity, 1, stmt)
                let result = sqlite3_step(stmt)
                if result == SQLITE_DONE { return nil }
                guard result == SQLITE_ROW, let value = sqlite3_column_text(stmt, 0),
                      let id = UUID(uuidString: String(cString: value)) else { throw HistoryError.unknownEpoch }
                return id
            }
            if let existing = existing { return existing }
        }
        let id = UUID()
        try statement("INSERT INTO battery_epoch(id,created_at,identity) VALUES (?,?,?)") { stmt in
            try bind(id.uuidString, 1, stmt)
            try check(sqlite3_bind_double(stmt, 2, date.timeIntervalSince1970))
            if let identity = identity { try bind(identity, 3, stmt) }
            else { try check(sqlite3_bind_null(stmt, 3)) }
            try done(stmt)
        }
        return id
    }

    private func setCurrent(_ id: UUID) throws {
        try execute("DELETE FROM history_current")
        try statement("INSERT INTO history_current(epoch) VALUES (?)") { stmt in
            try bind(id.uuidString, 1, stmt)
            try done(stmt)
        }
    }

    public func resolveEpoch(identity: String, at date: Date) throws -> UUID {
        lock.lock(); defer { lock.unlock() }
        guard !identity.isEmpty, date.timeIntervalSince1970.isFinite else { throw HistoryError.invalidSample }
        try execute("BEGIN IMMEDIATE")
        do {
            let id = try resolveUnlocked(identity: identity, at: date)
            try setCurrent(id)
            try execute("COMMIT")
            return id
        } catch { try? execute("ROLLBACK"); throw error }
    }

    // Unknown identities receive a new isolated epoch for each uninterrupted
    // session; they are never matched to an existing physical battery.
    public func beginSession(identity: String?, sample: BatterySnapshot, session: UUID) throws -> UUID {
        lock.lock(); defer { lock.unlock() }
        guard sample.capturedAt.timeIntervalSince1970.isFinite, sample.percentage != nil,
              identity?.isEmpty != true else { throw HistoryError.invalidSample }
        try execute("BEGIN IMMEDIATE")
        do {
            let id = try resolveUnlocked(identity: identity, at: sample.capturedAt)
            try setCurrent(id)
            try appendEventUnlocked(epoch: id, at: sample.capturedAt, kind: .recordingStarted,
                detail: identity == nil ? "Unidentified battery; isolated session" : "Automatic battery identification", session: session)
            try appendUnlocked(sample, epoch: id, session: session)
            try execute("COMMIT")
            return id
        } catch { try? execute("ROLLBACK"); throw error }
    }

    public func createEpoch(at date: Date) throws -> UUID {
        lock.lock(); defer { lock.unlock() }
        guard date.timeIntervalSince1970.isFinite else { throw HistoryError.invalidSample }
        let id = UUID()
        try execute("BEGIN IMMEDIATE")
        do {
            try statement("INSERT INTO battery_epoch(id,created_at) VALUES (?,?)") { stmt in
                try bind(id.uuidString, 1, stmt)
                try check(sqlite3_bind_double(stmt, 2, date.timeIntervalSince1970))
                try done(stmt)
            }
            try setCurrent(id)
            try execute("COMMIT")
            return id
        } catch { try? execute("ROLLBACK"); throw error }
    }
    public func appendEvent(epoch: UUID, at date: Date, kind: HistoryEventKind, detail: String = "", session: UUID? = nil) throws {
        lock.lock(); defer { lock.unlock() }
        try appendEventUnlocked(epoch: epoch, at: date, kind: kind, detail: detail, session: session)
    }
    private func appendEventUnlocked(epoch: UUID, at date: Date, kind: HistoryEventKind, detail: String, session: UUID?) throws {
        guard date.timeIntervalSince1970.isFinite else { throw HistoryError.invalidSample }
        try statement("INSERT INTO history_event(epoch,captured_at,kind,detail,session) VALUES (?,?,?,?,?)") { stmt in
            try bind(epoch.uuidString, 1, stmt)
            try check(sqlite3_bind_double(stmt, 2, date.timeIntervalSince1970))
            try bind(kind.rawValue, 3, stmt)
            try bind(detail, 4, stmt)
            if let session = session { try bind(session.uuidString, 5, stmt) }
            else { try check(sqlite3_bind_null(stmt, 5)) }
            try done(stmt)
        }
    }

    public func events(epoch: UUID, limit: Int = 1000) throws -> [HistoryEvent] {
        lock.lock(); defer { lock.unlock() }
        guard (1...10000).contains(limit) else { throw HistoryError.invalidSample }
        return try eventsUnlocked(epoch: epoch, limit: limit)
    }
    private func eventsUnlocked(epoch: UUID, limit: Int) throws -> [HistoryEvent] {
        return try statement("SELECT id,captured_at,kind,detail,session FROM history_event WHERE epoch=? ORDER BY id DESC LIMIT ?") { stmt in
            try bind(epoch.uuidString, 1, stmt)
            try check(sqlite3_bind_int64(stmt, 2, Int64(limit)))
            var values: [HistoryEvent] = []
            while true {
                let result = sqlite3_step(stmt)
                if result == SQLITE_DONE { return values }
                guard result == SQLITE_ROW, let kind = sqlite3_column_text(stmt, 2),
                      let eventKind = HistoryEventKind(rawValue: String(cString: kind)),
                      let detail = sqlite3_column_text(stmt, 3) else { throw HistoryError.sqlite(result) }
                let session = sqlite3_column_text(stmt, 4).flatMap { UUID(uuidString: String(cString: $0)) }
                values.append(HistoryEvent(id: sqlite3_column_int64(stmt, 0),
                    capturedAt: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 1)),
                    kind: eventKind, detail: String(cString: detail), session: session))
            }
        }
    }

    // Export an immutable, transactionally consistent JSON Lines stream without
    // loading the entire history into memory. The caller supplies a new file.
    public func export(epoch: UUID, to url: URL) throws {
        let reader = try BatteryHistory(url: databaseURL, readOnly: true)
        try reader.exportSnapshot(epoch: epoch, to: url)
    }
    private func exportSnapshot(epoch: UUID, to url: URL) throws {
        lock.lock(); defer { lock.unlock() }
        guard url.isFileURL, !FileManager.default.fileExists(atPath: url.path) else {
            throw HistoryError.unsafeExportDestination
        }
        let temporary = url.deletingLastPathComponent().appendingPathComponent(".durly-export-" + UUID().uuidString)
        guard FileManager.default.createFile(atPath: temporary.path, contents: nil,
                attributes: [.posixPermissions: 0o600]) else { throw HistoryError.unsafeExportDestination }
        defer { try? FileManager.default.removeItem(at: temporary) }
        let handle = try FileHandle(forWritingTo: temporary)
        defer { try? handle.close() }
        func write(_ object: [String: Any]) throws {
            var data = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
            data.append(10)
            try handle.write(contentsOf: data)
        }
        try execute("BEGIN")
        do {
            try statement("SELECT created_at FROM battery_epoch WHERE id=?") { stmt in
                try bind(epoch.uuidString, 1, stmt)
                guard sqlite3_step(stmt) == SQLITE_ROW else { throw HistoryError.unknownEpoch }
                try write(["type": "metadata", "version": 1, "epoch": epoch.uuidString,
                           "registeredUnixSeconds": sqlite3_column_double(stmt, 0),
                           "coverage": "Samples without session are legacy; unclosed sessions have unknown end. Do not infer continuous coverage."])
            }
            try statement("SELECT id,captured_at,payload,session FROM sample WHERE epoch=? ORDER BY id") { stmt in
                try bind(epoch.uuidString, 1, stmt)
                while true {
                    let result = sqlite3_step(stmt)
                    if result == SQLITE_DONE { break }
                    guard result == SQLITE_ROW, let value = sqlite3_column_text(stmt, 2) else {
                        throw HistoryError.sqlite(result)
                    }
                    let payload = try JSONSerialization.jsonObject(with: Data(String(cString: value).utf8))
                    var row: [String: Any] = ["type": "sample", "id": sqlite3_column_int64(stmt, 0),
                               "unixSeconds": sqlite3_column_double(stmt, 1), "snapshot": payload]
                    if let session = sqlite3_column_text(stmt, 3) { row["session"] = String(cString: session) }
                    try write(row)
                }
            }
            try statement("SELECT id,captured_at,kind,detail,session FROM history_event WHERE epoch=? ORDER BY id") { stmt in
                try bind(epoch.uuidString, 1, stmt)
                while true {
                    let result = sqlite3_step(stmt)
                    if result == SQLITE_DONE { break }
                    guard result == SQLITE_ROW, let kind = sqlite3_column_text(stmt, 2),
                          let detail = sqlite3_column_text(stmt, 3) else { throw HistoryError.sqlite(result) }
                    var row: [String: Any] = ["type": "event", "id": sqlite3_column_int64(stmt, 0),
                        "unixSeconds": sqlite3_column_double(stmt, 1), "kind": String(cString: kind),
                        "detail": String(cString: detail)]
                    if let session = sqlite3_column_text(stmt, 4) { row["session"] = String(cString: session) }
                    try write(row)
                }
            }
            try execute("COMMIT")
        } catch { try? execute("ROLLBACK"); throw error }
        try handle.synchronize()
        try handle.close()
        try FileManager.default.moveItem(at: temporary, to: url)
    }

    // Protect the most recently active epoch, even after recording stops.
    public func deleteArchivedEpoch(_ epoch: UUID) throws {
        lock.lock(); defer { lock.unlock() }
        try execute("BEGIN IMMEDIATE")
        do {
            try statement("SELECT epoch FROM history_current LIMIT 1") { stmt in
                guard sqlite3_step(stmt) == SQLITE_ROW, let value = sqlite3_column_text(stmt, 0) else {
                    throw HistoryError.unknownEpoch
                }
                guard String(cString: value) != epoch.uuidString else { throw HistoryError.activeEpoch }
            }
            for sql in ["DELETE FROM sample WHERE epoch=?", "DELETE FROM history_event WHERE epoch=?", "DELETE FROM battery_epoch WHERE id=?"] {
                try statement(sql) { stmt in
                    try bind(epoch.uuidString, 1, stmt)
                    try done(stmt)
                }
            }
            guard sqlite3_changes(db) == 1 else { throw HistoryError.unknownEpoch }
            try execute("COMMIT")
        } catch { try? execute("ROLLBACK"); throw error }
    }

    public func epochs() throws -> [BatteryEpoch] {
        lock.lock(); defer { lock.unlock() }
        return try statement("SELECT e.id,e.created_at,e.rowid,(SELECT COUNT(*) FROM sample s WHERE s.epoch=e.id) FROM battery_epoch e ORDER BY e.rowid DESC") { stmt in
            var values: [BatteryEpoch] = []
            while true {
                let result = sqlite3_step(stmt)
                if result == SQLITE_DONE { return values }
                guard result == SQLITE_ROW, let value = sqlite3_column_text(stmt, 0),
                      let id = UUID(uuidString: String(cString: value)) else {
                    throw HistoryError.sqlite(result)
                }
                values.append(BatteryEpoch(id: id,
                    createdAt: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 1)),
                    number: sqlite3_column_int64(stmt, 2),
                    sampleCount: sqlite3_column_int64(stmt, 3)))
            }
        }
    }

    public func observedBaseline(epoch: UUID) throws -> BatterySnapshot? {
        lock.lock(); defer { lock.unlock() }
        return try statement("SELECT payload FROM sample WHERE epoch=? ORDER BY id ASC LIMIT 1") { stmt in
            try bind(epoch.uuidString, 1, stmt)
            let result = sqlite3_step(stmt)
            if result == SQLITE_DONE { return nil }
            guard result == SQLITE_ROW, let value = sqlite3_column_text(stmt, 0) else {
                throw HistoryError.sqlite(result)
            }
            return try JSONDecoder().decode(BatterySnapshot.self, from: Data(String(cString: value).utf8))
        }
    }

    public func latestEpoch() throws -> UUID? {
        lock.lock(); defer { lock.unlock() }
        return try statement("SELECT epoch FROM history_current LIMIT 1") { stmt in
            let result = sqlite3_step(stmt)
            if result == SQLITE_DONE { return nil }
            guard result == SQLITE_ROW, let value = sqlite3_column_text(stmt, 0),
                  let id = UUID(uuidString: String(cString: value)) else {
                throw HistoryError.unknownEpoch
            }
            return id
        }
    }

    // The caller must explicitly select a confirmed epoch. Never infer replacement
    // from capacity or cycles. A duplicate timestamp is rejected, not overwritten.
    public func append(_ sample: BatterySnapshot, epoch: UUID, session: UUID? = nil) throws {
        lock.lock(); defer { lock.unlock() }
        try appendUnlocked(sample, epoch: epoch, session: session)
    }
    private func appendUnlocked(_ sample: BatterySnapshot, epoch: UUID, session: UUID?) throws {
        guard sample.capturedAt.timeIntervalSince1970.isFinite else { throw HistoryError.invalidSample }
        let data = try JSONEncoder().encode(sample)
        guard let payload = String(data: data, encoding: .utf8) else { throw HistoryError.invalidSample }
        try statement("INSERT INTO sample(epoch,captured_at,payload,session) VALUES (?,?,?,?)") { stmt in
            try bind(epoch.uuidString, 1, stmt)
            try check(sqlite3_bind_double(stmt, 2, sample.capturedAt.timeIntervalSince1970))
            try bind(payload, 3, stmt)
            if let session = session { try bind(session.uuidString, 4, stmt) }
            else { try check(sqlite3_bind_null(stmt, 4)) }
            try done(stmt)
        }
    }
    public func samples(epoch: UUID, limit: Int = 1000) throws -> [BatterySnapshot] {
        try sampleRecords(epoch: epoch, limit: limit).map { $0.snapshot }
    }
    public func sampleRecords(epoch: UUID, limit: Int = 1000) throws -> [HistorySample] {
        lock.lock(); defer { lock.unlock() }
        guard (1...10000).contains(limit) else { throw HistoryError.invalidSample }
        return try sampleRecordsUnlocked(epoch: epoch, limit: limit)
    }
    private func sampleRecordsUnlocked(epoch: UUID, limit: Int) throws -> [HistorySample] {
        return try statement("SELECT payload,id,session FROM sample WHERE epoch=? ORDER BY captured_at DESC,id DESC LIMIT ?") { stmt in
            try bind(epoch.uuidString, 1, stmt)
            try check(sqlite3_bind_int64(stmt, 2, Int64(limit)))
            var values: [HistorySample] = []
            while true {
                let result = sqlite3_step(stmt)
                if result == SQLITE_DONE { return values }
                guard result == SQLITE_ROW, let value = sqlite3_column_text(stmt, 0) else {
                    throw HistoryError.sqlite(result)
                }
                let data = Data(String(cString: value).utf8)
                let snapshot = try JSONDecoder().decode(BatterySnapshot.self, from: data)
                let session = sqlite3_column_text(stmt, 2).flatMap { UUID(uuidString: String(cString: $0)) }
                values.append(HistorySample(id: sqlite3_column_int64(stmt, 1), snapshot: snapshot, session: session))
            }
        }
    }

    // Consistent read snapshot on a separate read-only connection. Bounded
    // input deliberately reports truncation instead of implying full coverage.
    public func analyticsInput(epoch: UUID, limit: Int = 10000) throws -> AnalyticsInput {
        guard (1...10000).contains(limit) else { throw HistoryError.invalidSample }
        let reader = try BatteryHistory(url: databaseURL, readOnly: true)
        return try reader.analyticsInputUnlocked(epoch: epoch, limit: limit)
    }

    private func analyticsInputUnlocked(epoch: UUID, limit: Int) throws -> AnalyticsInput {
        lock.lock(); defer { lock.unlock() }
        try execute("BEGIN")
        do {
            try statement("SELECT id FROM battery_epoch WHERE id=?") { stmt in
                try bind(epoch.uuidString, 1, stmt)
                let result = sqlite3_step(stmt)
                guard result == SQLITE_ROW else {
                    if result == SQLITE_DONE { throw HistoryError.unknownEpoch }
                    throw HistoryError.sqlite(result)
                }
            }
            let rows = try sampleRecordsUnlocked(epoch: epoch, limit: limit + 1)
            let events = try eventsUnlocked(epoch: epoch, limit: limit + 1)
            let input = AnalyticsInput(epoch: epoch, samples: Array(rows.prefix(limit)),
                events: Array(events.prefix(limit)), truncated: rows.count > limit || events.count > limit)
            try execute("COMMIT")
            return input
        } catch { try? execute("ROLLBACK"); throw error }
    }
}
