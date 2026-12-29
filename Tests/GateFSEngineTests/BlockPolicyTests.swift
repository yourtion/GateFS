import Darwin
import Foundation
import Testing
import GateFSContracts
import GateFSLocal
import GateFSStore
@testable import GateFSEngine

private let immutableBit = UInt32(UF_IMMUTABLE)
private let nodumpBit = UInt32(UF_NODUMP)

private func flags(of path: String) throws -> UInt32 {
    try PathInspector.attributes(atPath: path).flags
}

private func writeFails(_ path: String) -> Bool {
    let fd = path.withCString { open($0, O_WRONLY) }
    if fd >= 0 {
        _ = close(fd)
        return false
    }
    return errno == EPERM
}

private func setFlags(_ path: String, _ flags: UInt32) throws {
    let result = path.withCString { Darwin.chflags($0, flags) }
    guard result == 0 else {
        throw GateFSError.ioFailure("chflags failed for \(path): \(String(cString: strerror(errno)))")
    }
}

/// Clears every flag below `path` so the scratch directory can always be removed.
private func clearAllFlags(_ path: String) {
    if let attributes = try? PathInspector.attributes(atPath: path),
       attributes.type == .directory,
       let names = try? PathInspector.childNames(atPath: path)
    {
        for name in names {
            let child = path.hasSuffix("/") ? path + name : path + "/" + name
            clearAllFlags(child)
        }
    }
    _ = path.withCString { Darwin.chflags($0, 0) }
}

private func cleanup(_ dir: TempDir) {
    clearAllFlags(dir.path)
    dir.remove()
}

@Test func register_block_directory_locksWholeTree() async throws {
    let dir = try TempDir()
    defer { cleanup(dir) }
    try dir.mkdir("cfg")
    try dir.mkdir("cfg/sub")
    try dir.write("cfg/a.txt", "A")
    try dir.write("cfg/sub/b.txt", "B")
    let state = dir.path("state")

    let engine = try await makeEngine(state: state)
    let status = try await engine.register(
        path: dir.path("cfg"),
        kind: .directory,
        policy: .block
    )
    #expect(status.health == .running)
    #expect(status.mode == "block")
    #expect(status.reasons == LockManager.knownLimitations)

    let store = try StateStore(directory: URL(fileURLWithPath: state))
    let locks = try store.locks(ruleID: status.ruleID)
    #expect(locks.count == 4)
    #expect(Set(locks.map(\.path)) == ["", "a.txt", "sub", "sub/b.txt"])
    #expect(locks.allSatisfy { $0.phase == "applied" })

    let units = try store.units(ruleID: status.ruleID)
    for unit in units {
        let manifest = try #require(try store.manifest(digest: unit.baselineDigest))
        for entry in manifest.entries where entry.kind == .file {
            #expect(!store.content.exists(entry.digest))
        }
    }
}

@Test func U3_block_file_leavesNeighboursWritable() async throws {
    let dir = try TempDir()
    defer { cleanup(dir) }
    try dir.mkdir("cfg")
    try dir.write("cfg/settings.json", "{\"a\":1}\n")
    try dir.write("cfg/other.json", "{}")
    let state = dir.path("state")

    let engine = try await makeEngine(state: state)
    let status = try await engine.register(
        path: dir.path("cfg/settings.json"),
        kind: .file,
        policy: .block
    )
    #expect(status.health == .running)
    let settings = dir.path("cfg/settings.json")
    let beforeIdentity = try PathInspector.attributes(atPath: settings).identity

    try dir.write("cfg/.settings.json.tmp", "{\"a\":2}\n")
    let temp = dir.path("cfg/.settings.json.tmp")
    let renameResult = temp.withCString { source in
        settings.withCString { destination in
            Darwin.rename(source, destination)
        }
    }
    let renameErrno = errno
    _ = temp.withCString { Darwin.unlink($0) }
    #expect(renameResult != 0)
    #expect(renameErrno == EPERM)
    #expect(try String(contentsOf: URL(fileURLWithPath: settings), encoding: .utf8) == "{\"a\":1}\n")
    #expect(try PathInspector.attributes(atPath: settings).identity == beforeIdentity)

    try dir.write("cfg/other.json", "{\"b\":2}\n")
    #expect(try String(contentsOf: URL(fileURLWithPath: dir.path("cfg/other.json")), encoding: .utf8) == "{\"b\":2}\n")
    try dir.write("cfg/new.json", "n")
    #expect(try String(contentsOf: URL(fileURLWithPath: dir.path("cfg/new.json")), encoding: .utf8) == "n")
}

