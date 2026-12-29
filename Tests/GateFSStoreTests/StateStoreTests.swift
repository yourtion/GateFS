import Foundation
import Testing
import GateFSContracts
import GateFSStore

private struct RollbackFailure: Error {}

private func permissions(of url: URL) throws -> Int {
    let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
    let number = try #require(attributes[.posixPermissions] as? NSNumber)
    return number.intValue & 0o777
}

private func makeRule(
    path: String,
    kind: TargetKind = .directory,
    policy: Policy = .manual,
    id: UUID = UUID(),
    createdAt: Date = Date(timeIntervalSince1970: 1_700_000_000)
) -> Rule {
    Rule(id: id, path: path, kind: kind, policy: policy, createdAt: createdAt)
}

private func expectInvalidArgument(_ message: String, _ body: () throws -> Void) -> Bool {
    do {
        try body()
        return false
    } catch GateFSError.invalidArgument(let actual) {
        return actual == message
    } catch {
        return false
    }
}

@Test func initCreatesSchemaAndPermissions() throws {
    let dir = try TempStateDir()
    defer { dir.remove() }
    let dbPath = dir.url.appending(path: "gatefs.sqlite")

    do {
        let store = try StateStore(directory: dir.url)
        #expect(FileManager.default.fileExists(atPath: dbPath.path))
        #expect(try permissions(of: dbPath) == 0o600)
        #expect(try permissions(of: dir.url) == 0o700)

        let rule = makeRule(path: "/permissions/target")
        try store.saveRule(RuleRecord(rule: rule, rootIdentity: "1:1", health: .running))

        for suffix in ["-wal", "-shm"] {
            let sidecar = URL(fileURLWithPath: dbPath.path + suffix)
            if FileManager.default.fileExists(atPath: sidecar.path) {
                #expect(try permissions(of: sidecar) == 0o600)
            }
        }
    }

    let reopened = try StateStore(directory: dir.url)
    #expect(FileManager.default.fileExists(atPath: reopened.databasePath.path))
    let raw = try SQLiteDatabase(path: dbPath.path)
    #expect(raw.userVersion == 1)
}

@Test func ruleCRUD() throws {
    let dir = try TempStateDir()
    defer { dir.remove() }
    let store = try StateStore(directory: dir.url)
    let rule = makeRule(path: "/managed/one", policy: .autoRevert(seconds: 30))
    let record = RuleRecord(
        rule: rule,
        rootIdentity: "123:456",
        health: .running,
        reasons: ["ok"],
        lastReconcileAt: Date(timeIntervalSince1970: 1_700_000_060)
    )

    try store.saveRule(record)
    #expect(try store.rule(id: rule.id) == record)
    #expect(try store.rules() == [record])
    #expect(try store.rule(atPath: "/managed/one") == record)

    try store.deleteRule(id: rule.id)
    #expect(try store.rule(id: rule.id) == nil)
    #expect(try store.rule(atPath: "/managed/one") == nil)
    #expect(try store.rules().isEmpty)
}

@Test func saveRule_duplicatePathThrowsInvalidArgument() throws {
    let dir = try TempStateDir()
    defer { dir.remove() }
    let store = try StateStore(directory: dir.url)
    let first = makeRule(path: "/managed/duplicate")
    try store.saveRule(RuleRecord(rule: first, rootIdentity: "1:1", health: .initializing))

    let second = makeRule(path: "/managed/duplicate")
    let matched = expectInvalidArgument("path already managed: /managed/duplicate") {
        try store.saveRule(RuleRecord(rule: second, rootIdentity: "1:2", health: .initializing))
    }
    #expect(matched)
}

@Test func unitUpsertAndList() throws {
    let dir = try TempStateDir()
    defer { dir.remove() }
    let store = try StateStore(directory: dir.url)
    let rule = makeRule(path: "/managed/units")
    try store.saveRule(RuleRecord(rule: rule, rootIdentity: "1:1", health: .running))

    let unitB = UnitRecord(ruleID: rule.id, relativePath: "b", baselineDigest: "bbb", generation: 1)
    var unitA = UnitRecord(ruleID: rule.id, relativePath: "a", baselineDigest: "aaa", generation: 0)
    try store.saveUnit(unitB)
    try store.saveUnit(unitA)

    unitA.baselineDigest = "aaa2"
    unitA.generation = 2
    try store.saveUnit(unitA)

    #expect(try store.units(ruleID: rule.id) == [unitA, unitB])
    try store.deleteUnits(ruleID: rule.id)
    #expect(try store.units(ruleID: rule.id).isEmpty)
}

