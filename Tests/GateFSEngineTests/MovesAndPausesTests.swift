import Darwin
import Foundation
import Testing
import GateFSContracts
import GateFSCore
import GateFSLocal
import GateFSStore
@testable import GateFSEngine

@Test func T09_crossUnitMove_waitsForReview() async throws {
    let dir = try TempDir()
    defer { dir.remove() }
    try dir.mkdir("skills")
    try dir.mkdir("skills/a")
    try dir.mkdir("skills/b")
    try dir.write("skills/a/x.txt", "data")
    try dir.write("skills/b/.keep", "")

    let clock = ManualClock(start: t0)
    let actor = try await makeActor(dir, clock: clock)
    _ = try await actor.register(
        path: dir.path("skills"),
        kind: .skillsRoot,
        policy: .autoRevert(seconds: 10)
    )
    try await actor.startWatching()

    let source = dir.path("skills/a/x.txt")
    let destination = dir.path("skills/b/x.txt")
    guard rename(source, destination) == 0 else {
        throw GateFSError.ioFailure("rename failed: \(String(cString: strerror(errno)))")
    }

    // Wait for the review marker itself: the two changes are written as pending first and only then
    // flagged, and markConflict suspends on the clock, so a bare count can be observed in between.
    try await waitUntil {
        let pending = try await actor.pending()
        return pending.count == 2 && pending.allSatisfy { $0.state == .conflict }
    }
    let pending = try await actor.pending()
    #expect(pending.allSatisfy { $0.state == .conflict })
    #expect(pending.allSatisfy { ($0.reason ?? "").contains("cross-unit move") })

    try await actor.advanceClock(bySeconds: 60)
    try await Task.sleep(for: .milliseconds(300))
    #expect(FileManager.default.fileExists(atPath: destination))
    #expect(contentsEqual(destination, "data"))
    #expect(!FileManager.default.fileExists(atPath: source))
    let history = try await actor.history()
    #expect(!history.contains { $0.state == .reverted })

    let ids = pending.map(\.id)
    for id in ids {
        let rechecked = try await actor.recheck(id)
        #expect(rechecked.state == .pending)
    }
    let rechecked = try await actor.pending()
    #expect(Set(rechecked.map(\.id)) == Set(ids))
    #expect(rechecked.allSatisfy { $0.state == .pending })

    try await actor.advanceClock(bySeconds: 10)
    try await waitUntil {
        let history = try await actor.history()
        return history.contains { $0.unit == "a" && $0.state == .reverted }
    }
    #expect(contentsEqual(source, "data"))
    await actor.stopWatching()
}

@Test func T09_rootReplacedBySymlink_degrades() async throws {
    let dir = try TempDir()
    defer { dir.remove() }
    try dir.mkdir("cfg")
    try dir.write("cfg/a.txt", "A")

    let clock = ManualClock(start: t0)
    let actor = try await makeActor(dir, clock: clock)
    _ = try await actor.register(
        path: dir.path("cfg"),
        kind: .directory,
        policy: .autoRevert(seconds: 30)
    )
    await actor.stopWatching()

    guard rename(dir.path("cfg"), dir.path("cfg-old")) == 0 else {
        throw GateFSError.ioFailure("rename failed: \(String(cString: strerror(errno)))")
    }
    try dir.symlink("cfg", to: "cfg-old")
    try await actor.startWatching()

    try await waitUntil {
        let status = try await actor.status()
        return status.rules.first?.health == .degraded
    }

    try dir.write("cfg/new.txt", "new")
    try await Task.sleep(for: .milliseconds(300))
    #expect(try await actor.pending().isEmpty)
    #expect(FileManager.default.fileExists(atPath: dir.path("cfg-old/new.txt")))
    await actor.stopWatching()
}

