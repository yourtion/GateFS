import Foundation
import Testing
import GateFSContracts
import GateFSCore
import GateFSLocal
import GateFSStore
@testable import GateFSEngine

private func digest(_ text: String) -> String {
    Digesting.sha256Hex(Data(text.utf8))
}

private func makeActorWithFaults(
    _ dir: TempDir,
    clock: ManualClock,
    faults: FaultInjector
) async throws -> ProtectionActor {
    let actor = try ProtectionActor(
        stateDirectory: dir.path("state"),
        clock: clock,
        quietPeriod: .milliseconds(50),
        patrolInterval: .seconds(3600),
        faults: faults
    )
    try await actor.load()
    return actor
}

private struct InterruptedFixture {
    let ruleID: UUID
    let changeID: UUID
    let operationID: UUID
    let plan: RestorePlan
}

/// Creates an auto-revert rule, opens a pending change with content B, stops the first engine and leaves an
/// unfinished restore operation with the change in `.applying` (simulating a crash mid-restore).
private func makeInterruptedRestore(
    _ dir: TempDir,
    clock: ManualClock
) async throws -> InterruptedFixture {
    var ruleID: UUID?
    var changeID: UUID?
    do {
        let actor = try await makeActor(dir, clock: clock)
        let status = try await actor.register(
            path: dir.path("cfg"),
            kind: .directory,
            policy: .autoRevert(seconds: 30)
        )
        ruleID = status.ruleID
        try await actor.startWatching()
        try dir.write("cfg/a.txt", "B")
        try await waitUntil { try await actor.pending().count == 1 }
        changeID = try await actor.pending().first?.id
        await actor.stopWatching()
    }
    guard let resolvedRule = ruleID, let resolvedChange = changeID else {
        throw GateFSError.storageFailure("fixture setup failed")
    }
    let store = try StateStore(directory: URL(fileURLWithPath: dir.path("state")))
    guard let change = try store.change(id: resolvedChange),
          let baseline = try store.manifest(digest: change.beforeDigest),
          let candidate = try store.manifest(digest: change.afterDigest)
    else {
        throw GateFSError.storageFailure("fixture records missing")
    }
    let plan = RestorePlanner.makePlan(changeID: resolvedChange, baseline: baseline, candidate: candidate)
    let now = await clock.now()
    let operation = OperationRecord(
        changeID: resolvedChange,
        action: "revert",
        plan: try JSONCodec.encoder.encode(plan),
        progress: 1,
        result: nil,
        startedAt: now,
        updatedAt: now
    )
    try store.saveOperation(operation)
    var applying = change
    applying.state = .applying
    try store.saveChange(applying)
    return InterruptedFixture(ruleID: resolvedRule, changeID: resolvedChange, operationID: operation.id, plan: plan)
}

@Test func T10_pendingDeadlineSurvivesRestart() async throws {
    let dir = try TempDir()
    defer { dir.remove() }
    try dir.mkdir("cfg")
    try dir.write("cfg/a.txt", "A")

    let clock = ManualClock(start: t0)
    var originalID: UUID?
    do {
        let actor = try await makeActor(dir, clock: clock)
        _ = try await actor.register(path: dir.path("cfg"), kind: .directory, policy: .autoRevert(seconds: 30))
        try await actor.startWatching()
        try dir.write("cfg/a.txt", "B")
        try await waitUntil { try await actor.pending().count == 1 }
        originalID = try await actor.pending().first?.id
        await actor.stopWatching()
    }
    let changeID = try #require(originalID)
    await clock.advance(bySeconds: 10)

    let second = try await makeActor(dir, clock: clock)
    #expect(try await second.pending().first?.id == changeID)

    try await second.advanceClock(bySeconds: 20)
    try await waitUntil {
        let history = try await second.history()
        return history.contains { $0.id == changeID && $0.state == .reverted }
    }
    #expect(contentsEqual(dir.path("cfg/a.txt"), "A"))
    await second.stopWatching()
}

