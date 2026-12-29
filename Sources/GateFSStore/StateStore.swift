import Foundation
import GateFSContracts

/// The single entry point for all persisted state. Creates `<directory>/gatefs.sqlite` and `<directory>/objects/` with 0700 directories and 0600 files.
public final class StateStore {
    public let directory: URL
    public let content: ContentStore
    private let database: SQLiteDatabase

    public var databasePath: URL {
        directory.appending(path: "gatefs.sqlite")
    }

    public init(directory: URL) throws {
        try Self.ensureDirectory(directory)
        let dbURL = directory.appending(path: "gatefs.sqlite")
        let database = try SQLiteDatabase(path: dbURL.path)
        try Schema.migrate(database)
        try Self.secureDatabaseFiles(at: dbURL)
        let content = try ContentStore(directory: directory)
        self.directory = directory
        self.database = database
        self.content = content
    }

    public func withTransaction<T>(_ body: () throws -> T) throws -> T {
        try database.withTransaction(body)
    }

    // MARK: - Rules

    public func saveRule(_ record: RuleRecord) throws {
        let policyText = try encodeJSON(record.rule.policy)
        let reasonsText = try encodeJSON(record.reasons)
        let bindings: [SQLValue] = [
            .text(record.rule.id.uuidString),
            .text(record.rule.path),
            .text(record.rule.kind.rawValue),
            .text(policyText),
            .real(record.rule.createdAt.timeIntervalSince1970),
            .text(record.rootIdentity),
            .text(record.health.rawValue),
            .text(reasonsText),
            record.lastReconcileAt.map { .real($0.timeIntervalSince1970) } ?? .null,
        ]
        do {
            try database.execute(
                """
                INSERT INTO rules (id, path, kind, policy, created_at, root_identity, health, reasons, last_reconciled_at)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT(id) DO UPDATE SET
                  path = excluded.path,
                  kind = excluded.kind,
                  policy = excluded.policy,
                  created_at = excluded.created_at,
                  root_identity = excluded.root_identity,
                  health = excluded.health,
                  reasons = excluded.reasons,
                  last_reconciled_at = excluded.last_reconciled_at
                """,
                bindings
            )
        } catch {
            if database.lastFailureIsConstraint, database.lastErrorMessage.contains("rules.path") {
                throw GateFSError.invalidArgument("path already managed: \(record.rule.path)")
            }
            throw error
        }
    }

    public func rule(id: UUID) throws -> RuleRecord? {
        let rows = try database.query(
            "SELECT \(Self.ruleColumns) FROM rules WHERE id = ?",
            [.text(id.uuidString)]
        )
        return try rows.first.map(decodeRule)
    }

    public func rule(atPath path: String) throws -> RuleRecord? {
        let rows = try database.query(
            "SELECT \(Self.ruleColumns) FROM rules WHERE path = ?",
            [.text(path)]
        )
        return try rows.first.map(decodeRule)
    }

    public func rules() throws -> [RuleRecord] {
        let rows = try database.query("SELECT \(Self.ruleColumns) FROM rules ORDER BY created_at")
        return try rows.map(decodeRule)
    }

    public func deleteRule(id: UUID) throws {
        try database.execute("DELETE FROM rules WHERE id = ?", [.text(id.uuidString)])
    }

    // MARK: - Units

    public func saveUnit(_ record: UnitRecord) throws {
        try database.execute(
            """
            INSERT INTO units (rule_id, relative_path, baseline_digest, generation)
            VALUES (?, ?, ?, ?)
            ON CONFLICT(rule_id, relative_path) DO UPDATE SET
              baseline_digest = excluded.baseline_digest,
              generation = excluded.generation
            """,
            [
                .text(record.ruleID.uuidString),
                .text(record.relativePath),
                .text(record.baselineDigest),
                .integer(Int64(record.generation)),
            ]
        )
    }

    public func units(ruleID: UUID) throws -> [UnitRecord] {
        let rows = try database.query(
            "SELECT \(Self.unitColumns) FROM units WHERE rule_id = ? ORDER BY relative_path",
            [.text(ruleID.uuidString)]
        )
        return try rows.map(decodeUnit)
    }

    public func deleteUnits(ruleID: UUID) throws {
        try database.execute("DELETE FROM units WHERE rule_id = ?", [.text(ruleID.uuidString)])
    }

    // MARK: - Manifests