@Test func pauseAfterThreeAutomaticReverts() async throws {
    let dir = try TempDir()
    defer { dir.remove() }
    try dir.mkdir("skills")

    let clock = ManualClock(start: t0)
    let actor = try await makeActor(dir, clock: clock)
    _ = try await actor.register(
        path: dir.path("skills"),
        kind: .skillsRoot,
        policy: .autoRevert(seconds: 10)
    )
    try await actor.startWatching()

    var seenReverted = Set<UUID>()
    for iteration in 1...3 {
        try dir.mkdir("skills/demo")
        try dir.write("skills/demo/SKILL.md", "v\(iteration)")
        try await waitUntil {
            let pending = try await actor.pending()
            return pending.contains { $0.unit == "demo" }
        }
        let previous = seenReverted
        try await actor.advanceClock(bySeconds: 10)
        try await waitUntil {
            let history = try await actor.history()
            return history.contains {
                $0.unit == "demo" && $0.state == .reverted && $0.reason == "deadline"
                    && !previous.contains($0.id)
            }
        }
        let history = try await actor.history()
        for record in history where record.unit == "demo" && record.state == .reverted {
            seenReverted.insert(record.id)
        }
    }

    let status = try await actor.status()
    #expect(status.rules.first?.reasons.contains { $0.contains("unit demo paused") } == true)

    // A fourth install must park as conflict without scheduling a deadline.
    try dir.mkdir("skills/demo")
    try dir.write("skills/demo/SKILL.md", "v4")
    try await waitUntil {
        let pending = try await actor.pending()
        return pending.contains { $0.unit == "demo" }
    }
    let paused = try #require(try await actor.pending().first { $0.unit == "demo" })
    #expect(paused.state == .conflict)
    #expect((paused.reason ?? "").contains("paused"))

    try await actor.advanceClock(bySeconds: 60)
    try await Task.sleep(for: .milliseconds(300))
    #expect(FileManager.default.fileExists(atPath: dir.path("skills/demo/SKILL.md")))

    let rechecked = try await actor.recheck(paused.id)
    #expect(rechecked.state == .pending)
    let now = await clock.now()
    #expect(rechecked.deadline == now.addingTimeInterval(10))

    try await actor.advanceClock(bySeconds: 10)
    try await waitUntil {
        let history = try await actor.history()
        return history.contains { $0.id == paused.id && $0.state == .reverted }
    }
    #expect(!FileManager.default.fileExists(atPath: dir.path("skills/demo/SKILL.md")))
    await actor.stopWatching()
}

@Test func setFaults_roundTrips() async throws {
    let dir = try TempDir()
    defer { dir.remove() }
    let clock = ManualClock(start: t0)
    let actor = try await makeActor(dir, clock: clock)

    let spec = FaultSpec(failNextRevert: "disk full", crashAfterStep: 2)
    await actor.setFaults(spec)
    #expect(await actor.currentFaults() == spec)

    await actor.setFaults(FaultSpec())
    #expect(await actor.currentFaults() == FaultSpec())
    await actor.stopWatching()
}

@Test func recheckResetsRepeatedRevertWindow() async throws {
    let dir = try TempDir()
    defer { dir.remove() }
    try dir.mkdir("skills")
    let clock = ManualClock(start: t0)
    let actor = try await makeActor(dir, clock: clock)
    _ = try await actor.register(path: dir.path("skills"), kind: .skillsRoot, policy: .autoRevert(seconds: 10))
    try await actor.startWatching()

    var seenReverted = Set<UUID>()
    for iteration in 1...3 {
        try dir.mkdir("skills/demo")
        try dir.write("skills/demo/SKILL.md", "v\(iteration)")
        try await waitUntil {
            let pending = try await actor.pending()
            return pending.contains { $0.unit == "demo" }
        }
        let previous = seenReverted
        try await actor.advanceClock(bySeconds: 10)
        try await waitUntil {
            let history = try await actor.history()
            return history.contains {
                $0.unit == "demo" && $0.state == .reverted && $0.reason == "deadline"
                    && !previous.contains($0.id)
            }
        }
        let history = try await actor.history()
        for record in history where record.unit == "demo" && record.state == .reverted {
            seenReverted.insert(record.id)
        }
    }

    // The fourth install parks as conflict; the user re-checks it and it reverts once more.
    try dir.mkdir("skills/demo")
    try dir.write("skills/demo/SKILL.md", "v4")
    try await waitUntil {
        let pending = try await actor.pending()
        return pending.contains { $0.unit == "demo" }
    }
    let paused = try #require(try await actor.pending().first { $0.unit == "demo" })
    #expect(paused.state == .conflict)
    _ = try await actor.recheck(paused.id)
    try await actor.advanceClock(bySeconds: 10)
    try await waitUntil {
        let history = try await actor.history()
        return history.contains { $0.id == paused.id && $0.state == .reverted }
    }

    // A fifth install inside the same ten minutes is pending, not paused again.
    try dir.mkdir("skills/demo")
    try dir.write("skills/demo/SKILL.md", "v5")
    try await waitUntil {
        let pending = try await actor.pending()
        return pending.contains { $0.unit == "demo" }
    }
    let fifth = try #require(try await actor.pending().first { $0.unit == "demo" })
    #expect(fifth.state == .pending)
    let status = try await actor.status()
    #expect(status.rules.first?.reasons.contains { $0.contains("unit demo paused") } != true)
    await actor.stopWatching()
}
