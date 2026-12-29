import Foundation
import GateFSContracts

/// Versioned schema creation for the GateFS state database.
enum Schema {
    static let currentVersion = 1

    /// Creates all tables/indexes and sets user_version. Idempotent: if user_version == currentVersion does nothing.
    static func migrate(_ db: SQLiteDatabase) throws {
        if db.userVersion == currentVersion {
            return
        }
        try db.withTransaction {
            for statement in statements {
                try db.execute(statement)
            }
            db.userVersion = currentVersion
        }
    }

    private static let statements: [String] = [
        """
        CREATE TABLE IF NOT EXISTS rules(
          id TEXT PRIMARY KEY,
          path TEXT NOT NULL UNIQUE,
          kind TEXT NOT NULL,
          policy TEXT NOT NULL,
          created_at REAL NOT NULL,
          root_identity TEXT NOT NULL,
          health TEXT NOT NULL,
          reasons TEXT NOT NULL,
          last_reconciled_at REAL)
        """,
        """
        CREATE TABLE IF NOT EXISTS units(
          rule_id TEXT NOT NULL REFERENCES rules(id) ON DELETE CASCADE,
          relative_path TEXT NOT NULL,
          baseline_digest TEXT NOT NULL,
          generation INTEGER NOT NULL DEFAULT 0,
          PRIMARY KEY(rule_id, relative_path))
        """,
        """
        CREATE TABLE IF NOT EXISTS manifests(
          digest TEXT PRIMARY KEY,
          entries TEXT NOT NULL)
        """,
        """
        CREATE TABLE IF NOT EXISTS changes(
          id TEXT PRIMARY KEY,
          rule_id TEXT NOT NULL REFERENCES rules(id) ON DELETE CASCADE,
          unit TEXT NOT NULL,
          before_digest TEXT NOT NULL,
          after_digest TEXT NOT NULL,
          generation INTEGER NOT NULL,
          first_seen REAL NOT NULL,
          deadline REAL,
          state TEXT NOT NULL,
          reason TEXT)
        """,
        """
        CREATE TABLE IF NOT EXISTS operations(
          id TEXT PRIMARY KEY,
          change_id TEXT NOT NULL REFERENCES changes(id) ON DELETE CASCADE,
          action TEXT NOT NULL,
          plan TEXT NOT NULL,
          progress INTEGER NOT NULL DEFAULT 0,
          result TEXT,
          started_at REAL NOT NULL,
          updated_at REAL NOT NULL)
        """,
        """
        CREATE TABLE IF NOT EXISTS locks(
          rule_id TEXT NOT NULL REFERENCES rules(id) ON DELETE CASCADE,
          path TEXT NOT NULL,
          identity TEXT NOT NULL,
          original_flags INTEGER NOT NULL,
          applied_mask INTEGER NOT NULL,
          phase TEXT NOT NULL,
          PRIMARY KEY(rule_id, path))
        """,
        """
        CREATE TABLE IF NOT EXISTS events(
          id INTEGER PRIMARY KEY AUTOINCREMENT,
          time REAL NOT NULL,
          rule_id TEXT,
          unit TEXT,
          kind TEXT NOT NULL,
          result TEXT NOT NULL,
          detail TEXT)
        """,
        "CREATE UNIQUE INDEX IF NOT EXISTS changes_active ON changes(rule_id, unit) WHERE state IN ('pending','checking','applying','conflict')",
        "CREATE INDEX IF NOT EXISTS changes_rule ON changes(rule_id)",
        "CREATE INDEX IF NOT EXISTS changes_state ON changes(state)",
        "CREATE INDEX IF NOT EXISTS operations_change ON operations(change_id)",
        "CREATE INDEX IF NOT EXISTS events_time ON events(time)",
    ]
}