    public func saveManifest(_ manifest: Manifest) throws {
        let entriesText = try encodeJSON(manifest.entries)
        try database.execute(
            "INSERT OR IGNORE INTO manifests (digest, entries) VALUES (?, ?)",
            [.text(manifest.digest), .text(entriesText)]
        )
    }

    public func manifest(digest: String) throws -> Manifest? {
        let rows = try database.query(
            "SELECT entries FROM manifests WHERE digest = ?",
            [.text(digest)]
        )
        guard let row = rows.first, let entriesText = row.first?.stringValue else {
            return nil
        }
        let entries = try decodeJSON([ManifestEntry].self, from: entriesText)
        let manifest = Manifest(entries: entries)
        guard manifest.digest == digest else {
            throw GateFSError.storageFailure("stored manifest digest mismatch: \(digest)")
        }
        return manifest
    }

    /// Stores every file's bytes from `contents` into the content store (deduplicated), then inserts the manifest row. Must be called inside `withTransaction` if combined with other writes.
    public func saveManifest(_ manifest: Manifest, contents: [String: Data]) throws {
        for relativePath in contents.keys.sorted() {
            guard let data = contents[relativePath] else { continue }
            let digest = try content.put(data)
            if let entry = manifest.entry(at: relativePath), entry.kind == .file, entry.digest != digest {
                throw GateFSError.storageFailure("content digest mismatch for \(relativePath)")
            }
        }
        try saveManifest(manifest)
    }

    // MARK: - Changes

    public func saveChange(_ record: ChangeRecord) throws {
        let bindings: [SQLValue] = [
            .text(record.id.uuidString),
            .text(record.ruleID.uuidString),
            .text(record.unit),
            .text(record.beforeDigest),
            .text(record.afterDigest),
            .integer(Int64(record.generation)),
            .real(record.firstSeen.timeIntervalSince1970),
            record.deadline.map { .real($0.timeIntervalSince1970) } ?? .null,
            .text(record.state.rawValue),
            record.reason.map { .text($0) } ?? .null,
        ]
        do {
            try database.execute(
                """
                INSERT INTO changes (id, rule_id, unit, before_digest, after_digest, generation, first_seen, deadline, state, reason)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT(id) DO UPDATE SET
                  rule_id = excluded.rule_id,
                  unit = excluded.unit,
                  before_digest = excluded.before_digest,
                  after_digest = excluded.after_digest,
                  generation = excluded.generation,
                  first_seen = excluded.first_seen,
                  deadline = excluded.deadline,
                  state = excluded.state,
                  reason = excluded.reason
                """,
                bindings
            )
        } catch {
            if isActiveChangeConstraint() {
                throw GateFSError.invalidArgument("unit already has an active change: \(record.unit)")
            }
            throw error
        }
    }

    public func change(id: UUID) throws -> ChangeRecord? {
        let rows = try database.query(
            "SELECT \(Self.changeColumns) FROM changes WHERE id = ?",
            [.text(id.uuidString)]
        )
        return try rows.first.map(decodeChange)
    }

    public func changes(ruleID: UUID?, states: [ChangeState]?) throws -> [ChangeRecord] {
        var clauses: [String] = []
        var bindings: [SQLValue] = []
        if let ruleID {
            clauses.append("rule_id = ?")
            bindings.append(.text(ruleID.uuidString))
        }
        if let states {
            if states.isEmpty {
                return []
            }
            let placeholders = states.map { _ in "?" }.joined(separator: ", ")
            clauses.append("state IN (\(placeholders))")
            bindings.append(contentsOf: states.map { .text($0.rawValue) })
        }
        var sql = "SELECT \(Self.changeColumns) FROM changes"
        if !clauses.isEmpty {
            sql += " WHERE " + clauses.joined(separator: " AND ")
        }
        sql += " ORDER BY first_seen"
        let rows = try database.query(sql, bindings)
        return try rows.map(decodeChange)
    }

    public func activeChange(ruleID: UUID, unit: String) throws -> ChangeRecord? {
        let rows = try database.query(
            """
            SELECT \(Self.changeColumns) FROM changes
            WHERE rule_id = ? AND unit = ? AND state IN ('pending','checking','applying','conflict')
            LIMIT 1
            """,
            [.text(ruleID.uuidString), .text(unit)]
        )
        return try rows.first.map(decodeChange)
    }

    public func deleteChange(id: UUID) throws {
        try database.execute("DELETE FROM changes WHERE id = ?", [.text(id.uuidString)])
    }

    // MARK: - Operations

