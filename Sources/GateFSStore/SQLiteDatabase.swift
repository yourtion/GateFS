import Foundation
import SQLite3
import GateFSContracts

/// One SQLite column value, used for both statement bindings and result rows.
public enum SQLValue: Sendable, Hashable {
    case null
    case integer(Int64)
    case real(Double)
    case text(String)
    case blob(Data)
}

/// A thin synchronous wrapper over one SQLite connection. Not Sendable on purpose: the owning actor serializes every call.
public final class SQLiteDatabase {
    /// Extended result codes are not exported as Swift constants by the system SQLite module.
    private static let constraintPrimaryKey: Int32 = SQLITE_CONSTRAINT | (6 << 8)
    private static let constraintTrigger: Int32 = SQLITE_CONSTRAINT | (7 << 8)
    private static let constraintUnique: Int32 = SQLITE_CONSTRAINT | (8 << 8)

    private struct RawFailure: Error {
        let code: Int32
        let message: String

        var error: GateFSError {
            if (code & 0xFF) == SQLITE_FULL {
                return .storageFailure("disk full")
            }
            return .storageFailure(message)
        }
    }

    private let db: OpaquePointer
    private var transactionDepth = 0

    /// Extended result code of the most recent failed statement, for constraint classification by callers.
    private(set) var lastErrorExtendedCode: Int32 = 0
    /// Error message of the most recent failed statement.
    private(set) var lastErrorMessage: String = ""

    /// True when the most recent statement failed on a unique, primary-key, or trigger constraint.
    var lastFailureIsConstraint: Bool {
        lastErrorExtendedCode == Self.constraintUnique
            || lastErrorExtendedCode == Self.constraintPrimaryKey
            || lastErrorExtendedCode == Self.constraintTrigger
    }

    /// Row id produced by the most recent successful INSERT on this connection.
    var lastInsertRowID: Int64 {
        sqlite3_last_insert_rowid(db)
    }

    /// Opens (creating if needed) the database at `path` with WAL journaling and foreign keys on.
    public init(path: String) throws {
        var handle: OpaquePointer?
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX
        let rc = sqlite3_open_v2(path, &handle, flags, nil)
        guard rc == SQLITE_OK, let opened = handle else {
            let message = handle.map { String(cString: sqlite3_errmsg($0)) } ?? String(cString: sqlite3_errstr(rc))
            if let handle {
                sqlite3_close(handle)
            }
            throw GateFSError.storageFailure("open failed: \(message)")
        }
        do {
            sqlite3_extended_result_codes(opened, 1)
            // Assignment pragmas such as journal_mode return a result row, so run them through the query path.
            _ = try Self.queryRaw(opened, "PRAGMA journal_mode=WAL", [])
            _ = try Self.queryRaw(opened, "PRAGMA synchronous=FULL", [])
            _ = try Self.queryRaw(opened, "PRAGMA foreign_keys=ON", [])
            _ = try Self.queryRaw(opened, "PRAGMA busy_timeout=5000", [])
        } catch {
            sqlite3_close_v2(opened)
            throw error
        }
        self.db = opened
        self.transactionDepth = 0
    }

    deinit {
        sqlite3_close_v2(db)
    }

    /// Executes a statement that must finish without producing rows.
    public func execute(_ sql: String, _ bindings: [SQLValue] = []) throws {
        do {
            try Self.executeRaw(db, sql, bindings)
            lastErrorExtendedCode = 0
            lastErrorMessage = ""
        } catch let failure as RawFailure {
            record(failure)
            throw failure.error
        }
    }

    /// Runs a query and returns every row as columns in select order.
    public func query(_ sql: String, _ bindings: [SQLValue] = []) throws -> [[SQLValue]] {
        do {
            let rows = try Self.queryRaw(db, sql, bindings)
            lastErrorExtendedCode = 0
            lastErrorMessage = ""
            return rows
        } catch let failure as RawFailure {
            record(failure)
            throw failure.error
        }
    }

    /// `PRAGMA user_version`.
    public var userVersion: Int {
        get {
            guard let rows = try? query("PRAGMA user_version"),
                  let value = rows.first?.first?.int64Value
            else {
                return 0
            }
            return Int(value)
        }
        set {
            _ = try? query("PRAGMA user_version = \(newValue)")
        }
    }

    /// Runs `body` inside BEGIN IMMEDIATE … COMMIT. On throw → ROLLBACK and rethrow.
    /// Nested calls use SAVEPOINT `sp<N>` / RELEASE / ROLLBACK TO so inner failures do not tear the outer transaction.
    public func withTransaction<T>(_ body: () throws -> T) throws -> T {
        let depth = transactionDepth
        let savepoint = "sp\(depth)"
        if depth == 0 {
            try execute("BEGIN IMMEDIATE")
        } else {
            try execute("SAVEPOINT \(savepoint)")
        }
        transactionDepth = depth + 1

        let result: T
        do {
            result = try body()
        } catch {
            rollBack(outer: depth == 0, savepoint: savepoint)
            transactionDepth = depth
            throw error
        }

        do {
            if depth == 0 {
                try execute("COMMIT")
            } else {
                try execute("RELEASE \(savepoint)")
            }
        } catch {
            rollBack(outer: depth == 0, savepoint: savepoint)
            transactionDepth = depth
            throw error
        }
        transactionDepth = depth
        return result
    }

