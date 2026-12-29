import Foundation
import Testing
import GateFSContracts
import GateFSCore
import GateFSLocal
import GateFSStore
@testable import GateFSEngine

/// Writes candidate files into `work` and builds a two-step restore plan from a separate baseline tree.
private func makeModifiedPlan(
    work: TempDir,
    baseline: [(String, String)],
    candidate: [(String, String)]
) throws -> (plan: RestorePlan, contents: [String: Data], candidateDigest: String) {
    let base = try TempDir()
    defer { base.remove() }
    for (rel, text) in baseline {
        try base.write(rel, text)
    }
    for (rel, text) in candidate {
        try work.write(rel, text)
    }
    let baselineManifest = try Scanner().scanDirectory(root: base.path)
    let candidateManifest = try Scanner().scanDirectory(root: work.path)
    let plan = RestorePlanner.makePlan(
        changeID: UUID(),
        baseline: baselineManifest,
        candidate: candidateManifest
    )
    var contents: [String: Data] = [:]
    for (_, text) in baseline {
        let data = Data(text.utf8)
        contents[Digesting.sha256Hex(data)] = data
    }
    return (plan, contents, candidateManifest.digest)
}

@Test func apply_resumeFrom_skipsCompletedSteps() throws {
    let dir = try TempDir()
    defer { dir.remove() }
    let setup = try makeModifiedPlan(
        work: dir,
        baseline: [("a.txt", "A1"), ("b.txt", "B1")],
        candidate: [("a.txt", "A2"), ("b.txt", "B2")]
    )
    #expect(setup.plan.steps.count == 2)
    #expect(setup.plan.steps.map(\.action) == [.restoreModified, .restoreModified])

    // Step 0 already ran: a.txt is back at the baseline, b.txt is still the candidate.
    try dir.write("a.txt", "A1")
    let executor = RestoreExecutor()
    try executor.verifyCompletedSteps(setup.plan, unitRoot: dir.path, stepCount: 1)

    var updates: [RestoreProgress] = []
    var configured = executor
    configured.onProgress = { updates.append($0) }
    try configured.apply(
        setup.plan,
        unitRoot: dir.path,
        currentDigest: setup.candidateDigest,
        resumeFrom: 1,
        content: { setup.contents[$0] },
        archive: { _, _ in }
    )

    #expect(contentsEqual(dir.path("a.txt"), "A1"))
    #expect(contentsEqual(dir.path("b.txt"), "B1"))
    #expect(updates.map(\.stepIndex) == [1, 1])
    #expect(updates.map(\.completed) == [false, true])
    #expect(updates.allSatisfy { $0.stepCount == 2 })
}

@Test func verifyCompletedSteps_rejectsMismatch() throws {
    let dir = try TempDir()
    defer { dir.remove() }
    let setup = try makeModifiedPlan(
        work: dir,
        baseline: [("a.txt", "A1"), ("b.txt", "B1")],
        candidate: [("a.txt", "A2"), ("b.txt", "B2")]
    )

    // a.txt still holds the candidate bytes, so step 0 did not complete.
    let error = thrownGateFSError {
        try RestoreExecutor().verifyCompletedSteps(setup.plan, unitRoot: dir.path, stepCount: 1)
    }
    guard let error, case .busy(let message) = error else {
        Issue.record("expected busy, got \(String(describing: error))")
        return
    }
    #expect(message == "step 0 a.txt is not in its completed state")
}