    public func saveOperation(_ record: OperationRecord) throws {
        let bindings: [SQLValue] = [
            .text(record.id.uuidString),
            .text(record.changeID.uuidString),
            .text(record.action),
            .text(String(decoding: record.plan, as: UTF8.self)),
            .integer(Int64(record.progress)),
            record.result.map { .text($0) } ?? .null,
            .real(record.startedAt.timeIntervalSince1970),
            .real(record.updatedAt.timeIntervalSince1970),
        ]
        try database.execute(
            """
            INSERT INTO operations (id, change_id, action, plan, progress, result, started_at, updated_at)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(id) DO UPDATE SET
              change_id = excluded.change_id,
              action = excluded.action,
              plan = excluded.plan,
              progress = excluded.progress,
              result = excluded.result,
              started_at = excluded.started_at,
              updated_at = excluded.updated_at
            """,
            bindings
        )
    }

    public func operation(id: UUID) throws -> OperationRecord? {
        let rows = try database.query(
            "SELECT \(Self.operationColumns) FROM operations WHERE id = ?",
            [.text(id.uuidString)]
        )
        return try rows.first.map(decodeOperation)
    }

    public func operations(changeID: UUID) throws -> [OperationRecord] {
        let rows = try database.query(
            "SELECT \(Self.operationColumns) FROM operations WHERE change_id = ? ORDER BY started_at",
            [.text(changeID.uuidString)]
        )
        return try rows.map(decodeOperation)
    }

    public func unfinishedOperations() throws -> [OperationRecord] {
        let rows = try database.query(
            "SELECT \(Self.operationColumns) FROM operations WHERE result IS NULL ORDER BY started_at"
        )
        return try rows.map(decodeOperation)
    }

    // MARK: - Locks

    public func saveLock(_ record: LockRecord) throws {
        try database.execute(
            """
            INSERT INTO locks (rule_id, path, identity, original_flags, applied_mask, phase)
            VALUES (?, ?, ?, ?, ?, ?)
            ON CONFLICT(rule_id, path) DO UPDATE SET
              identity = excluded.identity,
              original_flags = excluded.original_flags,
              applied_mask = excluded.applied_mask,
              phase = excluded.phase
            """,
            [
                .text(record.ruleID.uuidString),
                .text(record.path),
                .text(record.identity),
                .integer(Int64(record.originalFlags)),
                .integer(Int64(record.appliedMask)),
                .text(record.phase),
            ]
        )
    }

    public func locks(ruleID: UUID) throws -> [LockRecord] {
        let rows = try database.query(
            "SELECT \(Self.lockColumns) FROM locks WHERE rule_id = ? ORDER BY path",
            [.text(ruleID.uuidString)]
        )
        return try rows.map(decodeLock)
    }

    public func deleteLocks(ruleID: UUID) throws {
        try database.execute("DELETE FROM locks WHERE rule_id = ?", [.text(ruleID.uuidString)])
    }

    // MARK: - Events

    @discardableResult
    public func appendEvent(_ record: EventRecord) throws -> EventRecord {
        try database.execute(
            "INSERT INTO events (time, rule_id, unit, kind, result, detail) VALUES (?, ?, ?, ?, ?, ?)",
            [
                .real(record.time.timeIntervalSince1970),
                record.ruleID.map { .text($0.uuidString) } ?? .null,
                record.unit.map { .text($0) } ?? .null,
                .text(record.kind),
                .text(record.result),
                record.detail.map { .text($0) } ?? .null,
            ]
        )
        return EventRecord(
            id: database.lastInsertRowID,
            time: record.time,
            ruleID: record.ruleID,
            unit: record.unit,
            kind: record.kind,
            result: record.result,
            detail: record.detail
        )
    }

    public func events(ruleID: UUID?, limit: Int) throws -> [EventRecord] {
        var sql = "SELECT \(Self.eventColumns) FROM events"
        var bindings: [SQLValue] = []
        if let ruleID {
            sql += " WHERE rule_id = ?"
            bindings.append(.text(ruleID.uuidString))
        }
        sql += " ORDER BY time DESC, id DESC LIMIT ?"
        bindings.append(.integer(Int64(limit)))
        let rows = try database.query(sql, bindings)
        return try rows.map(decodeEvent)
    }

    // MARK: - Row decoding

    private static let ruleColumns = "id, path, kind, policy, created_at, root_identity, health, reasons, last_reconciled_at"
    private static let unitColumns = "rule_id, relative_path, baseline_digest, generation"
    private static let changeColumns = "id, rule_id, unit, before_digest, after_digest, generation, first_seen, deadline, state, reason"
    private static let operationColumns = "id, change_id, action, plan, progress, result, started_at, updated_at"
    private static let lockColumns = "rule_id, path, identity, original_flags, applied_mask, phase"
    private static let eventColumns = "id, time, rule_id, unit, kind, result, detail"

