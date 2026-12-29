import Foundation
import Testing
import GateFSContracts
import GateFSCore
import GateFSLocal
import GateFSStore
@testable import GateFSEngine

private func makeMonitorActor(
    _ dir: TempDir,
    clock: ManualClock,
    quietPeriod: Duration = .milliseconds(50),
    patrolInterval: Duration = .seconds(3600)
) async throws -> ProtectionActor {
    let actor = try ProtectionActor(
        stateDirectory: dir.path("state"),
        clock: clock,
        quietPeriod: quietPeriod,
        patrolInterval: patrolInterval
    )
    try await actor.load()
    return actor
}

private func digest(_ text: String) -> String {
    Digesting.sha256Hex(Data(text.utf8))
}

@Test func register_storesManifestButNoContent() async throws {
    let dir = try TempDir()
    defer { dir.remove() }
    try dir.mkdir("cfg")
    try dir.write("cfg/a.txt", "A")

    let clock = ManualClock(start: t0)
    let actor = try await makeMonitorActor(dir, clock: clock)
    let status = try await actor.register(path: dir.path("cfg"), kind: .directory, policy: .monitor)
    #expect(status.mode == "monitor")

    let store = try StateStore(directory: URL(fileURLWithPath: dir.path("state")))
    let unit = try #require(try store.units(ruleID: status.ruleID).first)
    let manifest = try #require(try store.manifest(digest: unit.baselineDigest))
    let entry = try #require(manifest.entry(at: "a.txt"))
    #expect(entry.digest == digest("A"))
    #expect(!store.content.exists(entry.digest))
}

@Test func T12_monitorRecordsChangesWithoutRestoreOrBackup() async throws {
    let dir = try TempDir()
    defer { dir.remove() }
    try dir.mkdir("cfg")
    try dir.write("cfg/a.txt", "A")

    let clock = ManualClock(start: t0)
    let actor = try await makeMonitorActor(
        dir,
        clock: clock,
        quietPeriod: .milliseconds(50),
        patrolInterval: .milliseconds(200)
    )
    let status = try await actor.register(path: dir.path("cfg"), kind: .directory, policy: .monitor)
    let ruleID = status.ruleID
    try await actor.startWatching()

    try dir.write("cfg/a.txt", "B")
    try await waitUntil {
        let events = try await actor.events(ruleID: ruleID)
        return events.contains { $0.kind == "monitor-change" }
    }

    // Several patrol cycles pass; nothing may be restored and no content may be stored.
    try await Task.sleep(for: .seconds(1))
    #expect(try await actor.pending().isEmpty)
    #expect(contentsEqual(dir.path("cfg/a.txt"), "B"))

    let store = try StateStore(directory: URL(fileURLWithPath: dir.path("state")))
    #expect(!store.content.exists(digest("B")))
    #expect(!store.content.exists(digest("A")))

    let changes = try await actor.events(ruleID: ruleID).filter { $0.kind == "monitor-change" }
    #expect(changes.count == 1)
    #expect(changes.first?.detail == "+0 ~1 -0")
    #expect(try await actor.history().isEmpty)

    await actor.stopWatching()
}

@Test func monitor_newFileAndDeletionAreRecorded() async throws {
    let dir = try TempDir()
    defer { dir.remove() }
    try dir.mkdir("cfg")
    try dir.write("cfg/a.txt", "A")

    let clock = ManualClock(start: t0)
    let actor = try await makeMonitorActor(dir, clock: clock)
    let status = try await actor.register(path: dir.path("cfg"), kind: .directory, policy: .monitor)
    let ruleID = status.ruleID

    try dir.write("cfg/n.txt", "N")
    try await actor.reconcile(ruleID)
    let afterAdd = try await actor.events(ruleID: ruleID).filter { $0.kind == "monitor-change" }
    #expect(afterAdd.count == 1)
    #expect(afterAdd.first?.detail == "+1 ~0 -0")

    try FileManager.default.removeItem(atPath: dir.path("cfg/n.txt"))
    try await actor.reconcile(ruleID)
    let afterDelete = try await actor.events(ruleID: ruleID).filter { $0.kind == "monitor-change" }
    #expect(afterDelete.count == 2)
    #expect(afterDelete.first?.detail == "+0 ~0 -1")
    #expect(try await actor.pending().isEmpty)
}

@Test func setPolicy_fromMonitor_capturesBaselineSoLaterRevertWorks() async throws {
    let dir = try TempDir()
    defer { dir.remove() }
    try dir.mkdir("cfg")
    try dir.write("cfg/a.txt", "A1")
    let clock = ManualClock(start: t0)
    let actor = try await makeActor(dir, clock: clock)
    let status = try await actor.register(path: dir.path("cfg"), kind: .directory, policy: .monitor)

    let store = try StateStore(directory: URL(fileURLWithPath: dir.path("state")))
    let unit = try #require(try store.units(ruleID: status.ruleID).first)
    let baseline = try #require(try store.manifest(digest: unit.baselineDigest))
    let fileDigest = try #require(baseline.entry(at: "a.txt")?.digest)
    #expect(try store.content.get(fileDigest) == nil)

    let switched = try await actor.setPolicy(ruleID: status.ruleID, policy: .manual)
    #expect(switched.mode == "manual")
    #expect(try store.content.get(fileDigest) == Data("A1".utf8))

    try dir.write("cfg/a.txt", "A2")
    try await actor.reconcile(status.ruleID)
    let pending = try #require(try await actor.pending().first)
    try await actor.decide(.revert, expected: pending.revision)
    #expect(contentsEqual(dir.path("cfg/a.txt"), "A1"))
    let closed = try #require(try store.change(id: pending.id))
    #expect(closed.state == .reverted)
}