@Test func register_block_partialFailure_degradesWithoutFallback() async throws {
    let dir = try TempDir()
    defer { cleanup(dir) }
    try dir.mkdir("cfg")
    try dir.mkdir("cfg/sub")
    try dir.write("cfg/a.txt", "A")
    try dir.write("cfg/sub/b.txt", "B")
    let state = dir.path("state")

    let engine = try await makeEngine(state: state)
    await engine.setLockManagerFailingPath(dir.path("cfg/sub/b.txt"))
    do {
        _ = try await engine.register(path: dir.path("cfg"), kind: .directory, policy: .block)
        Issue.record("expected ioFailure for injected lock failure")
    } catch let error as GateFSError {
        guard case .ioFailure(let message) = error else {
            Issue.record("expected ioFailure, got \(error)")
            return
        }
        #expect(message.contains("lock failed"))
    } catch {
        Issue.record("expected GateFSError, got \(error)")
    }

    let status = try await engine.status()
    let rule = try #require(status.rules.first)
    #expect(rule.health == .degraded)
    #expect(rule.mode == "block")
    #expect(rule.reasons.contains { $0.contains("lock failed") })
    #expect(try await engine.pending().isEmpty)
    #expect(!writeFails(dir.path("cfg/a.txt")))
    #expect(!writeFails(dir.path("cfg/sub/b.txt")))
    #expect(try flags(of: dir.path("cfg")) == 0)
}

@Test func reconcile_block_detectsDrift_doesNotRelock() async throws {
    let dir = try TempDir()
    defer { cleanup(dir) }
    try dir.mkdir("cfg")
    try dir.write("cfg/a.txt", "A")
    let state = dir.path("state")

    let engine = try await makeEngine(state: state)
    let status = try await engine.register(
        path: dir.path("cfg"),
        kind: .directory,
        policy: .block
    )
    try setFlags(dir.path("cfg/a.txt"), 0)
    #expect(!writeFails(dir.path("cfg/a.txt")))

    try await engine.reconcile(status.ruleID)
    let updated = try await engine.status()
    let rule = try #require(updated.rules.first { $0.ruleID == status.ruleID })
    #expect(rule.health == .degraded)
    #expect(rule.reasons.contains("lock lost at a.txt: flag-cleared"))
    #expect(!writeFails(dir.path("cfg/a.txt")))
}

@Test func remove_block_releasesOnlyOwnBits() async throws {
    let dir = try TempDir()
    defer { cleanup(dir) }
    try dir.mkdir("cfg")
    try dir.write("cfg/a.txt", "A")
    try dir.write("cfg/b.txt", "B")
    try setFlags(dir.path("cfg/a.txt"), nodumpBit)
    let state = dir.path("state")

    let engine = try await makeEngine(state: state)
    let status = try await engine.register(
        path: dir.path("cfg"),
        kind: .directory,
        policy: .block
    )
    let a = dir.path("cfg/a.txt")
    let b = dir.path("cfg/b.txt")
    #expect(try flags(of: a) == nodumpBit | immutableBit)

    let outcome = try await engine.remove(ruleID: status.ruleID)
    let releaseOutcome = try #require(outcome)
    #expect(releaseOutcome.released.count == 3)
    #expect(releaseOutcome.skipped.isEmpty)
    #expect(try flags(of: a) == nodumpBit)
    #expect(try flags(of: b) == 0)
    #expect(try flags(of: dir.path("cfg")) == 0)
    let remaining = try await engine.locks(ruleID: status.ruleID)
    #expect(remaining.isEmpty)
}