@Test func manifestRoundTrip() throws {
    let dir = try TempStateDir()
    defer { dir.remove() }
    let store = try StateStore(directory: dir.url)
    let manifest = Manifest(entries: [
        ManifestEntry(relativePath: "bin", kind: .directory),
        ManifestEntry(relativePath: "bin/run", kind: .file, executable: true, size: 3, digest: "abc"),
    ])

    try store.saveManifest(manifest)
    try store.saveManifest(manifest)
    #expect(try store.manifest(digest: manifest.digest) == manifest)
    #expect(try store.manifest(digest: "missing") == nil)
}

@Test func manifestRoundTripKeepsMode() throws {
    let dir = try TempStateDir()
    defer { dir.remove() }
    let store = try StateStore(directory: dir.url)
    let plain = ManifestEntry(relativePath: "cfg", kind: .file, executable: false, size: 1, digest: "abc")
    let restricted = ManifestEntry(relativePath: "cfg", kind: .file, executable: false, size: 1, digest: "abc", mode: 0o600)
    let manifest = Manifest(entries: [restricted])
    #expect(manifest.digest == Manifest(entries: [plain]).digest)

    try store.saveManifest(manifest)
    #expect(try store.manifest(digest: manifest.digest)?.entry(at: "cfg")?.mode == 0o600)
}

@Test func saveManifestWithContents() throws {
    let dir = try TempStateDir()
    defer { dir.remove() }
    let store = try StateStore(directory: dir.url)
    let bytes = Data("hello".utf8)
    let digest = "2cf24dba5fb0a30e26e83b2ac5b9e29e1b161e5c1fa7425e73043362938b9824"
    let manifest = Manifest(entries: [
        ManifestEntry(relativePath: "hello.txt", kind: .file, executable: false, size: bytes.count, digest: digest),
    ])

    try store.saveManifest(manifest, contents: ["hello.txt": bytes])
    #expect(try store.content.get(digest) == bytes)
    #expect(try store.manifest(digest: manifest.digest) == manifest)
}

@Test func changeCRUDAndActiveUniqueness() throws {
    let dir = try TempStateDir()
    defer { dir.remove() }
    let store = try StateStore(directory: dir.url)
    let rule = makeRule(path: "/managed/changes")
    try store.saveRule(RuleRecord(rule: rule, rootIdentity: "1:1", health: .running))

    var changeA = ChangeRecord(
        ruleID: rule.id,
        unit: "skill-a",
        beforeDigest: "before",
        afterDigest: "after-1",
        generation: 1,
        firstSeen: Date(timeIntervalSince1970: 100),
        deadline: Date(timeIntervalSince1970: 130),
        state: .pending,
        reason: "waiting"
    )
    try store.saveChange(changeA)
    #expect(try store.change(id: changeA.id) == changeA)
    #expect(try store.activeChange(ruleID: rule.id, unit: "skill-a") == changeA)

    let changeB = ChangeRecord(
        ruleID: rule.id,
        unit: "skill-a",
        beforeDigest: "before",
        afterDigest: "after-2",
        generation: 2,
        firstSeen: Date(timeIntervalSince1970: 200),
        state: .pending
    )
    let matched = expectInvalidArgument("unit already has an active change: skill-a") {
        try store.saveChange(changeB)
    }
    #expect(matched)

    changeA.state = .reverted
    try store.saveChange(changeA)
    try store.saveChange(changeB)

    #expect(try store.activeChange(ruleID: rule.id, unit: "skill-a") == changeB)
    #expect(try store.changes(ruleID: rule.id, states: [.reverted]) == [changeA])
    #expect(try store.changes(ruleID: rule.id, states: nil) == [changeA, changeB])
    #expect(try store.changes(ruleID: nil, states: [.pending]) == [changeB])
    #expect(try store.changes(ruleID: nil, states: []) == [])

    try store.deleteChange(id: changeB.id)
    #expect(try store.change(id: changeB.id) == nil)
}

@Test func changeRevisionDerived() throws {
    let change = ChangeRecord(
        ruleID: UUID(),
        unit: "",
        beforeDigest: "before",
        afterDigest: "candidate",
        generation: 7,
        firstSeen: Date(timeIntervalSince1970: 10),
        state: .pending
    )
    #expect(change.revision == Revision(changeID: change.id, generation: 7, manifestDigest: "candidate"))
}