    /// `PRAGMA wal_checkpoint(TRUNCATE)`.
    public func checkpoint() throws {
        _ = try query("PRAGMA wal_checkpoint(TRUNCATE)")
    }

    private func rollBack(outer: Bool, savepoint: String) {
        if outer {
            try? execute("ROLLBACK")
        } else {
            try? execute("ROLLBACK TO \(savepoint)")
            try? execute("RELEASE \(savepoint)")
        }
    }

    private func record(_ failure: RawFailure) {
        lastErrorExtendedCode = failure.code
        lastErrorMessage = failure.message
    }

    private static func failure(db: OpaquePointer) -> RawFailure {
        RawFailure(code: sqlite3_extended_errcode(db), message: String(cString: sqlite3_errmsg(db)))
    }

    private static func prepare(_ db: OpaquePointer, _ sql: String) throws -> OpaquePointer {
        var statement: OpaquePointer?
        let rc = sqlite3_prepare_v2(db, sql, -1, &statement, nil)
        guard rc == SQLITE_OK else {
            let failure = failure(db: db)
            if let statement {
                sqlite3_finalize(statement)
            }
            throw failure
        }
        guard let statement else {
            throw RawFailure(code: SQLITE_ERROR, message: "empty statement")
        }
        return statement
    }

    private static func executeRaw(_ db: OpaquePointer, _ sql: String, _ bindings: [SQLValue] = []) throws {
        let statement = try prepare(db, sql)
        defer { sqlite3_finalize(statement) }
        try bind(statement, bindings, db: db)
        let rc = sqlite3_step(statement)
        guard rc == SQLITE_DONE else {
            throw failure(db: db)
        }
    }

    private static func queryRaw(_ db: OpaquePointer, _ sql: String, _ bindings: [SQLValue]) throws -> [[SQLValue]] {
        let statement = try prepare(db, sql)
        defer { sqlite3_finalize(statement) }
        try bind(statement, bindings, db: db)
        let columnCount = Int(sqlite3_column_count(statement))
        var rows: [[SQLValue]] = []
        while true {
            let rc = sqlite3_step(statement)
            if rc == SQLITE_ROW {
                var row: [SQLValue] = []
                row.reserveCapacity(columnCount)
                for index in 0..<columnCount {
                    row.append(columnValue(statement, Int32(index)))
                }
                rows.append(row)
            } else if rc == SQLITE_DONE {
                break
            } else {
                throw failure(db: db)
            }
        }
        return rows
    }

    private static func bind(_ statement: OpaquePointer, _ bindings: [SQLValue], db: OpaquePointer) throws {
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        for (offset, value) in bindings.enumerated() {
            let index = Int32(offset + 1)
            let rc: Int32
            switch value {
            case .null:
                rc = sqlite3_bind_null(statement, index)
            case .integer(let number):
                rc = sqlite3_bind_int64(statement, index, number)
            case .real(let number):
                rc = sqlite3_bind_double(statement, index, number)
            case .text(let string):
                rc = string.withCString { sqlite3_bind_text(statement, index, $0, -1, transient) }
            case .blob(let data):
                if data.isEmpty {
                    rc = sqlite3_bind_zeroblob(statement, index, 0)
                } else {
                    rc = data.withUnsafeBytes { buffer in
                        sqlite3_bind_blob(statement, index, buffer.baseAddress, Int32(data.count), transient)
                    }
                }
            }
            guard rc == SQLITE_OK else {
                throw failure(db: db)
            }
        }
    }

    private static func columnValue(_ statement: OpaquePointer, _ index: Int32) -> SQLValue {
        switch sqlite3_column_type(statement, index) {
        case SQLITE_INTEGER:
            return .integer(sqlite3_column_int64(statement, index))
        case SQLITE_FLOAT:
            return .real(sqlite3_column_double(statement, index))
        case SQLITE_TEXT:
            guard let pointer = sqlite3_column_text(statement, index) else {
                return .text("")
            }
            let count = Int(sqlite3_column_bytes(statement, index))
            return .text(String(decoding: Data(bytes: pointer, count: count), as: UTF8.self))
        case SQLITE_BLOB:
            let count = Int(sqlite3_column_bytes(statement, index))
            guard count > 0, let pointer = sqlite3_column_blob(statement, index) else {
                return .blob(Data())
            }
            return .blob(Data(bytes: pointer, count: count))
        default:
            return .null
        }
    }
}

extension SQLValue {
    var int64Value: Int64? {
        if case .integer(let value) = self { return value }
        return nil
    }

    var doubleValue: Double? {
        switch self {
        case .real(let value): return value
        case .integer(let value): return Double(value)
        default: return nil
        }
    }

    var stringValue: String? {
        if case .text(let value) = self { return value }
        return nil
    }
}