@Test func load_resumesPlannedLocks() async throws {
    let dir = try TempDir()
    defer { cleanup(dir) }
    try dir.mkdir("cfg")
    try dir.write("cfg/a.txt", "A")
    let state = dir.path("state")

    var ruleID: UUID?
    do {
        let engine = try await makeEngine(state: state)
        let status = try await engine.register(
            path: dir.path("cfg"),
            kind: .directory,
            policy: .block
        )
        ruleID = status.ruleID
    }
    let id = try #require(ruleID)

    let store = try StateStore(directory: URL(fileURLWithPath: state))
    for var record in try store.locks(ruleID: id) {
        record.phase = "planned"
        try store.saveLock(record)
    }

    let engine = try await makeEngine(state: state)
    let status = try await engine.status()
    let rule = try #require(status.rules.first { $0.ruleID == id })
    #expect(rule.health == .running)
    #expect(writeFails(dir.path("cfg/a.txt")))
}

@Test func load_rolledBackLocksDegrade() async throws {
    let dir = try TempDir()
    defer { cleanup(dir) }
    try dir.mkdir("cfg")
    try dir.write("cfg/a.txt", "A")
    let state = dir.path("state")

    var ruleID: UUID?
    do {
        let engine = try await makeEngine(state: state)
        let status = try await engine.register(
            path: dir.path("cfg"),
            kind: .directory,
            policy: .block
        )
        ruleID = status.ruleID
    }
    let id = try #require(ruleID)

    let store = try StateStore(directory: URL(fileURLWithPath: state))
    for var record in try store.locks(ruleID: id) {
        record.phase = "failed"
        try store.saveLock(record)
    }

    let engine = try await makeEngine(state: state)
    let status = try await engine.status()
    let rule = try #require(status.rules.first { $0.ruleID == id })
    #expect(rule.health == .degraded)
    #expect(rule.reasons.contains { $0.contains("rolled back") })
}

@Test func releaseAllLocks_thenRemove() async throws {
    let dir = try TempDir()
    defer { cleanup(dir) }
    try dir.mkdir("cfg")
    try dir.write("cfg/a.txt", "A")
    try dir.mkdir("cfg2")
    try dir.write("cfg2/b.txt", "B")
    let state = dir.path("state")

    let engine = try await makeEngine(state: state)
    _ = try await engine.register(path: dir.path("cfg"), kind: .directory, policy: .block)
    _ = try await engine.register(path: dir.path("cfg2"), kind: .directory, policy: .block)

    let outcomes = try await engine.releaseAllLocks()
    #expect(outcomes.count == 2)
    #expect(outcomes.values.allSatisfy { $0.released.count == 2 && $0.skipped.isEmpty })
    #expect(!writeFails(dir.path("cfg/a.txt")))
    #expect(!writeFails(dir.path("cfg2/b.txt")))

    let store = try StateStore(directory: URL(fileURLWithPath: state))
    let status = try await engine.status()
    #expect(status.rules.count == 2)
    for rule in status.rules {
        #expect(rule.health == .degraded)
        #expect(rule.reasons.contains { $0.contains("rolled back") })
        let records = try store.locks(ruleID: rule.ruleID)
        #expect(records.allSatisfy { $0.phase == "released" })
        let outcome = try await engine.remove(ruleID: rule.ruleID)
        #expect(outcome != nil)
        #expect(try store.locks(ruleID: rule.ruleID).isEmpty)
    }
}

@Test func block_ruleProducesNoChanges() async throws {
    let dir = try TempDir()
    defer { cleanup(dir) }
    try dir.mkdir("cfg")
    try dir.write("cfg/a.txt", "A")
    let state = dir.path("state")

    let engine = try await makeEngine(state: state)
    _ = try await engine.register(path: dir.path("cfg"), kind: .directory, policy: .block)
    try await engine.startWatching()
    #expect(writeFails(dir.path("cfg/a.txt")))
    try await Task.sleep(for: .milliseconds(500))
    #expect(try await engine.pending().isEmpty)
    #expect(try await engine.history().isEmpty)
    await engine.stopWatching()
}

