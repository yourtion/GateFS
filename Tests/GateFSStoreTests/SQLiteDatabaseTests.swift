import Foundation
import Testing
import GateFSContracts
import GateFSStore

private struct TestFailure: Error {}

@Test func createOpenReopen() throws {
    let dir = try TempStateDir()
    defer { dir.remove() }
    let path = dir.url.appending(path: "test.sqlite").path
    do {
        let db = try SQLiteDatabase(path: path)
        #expect(db.userVersion == 0)
        db.userVersion = 3
    }
    #expect(FileManager.default.fileExists(atPath: path))

    let reopened = try SQLiteDatabase(path: path)
    #expect(reopened.userVersion == 3)
}

@Test func executeAndQueryRoundTripAllValueTypes() throws {
    let dir = try TempStateDir()
    defer { dir.remove() }
    let db = try SQLiteDatabase(path: dir.url.appending(path: "db.sqlite").path)
    try db.execute("CREATE TABLE t(a, b, c, d, e)")
    try db.execute(
        "INSERT INTO t VALUES (?, ?, ?, ?, ?)",
        [.null, .integer(42), .real(1.5), .text("hi"), .blob(Data([1, 2]))]
    )
    try db.execute(
        "INSERT INTO t VALUES (?, ?, ?, ?, ?)",
        [.null, .integer(-7), .real(2.25), .text(""), .blob(Data())]
    )

    let rows = try db.query("SELECT a, b, c, d, e FROM t ORDER BY rowid")
    #expect(rows.count == 2)
    #expect(rows[0] == [.null, .integer(42), .real(1.5), .text("hi"), .blob(Data([1, 2]))])
    #expect(rows[1] == [.null, .integer(-7), .real(2.25), .text(""), .blob(Data())])
}

@Test func transactionCommits() throws {
    let dir = try TempStateDir()
    defer { dir.remove() }
    let db = try SQLiteDatabase(path: dir.url.appending(path: "db.sqlite").path)
    try db.execute("CREATE TABLE t(x INTEGER)")
    try db.withTransaction {
        try db.execute("INSERT INTO t VALUES (?)", [.integer(1)])
    }
    let rows = try db.query("SELECT x FROM t")
    #expect(rows == [[.integer(1)]])
}

@Test func transactionRollsBackOnThrow() throws {
    let dir = try TempStateDir()
    defer { dir.remove() }
    let db = try SQLiteDatabase(path: dir.url.appending(path: "db.sqlite").path)
    try db.execute("CREATE TABLE t(x INTEGER)")

    do {
        try db.withTransaction {
            try db.execute("INSERT INTO t VALUES (?)", [.integer(1)])
            throw TestFailure()
        }
        Issue.record("expected transaction to rethrow")
    } catch is TestFailure {
    }

    let rows = try db.query("SELECT x FROM t")
    #expect(rows.isEmpty)
}

@Test func nestedTransaction_innerFailureKeepsOuter() throws {
    let dir = try TempStateDir()
    defer { dir.remove() }
    let db = try SQLiteDatabase(path: dir.url.appending(path: "db.sqlite").path)
    try db.execute("CREATE TABLE t(x TEXT)")

    try db.withTransaction {
        try db.execute("INSERT INTO t VALUES (?)", [.text("A")])
        var innerThrew = false
        do {
            try db.withTransaction {
                try db.execute("INSERT INTO t VALUES (?)", [.text("B")])
                throw TestFailure()
            }
        } catch is TestFailure {
            innerThrew = true
        }
        #expect(innerThrew)
        try db.execute("INSERT INTO t VALUES (?)", [.text("C")])
    }

    let rows = try db.query("SELECT x FROM t ORDER BY x")
    #expect(rows == [[.text("A")], [.text("C")]])
}

@Test func statementErrorThrowsStorageFailure() throws {
    let dir = try TempStateDir()
    defer { dir.remove() }
    let db = try SQLiteDatabase(path: dir.url.appending(path: "db.sqlite").path)

    var caughtStorageFailure = false
    do {
        try db.execute("SELEC broken")
    } catch let error as GateFSError {
        if case .storageFailure = error {
            caughtStorageFailure = true
        }
    } catch {
    }
    #expect(caughtStorageFailure)

    var queryStorageFailure = false
    do {
        _ = try db.query("SELECT * FROM missing_table")
    } catch let error as GateFSError {
        if case .storageFailure = error {
            queryStorageFailure = true
        }
    } catch {
    }
    #expect(queryStorageFailure)
}
