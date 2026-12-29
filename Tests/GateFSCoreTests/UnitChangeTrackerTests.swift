import Foundation
import CryptoKit
import Testing
@testable import GateFSCore
@testable import GateFSContracts

private let t0 = Date(timeIntervalSince1970: 1_700_000_000)

private func fileEntry(_ path: String, _ content: String, exec: Bool = false) -> ManifestEntry {
    let bytes = Data(content.utf8)
    let digest = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
    return ManifestEntry(relativePath: path, kind: .file, executable: exec, size: bytes.count, digest: digest)
}

private func manifest(_ content: String) -> Manifest {
    Manifest(entries: [fileEntry("f.txt", content)])
}

private func makeRule(_ policy: Policy) -> Rule {
    Rule(path: "/tmp/x", kind: .directory, policy: policy)
}

private func makeTracker(
    policy: Policy = .autoRevert(seconds: 30),
    baseline: Manifest
) -> UnitChangeTracker {
    UnitChangeTracker(rule: makeRule(policy), unit: "", baseline: baseline)
}

private let manifestA = manifest("A")
private let manifestB = manifest("B")
private let manifestC = manifest("C")
private let manifestD = manifest("D")

@Test func T02_consecutiveEditsKeepFirstDeadline() throws {
    var tracker = makeTracker(baseline: manifestA)
    let openedAt = t0.addingTimeInterval(1)
    let expectedDeadline = t0.addingTimeInterval(31)

    let first = tracker.observe(current: manifestB, at: openedAt)
    guard case .opened = first else {
        Issue.record("expected .opened, got \(first)")
        return
    }
    let changeID = try #require(tracker.changeID)
    #expect(tracker.generation == 1)
    #expect(tracker.firstSeen == openedAt)
    #expect(tracker.deadline == expectedDeadline)

    let second = tracker.observe(current: manifestC, at: t0.addingTimeInterval(3))
    #expect(second == .merged(changeID: changeID, generation: 2))
    #expect(tracker.generation == 2)
    #expect(tracker.firstSeen == openedAt)
    #expect(tracker.deadline == expectedDeadline)

    let third = tracker.observe(current: manifestD, at: t0.addingTimeInterval(5))
    #expect(third == .merged(changeID: changeID, generation: 3))
    #expect(tracker.generation == 3)
    #expect(tracker.deadline == expectedDeadline)
    #expect(tracker.firstSeen == openedAt)
    #expect(tracker.baseline == manifestA)
    #expect(tracker.candidate == manifestD)
    #expect(tracker.revision?.manifestDigest == manifestD.digest)
    #expect(tracker.revision?.changeID == changeID)
    #expect(tracker.revision?.generation == 3)
}

@Test func T03_acceptThenNewChangeRestoresToAccepted() throws {
    var tracker = makeTracker(baseline: manifestA)

    tracker.observe(current: manifestB, at: t0)
    let acceptedChangeID = try #require(tracker.changeID)
    let transition = try tracker.accept(
        expected: Revision(
            changeID: acceptedChangeID,
            generation: 1,
            manifestDigest: manifestB.digest
        ),
        currentDigest: manifestB.digest
    )

    #expect(transition == .accepted(changeID: acceptedChangeID))
    #expect(tracker.isClean)
    #expect(tracker.baseline == manifestB)
    #expect(tracker.lastOutcome == .accepted)
    #expect(tracker.candidate == nil)
    #expect(tracker.generation == 0)
    #expect(tracker.deadline == nil)

    let next = tracker.observe(current: manifestC, at: t0.addingTimeInterval(10))
    guard case .opened = next else {
        Issue.record("expected .opened, got \(next)")
        return
    }
    let newChangeID = try #require(tracker.changeID)
    #expect(newChangeID != acceptedChangeID)
    #expect(tracker.generation == 1)
    #expect(tracker.baseline == manifestB)
    #expect(tracker.candidate == manifestC)
    #expect(tracker.deadline == t0.addingTimeInterval(40))
}

@Test func T04_staleApprovalFailsAfterObservedEdit() throws {
    var tracker = makeTracker(baseline: manifestA)

    tracker.observe(current: manifestB, at: t0)
    let changeID = try #require(tracker.changeID)
    tracker.observe(current: manifestC, at: t0.addingTimeInterval(1))
    let expected = Revision(changeID: changeID, generation: 1, manifestDigest: manifestB.digest)

    #expect(throws: GateFSError.revisionConflict(expected)) {
        try tracker.accept(expected: expected, currentDigest: manifestC.digest)
    }

    #expect(tracker.baseline == manifestA)
    #expect(tracker.candidate == manifestC)
    #expect(tracker.generation == 2)
    #expect(!tracker.isClean)
}

@Test func T04_staleApprovalFailsBeforeRescanSeesEdit() throws {
    var tracker = makeTracker(baseline: manifestA)

    tracker.observe(current: manifestB, at: t0)
    let changeID = try #require(tracker.changeID)
    let expected = Revision(changeID: changeID, generation: 1, manifestDigest: manifestB.digest)

    #expect(throws: GateFSError.revisionConflict(expected)) {
        try tracker.accept(expected: expected, currentDigest: manifestC.digest)
    }

    #expect(tracker.baseline == manifestA)
    #expect(tracker.candidate == manifestB)
    #expect(tracker.generation == 1)
    #expect(!tracker.isClean)
}

@Test func accept_wrongChangeID_throws() throws {
    var tracker = makeTracker(baseline: manifestA)
    tracker.observe(current: manifestB, at: t0)
    let expected = Revision(changeID: UUID(), generation: 1, manifestDigest: manifestB.digest)

    #expect(throws: GateFSError.revisionConflict(expected)) {
        try tracker.accept(expected: expected, currentDigest: manifestB.digest)
    }

    #expect(tracker.baseline == manifestA)
    #expect(tracker.candidate == manifestB)
    #expect(!tracker.isClean)
}