@Test func T10_expiredAtRestartRestoresOnlyMatchingCandidate() async throws {
    let dir = try TempDir()
    defer { dir.remove() }
    try dir.mkdir("cfg")
    try dir.write("cfg/a.txt", "A")

    let clock = ManualClock(start: t0)
    var originalID: UUID?
    do {
        let actor = try await makeActor(dir, clock: clock)
        _ = try await actor.register(path: dir.path("cfg"), kind: .directory, policy: .autoRevert(seconds: 30))
        try await actor.startWatching()
        try dir.write("cfg/a.txt", "B")
        try await waitUntil { try await actor.pending().count == 1 }
        originalID = try await actor.pending().first?.id
        await actor.stopWatching()
    }
    let changeID = try #require(originalID)
    await clock.advance(bySeconds: 45)

    let second = try await makeActor(dir, clock: clock)
    try await waitUntil {
        let history = try await second.history()
        return history.contains { $0.id == changeID && $0.state == .reverted }
    }
    #expect(contentsEqual(dir.path("cfg/a.txt"), "A"))
    await second.stopWatching()
}

@Test func T10_expiredAtRestartWithChangedCandidateConflicts() async throws {
    let dir = try TempDir()
    defer { dir.remove() }
    try dir.mkdir("cfg")
    try dir.write("cfg/a.txt", "A")

    let clock = ManualClock(start: t0)
    do {
        let actor = try await makeActor(dir, clock: clock)
        _ = try await actor.register(path: dir.path("cfg"), kind: .directory, policy: .autoRevert(seconds: 30))
        try await actor.startWatching()
        try dir.write("cfg/a.txt", "B")
        try await waitUntil { try await actor.pending().count == 1 }
        await actor.stopWatching()
    }
    try dir.write("cfg/a.txt", "C")
    await clock.advance(bySeconds: 45)

    let second = try await makeActor(dir, clock: clock)
    let pending = try await second.pending()
    let conflicted = try #require(pending.first)
    #expect(conflicted.state == .conflict)
    #expect(contentsEqual(dir.path("cfg/a.txt"), "C"))
    await second.stopWatching()
}

@Test func T11_interruptedRestore_treeEqualsBaseline_completesAfterRestart() async throws {
    let dir = try TempDir()
    defer { dir.remove() }
    try dir.mkdir("cfg")
    try dir.write("cfg/a.txt", "A")

    let clock = ManualClock(start: t0)
    let fixture = try await makeInterruptedRestore(dir, clock: clock)
    // The steps already ran before the process died; only the records are stale.
    try dir.write("cfg/a.txt", "A")

    let second = try await makeActor(dir, clock: clock)
    try await waitUntil {
        let history = try await second.history()
        return history.contains {
            $0.id == fixture.changeID && $0.state == .reverted && $0.reason == "completed after restart"
        }
    }
    let reader = try StateStore(directory: URL(fileURLWithPath: dir.path("state")))
    let operation = try #require(try reader.operation(id: fixture.operationID))
    #expect(operation.result == "applied")
    #expect(operation.progress == fixture.plan.steps.count)
    #expect(contentsEqual(dir.path("cfg/a.txt"), "A"))
    await second.stopWatching()
}

@Test func T11_interruptedRestore_treeEqualsCandidate_resumes() async throws {
    let dir = try TempDir()
    defer { dir.remove() }
    try dir.mkdir("cfg")
    try dir.write("cfg/a.txt", "A")

    let clock = ManualClock(start: t0)
    let fixture = try await makeInterruptedRestore(dir, clock: clock)
    // Disk still holds the candidate B: nothing was restored yet.

    let second = try await makeActor(dir, clock: clock)
    try await waitUntil {
        let history = try await second.history()
        return history.contains {
            $0.id == fixture.changeID && $0.state == .reverted && $0.reason == "resumed after restart"
        }
    }
    #expect(contentsEqual(dir.path("cfg/a.txt"), "A"))
    await second.stopWatching()
}