    private func decodeRule(_ row: [SQLValue]) throws -> RuleRecord {
        guard row.count == 9 else {
            throw GateFSError.storageFailure("corrupt rule row")
        }
        let id = try uuid(row[0])
        guard let path = row[1].stringValue,
              let kindText = row[2].stringValue,
              let kind = TargetKind(rawValue: kindText),
              let policyText = row[3].stringValue,
              let createdAt = row[4].doubleValue,
              let rootIdentity = row[5].stringValue,
              let healthText = row[6].stringValue,
              let health = RuleHealth(rawValue: healthText),
              let reasonsText = row[7].stringValue
        else {
            throw GateFSError.storageFailure("corrupt rule row")
        }
        let policy = try decodeJSON(Policy.self, from: policyText)
        let reasons = try decodeJSON([String].self, from: reasonsText)
        let rule = Rule(
            id: id,
            path: path,
            kind: kind,
            policy: policy,
            createdAt: Date(timeIntervalSince1970: createdAt)
        )
        return RuleRecord(
            rule: rule,
            rootIdentity: rootIdentity,
            health: health,
            reasons: reasons,
            lastReconcileAt: row[8].doubleValue.map { Date(timeIntervalSince1970: $0) }
        )
    }

    private func decodeUnit(_ row: [SQLValue]) throws -> UnitRecord {
        guard row.count == 4 else {
            throw GateFSError.storageFailure("corrupt unit row")
        }
        let ruleID = try uuid(row[0])
        guard let relativePath = row[1].stringValue,
              let baselineDigest = row[2].stringValue,
              let generation = row[3].int64Value,
              generation >= 0
        else {
            throw GateFSError.storageFailure("corrupt unit row")
        }
        return UnitRecord(
            ruleID: ruleID,
            relativePath: relativePath,
            baselineDigest: baselineDigest,
            generation: UInt64(generation)
        )
    }

    private func decodeChange(_ row: [SQLValue]) throws -> ChangeRecord {
        guard row.count == 10 else {
            throw GateFSError.storageFailure("corrupt change row")
        }
        let id = try uuid(row[0])
        let ruleID = try uuid(row[1])
        guard let unit = row[2].stringValue,
              let beforeDigest = row[3].stringValue,
              let afterDigest = row[4].stringValue,
              let generation = row[5].int64Value,
              generation >= 0,
              let firstSeen = row[6].doubleValue,
              let stateText = row[8].stringValue,
              let state = ChangeState(rawValue: stateText)
        else {
            throw GateFSError.storageFailure("corrupt change row")
        }
        return ChangeRecord(
            id: id,
            ruleID: ruleID,
            unit: unit,
            beforeDigest: beforeDigest,
            afterDigest: afterDigest,
            generation: UInt64(generation),
            firstSeen: Date(timeIntervalSince1970: firstSeen),
            deadline: row[7].doubleValue.map { Date(timeIntervalSince1970: $0) },
            state: state,
            reason: optionalString(row[9])
        )
    }

    private func decodeOperation(_ row: [SQLValue]) throws -> OperationRecord {
        guard row.count == 8 else {
            throw GateFSError.storageFailure("corrupt operation row")
        }
        let id = try uuid(row[0])
        let changeID = try uuid(row[1])
        guard let action = row[2].stringValue,
              let planText = row[3].stringValue,
              let progress = row[4].int64Value,
              let startedAt = row[6].doubleValue,
              let updatedAt = row[7].doubleValue
        else {
            throw GateFSError.storageFailure("corrupt operation row")
        }
        return OperationRecord(
            id: id,
            changeID: changeID,
            action: action,
            plan: Data(planText.utf8),
            progress: Int(progress),
            result: optionalString(row[5]),
            startedAt: Date(timeIntervalSince1970: startedAt),
            updatedAt: Date(timeIntervalSince1970: updatedAt)
        )
    }

    private func decodeLock(_ row: [SQLValue]) throws -> LockRecord {
        guard row.count == 6 else {
            throw GateFSError.storageFailure("corrupt lock row")
        }
        let ruleID = try uuid(row[0])
        guard let path = row[1].stringValue,
              let identity = row[2].stringValue,
              let phase = row[5].stringValue
        else {
            throw GateFSError.storageFailure("corrupt lock row")
        }
        return LockRecord(
            ruleID: ruleID,
            path: path,
            identity: identity,
            originalFlags: try uint32(row[3]),
            appliedMask: try uint32(row[4]),
            phase: phase
        )
    }

