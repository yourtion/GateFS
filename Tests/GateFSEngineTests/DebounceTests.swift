import Foundation
import Testing
import GateFSContracts
import GateFSCore
@testable import GateFSEngine

@Test func scheduleReconcile_continuousWritesReconcileWithinMaxWait() async throws {
    let dir = try TempDir()
    defer { dir.remove() }
    try dir.mkdir("cfg")
    try dir.write("cfg/a.txt", "A1")
    let actor = try ProtectionActor(
        stateDirectory: dir.path("state"),
        clock: ManualClock(start: t0),
        quietPeriod: .seconds(2),
        maxDebounceWait: .milliseconds(200),
        patrolInterval: .seconds(3600)
    )
    try await actor.load()
    let status = try await actor.register(path: dir.path("cfg"), kind: .directory, policy: .manual)
    try dir.write("cfg/a.txt", "A2")

    // Push the quiet period out twice 100 ms apart; the third call exceeds the 200 ms maximum.
    await actor.scheduleReconcile(ruleID: status.ruleID)
    try await Task.sleep(for: .milliseconds(100))
    await actor.scheduleReconcile(ruleID: status.ruleID)
    try await Task.sleep(for: .milliseconds(100))
    await actor.scheduleReconcile(ruleID: status.ruleID)

    // Without the maximum wait the 2 s quiet period would still be pending here.
    try await waitUntil(.milliseconds(800)) {
        let pending = try await actor.pending()
        return pending.count == 1
    }
}

@Test func scheduleReconcile_singleEventStillWaitsForQuietPeriod() async throws {
    let dir = try TempDir()
    defer { dir.remove() }
    try dir.mkdir("cfg")
    try dir.write("cfg/a.txt", "A1")
    let actor = try ProtectionActor(
        stateDirectory: dir.path("state"),
        clock: ManualClock(start: t0),
        quietPeriod: .milliseconds(400),
        maxDebounceWait: .seconds(10),
        patrolInterval: .seconds(3600)
    )
    try await actor.load()
    let status = try await actor.register(path: dir.path("cfg"), kind: .directory, policy: .manual)
    try dir.write("cfg/a.txt", "A2")
    await actor.scheduleReconcile(ruleID: status.ruleID)
    try await Task.sleep(for: .milliseconds(100))
    let early = try await actor.pending()
    #expect(early.isEmpty)
    try await waitUntil {
        let pending = try await actor.pending()
        return pending.count == 1
    }
}