@Test func releaseLocks_isIdempotent_andReconcileDoesNotCallOwnReleaseADrift() async throws {
    let dir = try TempDir()
    defer { cleanup(dir) }
    try dir.mkdir("cfg")
    try dir.write("cfg/a.txt", "A")
    try dir.write("cfg/b.txt", "B")
    try setFlags(dir.path("cfg/b.txt"), immutableBit)  // the user's own flag

    let engine = try await makeEngine(state: dir.path("state"))
    let status = try await engine.register(path: dir.path("cfg"), kind: .directory, policy: .block)
    #expect(try flags(of: dir.path("cfg")) & immutableBit != 0)
    #expect(try flags(of: dir.path("cfg/a.txt")) & immutableBit != 0)

    // First release: the directory root and a.txt carried GateFS's bit; b.txt never did.
    let first = try await engine.releaseLocks(ruleID: status.ruleID)
    #expect(first.released.count == 2)
    #expect(first.skipped.count == 1)
    #expect(try flags(of: dir.path("cfg")) & immutableBit == 0)
    #expect(try flags(of: dir.path("cfg/a.txt")) & immutableBit == 0)
    #expect(try flags(of: dir.path("cfg/b.txt")) & immutableBit != 0)

    // The rule reports the release right away: a rule without its bits is not "running".
    let released = try await engine.status()
    #expect(released.rules.first?.health == .degraded)
    #expect(released.rules.first?.reasons.contains { $0.contains("rolled back") } == true)

    // A second release counts nothing: released records are no longer part of the plan.
    let second = try await engine.releaseLocks(ruleID: status.ruleID)
    #expect(second.released.isEmpty)
    #expect(second.skipped.count == 1)

    // A reconcile after the release must not call GateFS's own removal a "lock lost" drift,
    // nor flip the rule back to running.
    try await engine.reconcile(status.ruleID)
    let after = try await engine.status()
    let rule = try #require(after.rules.first)
    #expect(rule.health == .degraded)
    #expect(!rule.reasons.contains { $0.contains("lock lost") })
    #expect(rule.reasons.contains { $0.contains("rolled back") })
}

@Test func repair_refusesReleasedBlockLocksInsteadOfTurningGreen() async throws {
    let dir = try TempDir()
    defer { cleanup(dir) }
    try dir.mkdir("cfg")
    try dir.write("cfg/a.txt", "A")
    let state = dir.path("state")

    let engine = try await makeEngine(state: state)
    let status = try await engine.register(path: dir.path("cfg"), kind: .directory, policy: .block)
    _ = try await engine.releaseLocks(ruleID: status.ruleID)
    #expect(!writeFails(dir.path("cfg/a.txt")))

    do {
        _ = try await engine.repair(ruleID: status.ruleID)
        Issue.record("expected repair to refuse a rule whose locks were released")
    } catch let error as GateFSError {
        guard case .ioFailure(let message) = error else {
            Issue.record("expected ioFailure, got \(error)")
            return
        }
        #expect(message.contains("rolled back"))
    }
    let after = try await engine.status()
    let rule = try #require(after.rules.first { $0.ruleID == status.ruleID })
    #expect(rule.health == .degraded)
    #expect(rule.reasons.contains { $0.contains("rolled back") })
    #expect(!writeFails(dir.path("cfg/a.txt")))
}

@Test func repair_blockRuleWithLocksRestored_runsAgain() async throws {
    let dir = try TempDir()
    defer { cleanup(dir) }
    try dir.mkdir("cfg")
    try dir.write("cfg/a.txt", "A")
    let state = dir.path("state")

    let engine = try await makeEngine(state: state)
    let status = try await engine.register(path: dir.path("cfg"), kind: .directory, policy: .block)
    // The flag was cleared (drift) and then set back by the user before Repair.
    try setFlags(dir.path("cfg/a.txt"), 0)
    try await engine.reconcile(status.ruleID)
    let degraded = try await engine.status()
    #expect(degraded.rules.first { $0.ruleID == status.ruleID }?.health == .degraded)
    try setFlags(dir.path("cfg/a.txt"), immutableBit)

    let repaired = try await engine.repair(ruleID: status.ruleID)
    #expect(repaired.health == .running)
    #expect(repaired.reasons == LockManager.knownLimitations)
    #expect(writeFails(dir.path("cfg/a.txt")))
}