    private func decodeEvent(_ row: [SQLValue]) throws -> EventRecord {
        guard row.count == 7 else {
            throw GateFSError.storageFailure("corrupt event row")
        }
        guard let id = row[0].int64Value,
              let time = row[1].doubleValue,
              let kind = row[4].stringValue,
              let result = row[5].stringValue
        else {
            throw GateFSError.storageFailure("corrupt event row")
        }
        return EventRecord(
            id: id,
            time: Date(timeIntervalSince1970: time),
            ruleID: try optionalUUID(row[2]),
            unit: optionalString(row[3]),
            kind: kind,
            result: result,
            detail: optionalString(row[6])
        )
    }

    // MARK: - Value helpers

    private func uuid(_ value: SQLValue) throws -> UUID {
        guard let text = value.stringValue, let id = UUID(uuidString: text) else {
            throw GateFSError.storageFailure("corrupt UUID in stored row")
        }
        return id
    }

    private func optionalUUID(_ value: SQLValue) throws -> UUID? {
        switch value {
        case .null:
            return nil
        case .text(let text):
            guard let id = UUID(uuidString: text) else {
                throw GateFSError.storageFailure("corrupt UUID in stored row")
            }
            return id
        default:
            throw GateFSError.storageFailure("corrupt UUID in stored row")
        }
    }

    private func optionalString(_ value: SQLValue) -> String? {
        if case .text(let text) = value {
            return text
        }
        return nil
    }

    private func uint32(_ value: SQLValue) throws -> UInt32 {
        guard let raw = value.int64Value, raw >= 0, raw <= Int64(UInt32.max) else {
            throw GateFSError.storageFailure("corrupt unsigned flag value")
        }
        return UInt32(raw)
    }

    private func encodeJSON<T: Encodable>(_ value: T) throws -> String {
        do {
            let data = try JSONCodec.encoder.encode(value)
            return String(decoding: data, as: UTF8.self)
        } catch {
            throw GateFSError.storageFailure("encode JSON failed: \(error.localizedDescription)")
        }
    }

    private func decodeJSON<T: Decodable>(_ type: T.Type, from text: String) throws -> T {
        do {
            return try JSONCodec.decoder.decode(type, from: Data(text.utf8))
        } catch {
            throw GateFSError.storageFailure("decode stored JSON failed: \(error.localizedDescription)")
        }
    }

    private func isActiveChangeConstraint() -> Bool {
        guard database.lastFailureIsConstraint else { return false }
        let message = database.lastErrorMessage
        return message.contains("changes_active")
            || (message.contains("changes.rule_id") && message.contains("changes.unit"))
    }

    // MARK: - Filesystem

    private static func ensureDirectory(_ url: URL) throws {
        let fileManager = FileManager.default
        var isDirectory: ObjCBool = false
        if fileManager.fileExists(atPath: url.path, isDirectory: &isDirectory) {
            guard isDirectory.boolValue else {
                throw GateFSError.storageFailure("not a directory: \(url.path)")
            }
        } else {
            do {
                try fileManager.createDirectory(
                    at: url,
                    withIntermediateDirectories: true,
                    attributes: [.posixPermissions: 0o700]
                )
            } catch {
                throw GateFSError.storageFailure("create directory failed: \(error.localizedDescription)")
            }
        }
        if chmod(url.path, 0o700) != 0 {
            let code = errno
            throw GateFSError.storageFailure("chmod directory failed: \(errorDescription(code))")
        }
    }

    private static func secureDatabaseFiles(at databaseURL: URL) throws {
        try setPermissions(databaseURL, mode: 0o600)
        for suffix in ["-wal", "-shm"] {
            let sidecar = URL(fileURLWithPath: databaseURL.path + suffix)
            if FileManager.default.fileExists(atPath: sidecar.path) {
                try setPermissions(sidecar, mode: 0o600)
            }
        }
    }

    private static func setPermissions(_ url: URL, mode: mode_t) throws {
        if chmod(url.path, mode) != 0 {
            let code = errno
            throw GateFSError.storageFailure("chmod failed: \(errorDescription(code))")
        }
    }

    private static func errorDescription(_ code: Int32) -> String {
        if let message = strerror(code) {
            return String(cString: message)
        }
        return "errno \(code)"
    }
}