@Test func T11_interruptedRestore_unexpectedTree_conflicts() async throws {
    let dir = try TempDir()
    defer { dir.remove() }
    try dir.mkdir("cfg")
    try dir.write("cfg/a.txt", "A")

    let clock = ManualClock(start: t0)
    let fixture = try await makeInterruptedRestore(dir, clock: clock)
    try dir.write("cfg/a.txt", "D")

    let second = try await makeActor(dir, clock: clock)
    let pending = try await second.pending()
    let conflicted = try #require(pending.first { $0.id == fixture.changeID })
    #expect(conflicted.state == .conflict)
    #expect((conflicted.reason ?? "").contains("interrupted"))
    let reader = try StateStore(directory: URL(fileURLWithPath: dir.path("state")))
    let operation = try #require(try reader.operation(id: fixture.operationID))
    #expect(operation.result == "interrupted")
    #expect(contentsEqual(dir.path("cfg/a.txt"), "D"))
    await second.stopWatching()
}

@Test func T11_diskFullLeavesBaselineReadableAndDegradesRule() async throws {
    let dir = try TempDir()
    defer { dir.remove() }
    try dir.mkdir("cfg")
    try dir.write("cfg/a.txt", "A")

    let clock = ManualClock(start: t0)
    let faults = FaultInjector(FaultSpec(failNextRevert: "injected disk full"))
    let actor = try await makeActorWithFaults(dir, clock: clock, faults: faults)
    let status = try await actor.register(
        path: dir.path("cfg"),
        kind: .directory,
        policy: .autoRevert(seconds: 30)
    )
    let ruleID = status.ruleID
    try await actor.startWatching()
    try dir.write("cfg/a.txt", "B")
    try await waitUntil { try await actor.pending().count == 1 }
    let changeID = try #require(try await actor.pending().first?.id)

    try await actor.advanceClock(bySeconds: 30)
    try await waitUntil {
        try await actor.pending().first?.state == .conflict
    }

    let degraded = try await actor.status().rules.first { $0.ruleID == ruleID }
    #expect(degraded?.health == .degraded)
    #expect(degraded?.reasons.contains { $0.contains("restore failed") } == true)
    let reader = try StateStore(directory: URL(fileURLWithPath: dir.path("state")))
    #expect(try reader.content.get(digest("A")) == Data("A".utf8))
    #expect(contentsEqual(dir.path("cfg/a.txt"), "B"))

    let repaired = try await actor.repair(ruleID: ruleID)
    #expect(repaired.health == .running)
    let rechecked = try await actor.recheck(changeID)
    #expect(rechecked.state == .pending)

    try await actor.advanceClock(bySeconds: 30)
    try await waitUntil {
        let history = try await actor.history()
        return history.contains { $0.id == changeID && $0.state == .reverted }
    }
    #expect(contentsEqual(dir.path("cfg/a.txt"), "A"))
    await actor.stopWatching()
}

@Test func recheck_afterConflictGetsFreshWindow() async throws {
    let dir = try TempDir()
    defer { dir.remove() }
    try dir.mkdir("cfg")
    try dir.write("cfg/a.txt", "A")

    let clock = ManualClock(start: t0)
    let actor = try await makeActor(dir, clock: clock)
    _ = try await actor.register(path: dir.path("cfg"), kind: .directory, policy: .autoRevert(seconds: 30))
    try await actor.startWatching()
    try dir.write("cfg/a.txt", "B")
    try await waitUntil { try await actor.pending().count == 1 }
    let changeID = try #require(try await actor.pending().first?.id)

    await actor.stopWatching()
    try dir.write("cfg/a.txt", "C")
    try await actor.advanceClock(bySeconds: 30)
    try await actor.startWatching()
    await actor.handleWake()

    try await waitUntil {
        try await actor.pending().first?.state == .conflict
    }

    let refreshed = try await actor.recheck(changeID)
    #expect(refreshed.state == .pending)
    let now = await clock.now()
    #expect(refreshed.deadline == now.addingTimeInterval(30))

    try await actor.advanceClock(bySeconds: 30)
    try await waitUntil {
        let history = try await actor.history()
        return history.contains { $0.id == changeID && $0.state == .reverted }
    }
    #expect(contentsEqual(dir.path("cfg/a.txt"), "A"))
    await actor.stopWatching()
}