/// Simulates a crash after the first restore step: the change is left `.applying`, one unfinished revert
/// operation with progress 1 exists, and a.txt is already back at the baseline while b.txt is still modified.
private func makePartiallyRestoredFixture(
    _ dir: TempDir,
    clock: ManualClock,
    restoreFirstFile: Bool
) async throws -> (changeID: UUID, operation: OperationRecord, plan: RestorePlan) {
    try dir.mkdir("cfg")
    try dir.write("cfg/a.txt", "A1")
    try dir.write("cfg/b.txt", "B1")

    var changeID: UUID?
    do {
        let actor = try await makeActor(dir, clock: clock)
        _ = try await actor.register(
            path: dir.path("cfg"),
            kind: .directory,
            policy: .autoRevert(seconds: 30)
        )
        try await actor.startWatching()
        try dir.write("cfg/a.txt", "A2")
        try dir.write("cfg/b.txt", "B2")
        try await waitUntil {
            let pending = try await actor.pending()
            return pending.count == 1 && pending.first?.modified == 2
        }
        changeID = try await actor.pending().first?.id
        await actor.stopWatching()
    }
    let resolvedID = try #require(changeID)
    let store = try StateStore(directory: URL(fileURLWithPath: dir.path("state")))
    let change = try #require(try store.change(id: resolvedID))
    let baselineManifest = try #require(try store.manifest(digest: change.beforeDigest))
    let candidateManifest = try #require(try store.manifest(digest: change.afterDigest))
    let plan = RestorePlanner.makePlan(
        changeID: resolvedID,
        baseline: baselineManifest,
        candidate: candidateManifest
    )
    #expect(plan.steps.count == 2)
    #expect(plan.steps.first?.relativePath == "a.txt")

    let now = await clock.now()
    let operation = OperationRecord(
        changeID: resolvedID,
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

    if restoreFirstFile {
        try dir.write("cfg/a.txt", "A1")
    } else {
        try dir.write("cfg/a.txt", "AX")
    }
    return (resolvedID, operation, plan)
}

@Test func T11_crashAfterFirstStep_resumesAfterRestart() async throws {
    let dir = try TempDir()
    defer { dir.remove() }
    let clock = ManualClock(start: t0)
    let fixture = try await makePartiallyRestoredFixture(dir, clock: clock, restoreFirstFile: true)
    // Disk: a.txt is back at baseline, b.txt is still the candidate B2.

    let second = try await makeActor(dir, clock: clock)
    try await waitUntil {
        let history = try await second.history()
        return history.contains {
            $0.id == fixture.changeID && $0.state == .reverted && $0.reason == "resumed after restart"
        }
    }
    #expect(contentsEqual(dir.path("cfg/a.txt"), "A1"))
    #expect(contentsEqual(dir.path("cfg/b.txt"), "B1"))

    let reader = try StateStore(directory: URL(fileURLWithPath: dir.path("state")))
    let saved = try #require(try reader.operation(id: fixture.operation.id))
    #expect(saved.result == "applied")
    #expect(saved.progress == fixture.plan.steps.count)
    await second.stopWatching()
}

@Test func T11_progressMismatchAfterCrash_conflicts() async throws {
    let dir = try TempDir()
    defer { dir.remove() }
    let clock = ManualClock(start: t0)
    let fixture = try await makePartiallyRestoredFixture(dir, clock: clock, restoreFirstFile: false)
    // Disk: a.txt holds a third version AX, neither the baseline nor the candidate.

    let second = try await makeActor(dir, clock: clock)
    let pending = try await second.pending()
    let conflicted = try #require(pending.first)
    #expect(conflicted.id == fixture.changeID)
    #expect(conflicted.state == .conflict)
    #expect(contentsEqual(dir.path("cfg/b.txt"), "B2"))

    let reader = try StateStore(directory: URL(fileURLWithPath: dir.path("state")))
    let saved = try #require(try reader.operation(id: fixture.operation.id))
    #expect(saved.result == "interrupted")
    await second.stopWatching()
}

@Test func T11_crashAfterFirstStep_resumeDoesNotMergeHalfRestoredTree() async throws {
    let dir = try TempDir()
    defer { dir.remove() }
    let clock = ManualClock(start: t0)
    let fixture = try await makePartiallyRestoredFixture(dir, clock: clock, restoreFirstFile: true)
    let store = try StateStore(directory: URL(fileURLWithPath: dir.path("state")))
    let before = try #require(try store.change(id: fixture.changeID))
    let mergedBefore = try store.events(ruleID: before.ruleID, limit: 200).filter { $0.kind == "change-merged" }.count

    let second = try await makeActor(dir, clock: clock)
    try await waitUntil {
        let history = try await second.history()
        return history.contains {
            $0.id == fixture.changeID && $0.state == .reverted && $0.reason == "resumed after restart"
        }
    }
    #expect(contentsEqual(dir.path("cfg/a.txt"), "A1"))
    #expect(contentsEqual(dir.path("cfg/b.txt"), "B1"))
    let after = try #require(try store.change(id: fixture.changeID))
    #expect(after.afterDigest == before.afterDigest)
    #expect(after.generation == before.generation)
    let events = try store.events(ruleID: after.ruleID, limit: 200)
    #expect(events.filter { $0.kind == "change-merged" }.count == mergedBefore)
    #expect(!events.contains { $0.unit == after.unit && $0.kind == "conflict" })
    await second.stopWatching()
}