@Test func accept_noPendingChange_throwsInvalidArgument() {
    var tracker = makeTracker(baseline: manifestA)
    let expected = Revision(changeID: UUID(), generation: 1, manifestDigest: manifestA.digest)

    do {
        _ = try tracker.accept(expected: expected, currentDigest: manifestA.digest)
        Issue.record("expected invalidArgument")
    } catch let error as GateFSError {
        if case .invalidArgument = error {
            // expected
        } else {
            Issue.record("expected invalidArgument, got \(error)")
        }
    } catch {
        Issue.record("expected GateFSError.invalidArgument, got \(error)")
    }

    #expect(tracker.isClean)
    #expect(tracker.baseline == manifestA)
}

@Test func externalRevert_closesChange() throws {
    var tracker = makeTracker(baseline: manifestA)

    tracker.observe(current: manifestB, at: t0)
    let changeID = try #require(tracker.changeID)

    let transition = tracker.observe(current: manifestA, at: t0.addingTimeInterval(2))
    #expect(transition == .externallyReverted(changeID: changeID))
    #expect(tracker.isClean)
    #expect(tracker.lastOutcome == .externallyReverted)
    #expect(tracker.baseline == manifestA)
    #expect(tracker.candidate == nil)
    #expect(tracker.generation == 0)
    #expect(tracker.deadline == nil)
    #expect(tracker.firstSeen == nil)
    #expect(tracker.lastDiff != nil)
}

@Test func sameCandidateIsNoop() throws {
    var tracker = makeTracker(baseline: manifestA)

    tracker.observe(current: manifestB, at: t0)
    let changeID = try #require(tracker.changeID)
    let deadline = t0.addingTimeInterval(30)

    let second = tracker.observe(current: manifestB, at: t0.addingTimeInterval(15))
    #expect(second == .clean)
    #expect(tracker.changeID == changeID)
    #expect(tracker.generation == 1)
    #expect(tracker.deadline == deadline)
    #expect(tracker.firstSeen == t0)
}

@Test func manualPolicy_hasNoDeadline() {
    var tracker = makeTracker(policy: .manual, baseline: manifestA)

    let transition = tracker.observe(current: manifestB, at: t0)
    guard case .opened = transition else {
        Issue.record("expected .opened, got \(transition)")
        return
    }
    #expect(tracker.deadline == nil)
    #expect(tracker.generation == 1)
}

@Test func monitorPolicy_trackerStillWorksButNoDeadline() {
    var tracker = makeTracker(policy: .monitor, baseline: manifestA)

    let transition = tracker.observe(current: manifestB, at: t0)
    guard case .opened = transition else {
        Issue.record("expected .opened, got \(transition)")
        return
    }
    #expect(tracker.deadline == nil)
}

@Test func markReverted_keepsBaseline() {
    var tracker = makeTracker(baseline: manifestA)

    tracker.observe(current: manifestB, at: t0)
    tracker.markReverted()

    #expect(tracker.isClean)
    #expect(tracker.baseline == manifestA)
    #expect(tracker.candidate == nil)
    #expect(tracker.changeID == nil)
    #expect(tracker.generation == 0)
    #expect(tracker.deadline == nil)
    #expect(tracker.firstSeen == nil)
    #expect(tracker.lastOutcome == .reverted)
    #expect(tracker.lastDiff != nil)
}

@Test func restorePending_setsRevision() throws {
    var tracker = makeTracker(policy: .autoRevert(seconds: 30), baseline: manifestA)
    let changeID = UUID()
    let firstSeen = t0.addingTimeInterval(4)
    let deadline = t0.addingTimeInterval(34)

    tracker.restorePending(
        changeID: changeID,
        generation: 2,
        candidate: manifestB,
        firstSeen: firstSeen,
        deadline: deadline
    )

    #expect(tracker.changeID == changeID)
    #expect(tracker.generation == 2)
    #expect(tracker.candidate == manifestB)
    #expect(tracker.firstSeen == firstSeen)
    #expect(tracker.deadline == deadline)
    #expect(!tracker.isClean)
    #expect(
        tracker.revision
            == Revision(changeID: changeID, generation: 2, manifestDigest: manifestB.digest)
    )
}

@Test func restorePending_acceptUsesRestoredRevision() throws {
    var tracker = makeTracker(policy: .manual, baseline: manifestA)
    let changeID = UUID()
    tracker.restorePending(
        changeID: changeID,
        generation: 3,
        candidate: manifestB,
        firstSeen: t0,
        deadline: nil
    )
    let expected = try #require(tracker.revision)

    let transition = try tracker.accept(expected: expected, currentDigest: manifestB.digest)
    #expect(transition == .accepted(changeID: changeID))
    #expect(tracker.isClean)
    #expect(tracker.baseline == manifestB)
}

@Test func restorePending_nextEditMergesFromRestoredGeneration() throws {
    var tracker = makeTracker(policy: .autoRevert(seconds: 30), baseline: manifestA)
    let changeID = UUID()
    let deadline = t0.addingTimeInterval(30)
    tracker.restorePending(
        changeID: changeID,
        generation: 4,
        candidate: manifestB,
        firstSeen: t0,
        deadline: deadline
    )

    let transition = tracker.observe(current: manifestC, at: t0.addingTimeInterval(5))
    #expect(transition == .merged(changeID: changeID, generation: 5))
    #expect(tracker.generation == 5)
    #expect(tracker.firstSeen == t0)
    #expect(tracker.deadline == deadline)
}