@Test func deadline_candidateChangedAtDeadlineConflicts() async throws {
    let dir = try TempDir()
    defer { dir.remove() }
    try dir.mkdir("cfg")
    try dir.write("cfg/a.txt", "A")

    let clock = ManualClock(start: t0)
    let actor = try await makeActor(dir, clock: clock)
    _ = try await actor.register(path: dir.path("cfg"), kind: .directory, policy: .autoRevert(seconds: 30))
    try await actor.startWatching()
    try dir.write("cfg/a.txt", "B")
    try await waitUntil { try await actor.pending().count == 1 }

    await actor.stopWatching()
    try dir.write("cfg/a.txt", "C")
    try await actor.advanceClock(bySeconds: 30)
    await actor.handleWake()

    try await waitUntil {
        try await actor.pending().first?.state == .conflict
    }
    #expect(contentsEqual(dir.path("cfg/a.txt"), "C"))
    await actor.stopWatching()
}

@Test func startWatching_withoutRulesThenRegister() async throws {
    let dir = try TempDir()
    defer { dir.remove() }
    try dir.mkdir("cfg")
    try dir.write("cfg/a.txt", "A")

    let clock = ManualClock(start: t0)
    let actor = try await makeActor(dir, clock: clock)
    try await actor.startWatching()

    _ = try await actor.register(path: dir.path("cfg"), kind: .directory, policy: .autoRevert(seconds: 30))
    try dir.write("cfg/a.txt", "B")
    try await waitUntil { try await actor.pending().count == 1 }
    await actor.stopWatching()
}

@Test func handleWake_reconcilesAfterEventsWereMissed() async throws {
    let dir = try TempDir()
    defer { dir.remove() }
    try dir.mkdir("cfg")
    try dir.write("cfg/a.txt", "A")

    let clock = ManualClock(start: t0)
    let actor = try await makeActor(dir, clock: clock)
    _ = try await actor.register(path: dir.path("cfg"), kind: .directory, policy: .manual)
    try await actor.startWatching()
    await actor.stopWatching()

    try dir.write("cfg/a.txt", "B")
    await actor.handleWake()
    try await waitUntil { try await actor.pending().count == 1 }
    #expect(contentsEqual(dir.path("cfg/a.txt"), "B"))
}

@Test func recheck_nonConflictThrows() async throws {
    let dir = try TempDir()
    defer { dir.remove() }
    try dir.mkdir("cfg")
    try dir.write("cfg/a.txt", "A")

    let clock = ManualClock(start: t0)
    let actor = try await makeActor(dir, clock: clock)
    _ = try await actor.register(path: dir.path("cfg"), kind: .directory, policy: .autoRevert(seconds: 30))
    try await actor.startWatching()
    try dir.write("cfg/a.txt", "B")
    try await waitUntil { try await actor.pending().count == 1 }
    let changeID = try #require(try await actor.pending().first?.id)

    do {
        _ = try await actor.recheck(changeID)
        Issue.record("expected invalidArgument for a pending change")
    } catch let error as GateFSError {
        guard case .invalidArgument(let message) = error else {
            Issue.record("expected invalidArgument, got \(error)")
            await actor.stopWatching()
            return
        }
        #expect(message.contains("not in conflict"))
    } catch {
        Issue.record("expected GateFSError, got \(error)")
    }
    await actor.stopWatching()
}