@Test func operationUnfinished() throws {
    let dir = try TempStateDir()
    defer { dir.remove() }
    let store = try StateStore(directory: dir.url)
    let rule = makeRule(path: "/managed/operations")
    try store.saveRule(RuleRecord(rule: rule, rootIdentity: "1:1", health: .running))
    let change = ChangeRecord(
        ruleID: rule.id,
        unit: "",
        beforeDigest: "before",
        afterDigest: "after",
        generation: 1,
        firstSeen: Date(timeIntervalSince1970: 10),
        state: .applying
    )
    try store.saveChange(change)

    let unfinished = OperationRecord(
        changeID: change.id,
        action: "revert",
        plan: Data("{\"step\":1}".utf8),
        progress: 1,
        result: nil,
        startedAt: Date(timeIntervalSince1970: 100),
        updatedAt: Date(timeIntervalSince1970: 101)
    )
    let finished = OperationRecord(
        changeID: change.id,
        action: "revert",
        plan: Data("{\"step\":2}".utf8),
        progress: 2,
        result: "applied",
        startedAt: Date(timeIntervalSince1970: 200),
        updatedAt: Date(timeIntervalSince1970: 201)
    )
    try store.saveOperation(unfinished)
    try store.saveOperation(finished)

    #expect(try store.operation(id: unfinished.id) == unfinished)
    #expect(try store.operations(changeID: change.id) == [unfinished, finished])
    #expect(try store.unfinishedOperations() == [unfinished])
}

@Test func locksAndEvents() throws {
    let dir = try TempStateDir()
    defer { dir.remove() }
    let store = try StateStore(directory: dir.url)
    let rule = makeRule(path: "/managed/locks")
    try store.saveRule(RuleRecord(rule: rule, rootIdentity: "1:1", health: .running))

    var lock = LockRecord(
        ruleID: rule.id,
        path: "sub/file",
        identity: "1:2",
        originalFlags: 0,
        appliedMask: 0,
        phase: "planned"
    )
    try store.saveLock(lock)
    lock.originalFlags = 0x1
    lock.appliedMask = 0x2
    lock.phase = "applied"
    try store.saveLock(lock)
    #expect(try store.locks(ruleID: rule.id) == [lock])

    let first = try store.appendEvent(EventRecord(
        time: Date(timeIntervalSince1970: 1000),
        ruleID: rule.id,
        unit: "u",
        kind: "change-opened",
        result: "ok"
    ))
    #expect(first.id > 0)
    let second = try store.appendEvent(EventRecord(
        time: Date(timeIntervalSince1970: 1001),
        ruleID: rule.id,
        unit: "u",
        kind: "reverted",
        result: "ok",
        detail: "done"
    ))
    #expect(second.id > first.id)

    #expect(try store.events(ruleID: nil, limit: 1) == [second])
    #expect(try store.events(ruleID: rule.id, limit: 10) == [second, first])
}

@Test func deleteRuleCascades() throws {
    let dir = try TempStateDir()
    defer { dir.remove() }
    let store = try StateStore(directory: dir.url)
    let rule = makeRule(path: "/managed/cascade")
    let ruleID = rule.id
    try store.saveRule(RuleRecord(rule: rule, rootIdentity: "1:1", health: .running))
    try store.saveUnit(UnitRecord(ruleID: ruleID, relativePath: "", baselineDigest: "base", generation: 0))
    let change = ChangeRecord(
        ruleID: ruleID,
        unit: "",
        beforeDigest: "base",
        afterDigest: "candidate",
        generation: 1,
        firstSeen: Date(timeIntervalSince1970: 50),
        state: .pending
    )
    try store.saveChange(change)
    try store.saveOperation(OperationRecord(
        changeID: change.id,
        action: "revert",
        plan: Data("{}".utf8),
        progress: 0,
        result: nil,
        startedAt: Date(timeIntervalSince1970: 60),
        updatedAt: Date(timeIntervalSince1970: 60)
    ))
    try store.saveLock(LockRecord(
        ruleID: ruleID,
        path: "file",
        identity: "1:2",
        originalFlags: 0,
        appliedMask: 1,
        phase: "applied"
    ))

    try store.deleteRule(id: ruleID)
    #expect(try store.units(ruleID: ruleID).isEmpty)
    #expect(try store.changes(ruleID: nil, states: nil).isEmpty)
    #expect(try store.operations(changeID: change.id).isEmpty)
    #expect(try store.locks(ruleID: ruleID).isEmpty)
}

@Test func transactionWrapsMultipleWrites() throws {
    let dir = try TempStateDir()
    defer { dir.remove() }
    let store = try StateStore(directory: dir.url)
    let rule = makeRule(path: "/managed/transaction")
    let ruleID = rule.id

    do {
        try store.withTransaction {
            try store.saveRule(RuleRecord(rule: rule, rootIdentity: "1:1", health: .initializing))
            try store.saveUnit(UnitRecord(ruleID: ruleID, relativePath: "", baselineDigest: "base", generation: 0))
            throw RollbackFailure()
        }
        Issue.record("expected transaction to rethrow")
    } catch is RollbackFailure {
    }

    #expect(try store.rule(id: ruleID) == nil)
    #expect(try store.units(ruleID: ruleID).isEmpty)
}
