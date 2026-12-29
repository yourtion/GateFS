import Darwin
import Foundation
import Testing
import GateFSContracts
import GateFSCore
import GateFSLocal
import GateFSStore
@testable import GateFSEngine

func waitUntil(_ timeout: Duration = .seconds(5), _ condition: () async throws -> Bool) async throws {
    let clock = ContinuousClock()
    let end = clock.now + timeout
    while clock.now < end {
        if try await condition() { return }
        try await Task.sleep(for: .milliseconds(20))
    }
    if try await condition() { return }
    throw GateFSError.timedOut("condition not met within \(timeout)")
}

func makeActor(_ dir: TempDir, clock: ManualClock) async throws -> ProtectionActor {
    let actor = try ProtectionActor(
        stateDirectory: dir.path("state"),
        clock: clock,
        quietPeriod: .milliseconds(50),
        patrolInterval: .seconds(3600)
    )
    try await actor.load()
    return actor
}

func contentsEqual(_ path: String, _ text: String) -> Bool {
    guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)) else { return false }
    return data == Data(text.utf8)
}

private func makePending(_ actor: ProtectionActor, unit: String) async throws -> ChangeSummary? {
    try await actor.pending().first(where: { $0.unit == unit })
}

private func appendByte(to path: String) {
    let fd = path.withCString { open($0, O_WRONLY | O_APPEND | O_NOFOLLOW | O_CLOEXEC) }
    guard fd >= 0 else { return }
    defer { _ = close(fd) }
    var byte: UInt8 = 0x41
    _ = withUnsafeBytes(of: &byte) { buffer in
        write(fd, buffer.baseAddress, 1)
    }
}

// MARK: - Detection and auto revert

@Test func watch_detectsNewFileAfterQuietPeriod() async throws {
    let dir = try TempDir()
    defer { dir.remove() }
    try dir.mkdir("cfg")
    try dir.write("cfg/a.txt", "a")

    let clock = ManualClock(start: t0)
    let actor = try await makeActor(dir, clock: clock)
    _ = try await actor.register(path: dir.path("cfg"), kind: .directory, policy: .manual)
    try await actor.startWatching()

    try dir.write("cfg/new.txt", "new")
    try await waitUntil { try await actor.pending().count == 1 }
    let summary = try #require(try await actor.pending().first)
    #expect(summary.added == 1)

    await actor.stopWatching()
}

@Test func T01_autoRevertRemovesNewSkillAtDeadline() async throws {
    let dir = try TempDir()
    defer { dir.remove() }
    try dir.mkdir("skills")
    try dir.mkdir("skills/old")
    try dir.write("skills/old/SKILL.md", "old")

    let clock = ManualClock(start: t0)
    let actor = try await makeActor(dir, clock: clock)
    _ = try await actor.register(path: dir.path("skills"), kind: .skillsRoot, policy: .autoRevert(seconds: 30))
    try await actor.startWatching()

    try dir.mkdir("skills/demo")
    try dir.write("skills/demo/SKILL.md", "demo skill")
    try dir.write("skills/demo/run.sh", "#!/bin/sh\n", mode: 0o755)
    try dir.mkdir("skills/demo/res")
    try dir.write("skills/demo/res/icon.png", "png")

    try await waitUntil {
        let pending = try await actor.pending()
        return pending.contains { $0.unit == "demo" && $0.added == 3 }
    }

    try await actor.advanceClock(bySeconds: 29)
    try await Task.sleep(for: .milliseconds(200))
    #expect(FileManager.default.fileExists(atPath: dir.path("skills/demo/SKILL.md")))

    try await actor.advanceClock(bySeconds: 1)
    try await waitUntil {
        let history = try await actor.history()
        return history.contains {
            $0.unit == "demo" && $0.state == .reverted && $0.reason == "deadline"
        }
    }
    #expect(!FileManager.default.fileExists(atPath: dir.path("skills/demo")))
    #expect(FileManager.default.fileExists(atPath: dir.path("skills/old/SKILL.md")))

    await actor.stopWatching()
}

@Test func T02_consecutiveEditsKeepFirstDeadline() async throws {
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
    try dir.write("cfg/a.txt", "C")
    try await waitUntil { try await actor.pending().first?.generation == 2 }

    let now = await clock.now()
    #expect(now == t0)
    let summary = try #require(try await actor.pending().first)
    #expect(summary.deadline == t0.addingTimeInterval(30))

    try await actor.advanceClock(bySeconds: 30)
    try await waitUntil {
        let history = try await actor.history()
        return history.contains { $0.state == .reverted && $0.reason == "deadline" }
    }
    #expect(contentsEqual(dir.path("cfg/a.txt"), "A"))

    await actor.stopWatching()
}

@Test func T03_acceptThenEditRestoresAcceptedVersion() async throws {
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
    let first = try #require(try await actor.pending().first)
    let acceptedID = first.id
    try await actor.decide(.accept, expected: first.revision)

    let acceptedHistory = try await actor.history()
    #expect(acceptedHistory.contains { $0.id == acceptedID && $0.state == .accepted })

    try dir.write("cfg/a.txt", "C")
    try await waitUntil {
        let pending = try await actor.pending()
        return pending.count == 1 && pending.first?.id != acceptedID
    }

    try await actor.advanceClock(bySeconds: 30)
    try await waitUntil {
        let history = try await actor.history()
        return history.contains { $0.id != acceptedID && $0.state == .reverted }
    }
    #expect(contentsEqual(dir.path("cfg/a.txt"), "B"))

    await actor.stopWatching()
}

@Test func T04_staleAcceptThrowsRevisionConflict() async throws {
    let dir = try TempDir()
    defer { dir.remove() }
    try dir.mkdir("cfg")
    try dir.write("cfg/a.txt", "A")

    let clock = ManualClock(start: t0)
    let actor = try await makeActor(dir, clock: clock)
    _ = try await actor.register(path: dir.path("cfg"), kind: .directory, policy: .autoRevert(seconds: 30))
    try await actor.startWatching()

    try dir.write("cfg/a.txt", "B")
    try await waitUntil { try await actor.pending().first?.generation == 1 }
    let first = try #require(try await actor.pending().first)
    let stale = Revision(changeID: first.id, generation: 1, manifestDigest: first.candidateDigest)

    try dir.write("cfg/a.txt", "C")
    try await waitUntil { try await actor.pending().first?.generation == 2 }

    do {
        try await actor.decide(.accept, expected: stale)
        Issue.record("expected revisionConflict for stale accept")
    } catch let error as GateFSError {
        guard case .revisionConflict(let expected) = error else {
            Issue.record("expected revisionConflict, got \(error)")
            await actor.stopWatching()
            return
        }
        #expect(expected == stale)
    } catch {
        Issue.record("expected GateFSError, got \(error)")
    }

    #expect(contentsEqual(dir.path("cfg/a.txt"), "C"))
    let pending = try await actor.pending()
    #expect(pending.count == 1)
    #expect(pending.first?.state == .pending)

    await actor.stopWatching()
}

@Test func T05_revertRestoresDeletedSkillWithExecutableBit() async throws {
    let dir = try TempDir()
    defer { dir.remove() }
    try dir.mkdir("skills")
    try dir.mkdir("skills/a")
    try dir.write("skills/a/SKILL.md", "skill body")
    try dir.write("skills/a/run.sh", "#!/bin/sh\n", mode: 0o755)

    let clock = ManualClock(start: t0)
    let actor = try await makeActor(dir, clock: clock)
    _ = try await actor.register(path: dir.path("skills"), kind: .skillsRoot, policy: .autoRevert(seconds: 30))
    try await actor.startWatching()

    try FileManager.default.removeItem(atPath: dir.path("skills/a"))
    try await waitUntil {
        let pending = try await actor.pending()
        return pending.contains { $0.unit == "a" && $0.removed == 2 }
    }

    try await actor.advanceClock(bySeconds: 30)
    try await waitUntil {
        let history = try await actor.history()
        return history.contains { $0.unit == "a" && $0.state == .reverted }
    }
    #expect(contentsEqual(dir.path("skills/a/SKILL.md"), "skill body"))
    let attributes = try PathInspector.attributes(atPath: dir.path("skills/a/run.sh"))
    #expect(attributes.mode & 0o111 != 0)
    #expect(contentsEqual(dir.path("skills/a/run.sh"), "#!/bin/sh\n"))

    await actor.stopWatching()
}

@Test func T06_tempFileReplacementIsOneChangeAndRestoresExactly() async throws {
    let dir = try TempDir()
    defer { dir.remove() }
    try dir.mkdir("cfg")
    let original = "{\n  // keep me\n  \"a\": 1\n}\n"
    try dir.write("cfg/cfg.json", original)

    let clock = ManualClock(start: t0)
    let actor = try await makeActor(dir, clock: clock)
    _ = try await actor.register(path: dir.path("cfg"), kind: .directory, policy: .autoRevert(seconds: 30))
    try await actor.startWatching()

    try dir.write("cfg/.cfg.json.tmp", "{\"a\":2}")
    let source = dir.path("cfg/.cfg.json.tmp")
    let destination = dir.path("cfg/cfg.json")
    guard rename(source, destination) == 0 else {
        throw GateFSError.ioFailure("rename failed: \(String(cString: strerror(errno)))")
    }

    try await waitUntil {
        let pending = try await actor.pending()
        return pending.count == 1 && pending.first?.modified == 1
    }
    let summary = try #require(try await actor.pending().first)
    #expect(summary.modified == 1)
    #expect(summary.added == 0)
    #expect(summary.removed == 0)

    try await actor.advanceClock(bySeconds: 30)
    try await waitUntil {
        let history = try await actor.history()
        return history.contains { $0.state == .reverted && $0.reason == "deadline" }
    }
    #expect(contentsEqual(dir.path("cfg/cfg.json"), original))

    await actor.stopWatching()
}

@Test func T07_twoSkillsDecideIndependently() async throws {
    let dir = try TempDir()
    defer { dir.remove() }
    try dir.mkdir("skills")
    try dir.mkdir("skills/a")
    try dir.mkdir("skills/b")
    try dir.write("skills/a/SKILL.md", "a-original")
    try dir.write("skills/b/SKILL.md", "b-original")

    let clock = ManualClock(start: t0)
    let actor = try await makeActor(dir, clock: clock)
    _ = try await actor.register(path: dir.path("skills"), kind: .skillsRoot, policy: .autoRevert(seconds: 30))
    try await actor.startWatching()

    try dir.write("skills/a/SKILL.md", "a-modified")
    try dir.write("skills/b/SKILL.md", "b-modified")
    try await waitUntil {
        let pending = try await actor.pending()
        return Set(pending.map(\.unit)) == Set(["a", "b"])
    }

    let aChange = try #require(try await makePending(actor, unit: "a"))
    try await actor.decide(.accept, expected: aChange.revision)

    try await actor.advanceClock(bySeconds: 30)
    try await waitUntil {
        let history = try await actor.history()
        return history.contains { $0.unit == "b" && $0.state == .reverted }
    }
    #expect(contentsEqual(dir.path("skills/a/SKILL.md"), "a-modified"))
    #expect(contentsEqual(dir.path("skills/b/SKILL.md"), "b-original"))
    let history = try await actor.history()
    #expect(history.contains { $0.unit == "a" && $0.state == .accepted })

    await actor.stopWatching()
}

@Test func T08_stillWritingAtDeadlineBecomesConflict() async throws {
    let dir = try TempDir()
    defer { dir.remove() }
    try dir.mkdir("cfg")
    try dir.write("cfg/w.txt", "A")

    let clock = ManualClock(start: t0)
    let actor = try await makeActor(dir, clock: clock)
    _ = try await actor.register(path: dir.path("cfg"), kind: .directory, policy: .autoRevert(seconds: 30))
    try await actor.startWatching()

    try dir.write("cfg/w.txt", "B")
    try await waitUntil { try await actor.pending().count == 1 }

    let path = dir.path("cfg/w.txt")
    // A tight write loop keeps the file unstable across the scan / plan / apply windows; a 2ms interval
    // occasionally let the restore win the race and reverted instead of conflicting. It runs on its own
    // thread (see TightLoop) so it cannot park a cooperative-pool thread the actor needs.
    let writer = TightLoop { appendByte(to: path) }
    writer.start()

    try await actor.advanceClock(bySeconds: 30)
    try await waitUntil {
        let history = try await actor.history()
        return history.contains {
            $0.unit == "" && $0.state == .conflict && !($0.reason ?? "").isEmpty
        }
    }
    writer.cancel()

    #expect(!contentsEqual(path, "A"))
    let pending = try await actor.pending()
    let conflicted = try #require(pending.first { $0.state == .conflict })
    #expect(!(conflicted.reason ?? "").isEmpty)
    #expect(conflicted.id == (try await actor.history().first(where: { $0.state == .conflict })?.id))

    await actor.stopWatching()
}

@Test func T10_restartRebuildsPendingDeadline() async throws {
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
        originalID = try #require(try await actor.pending().first?.id)
        await actor.stopWatching()
    }
    let changeID = try #require(originalID)
    await clock.advance(bySeconds: 10)

    let second = try await makeActor(dir, clock: clock)
    let restored = try await second.pending()
    #expect(restored.first?.id == changeID)

    try await second.advanceClock(bySeconds: 21)
    try await waitUntil {
        let history = try await second.history()
        return history.contains {
            $0.id == changeID && $0.state == .reverted && $0.reason == "deadline"
        }
    }
    #expect(contentsEqual(dir.path("cfg/a.txt"), "A"))

    await second.stopWatching()
}

@Test func T15_selfWriteDoesNotOpenSecondChange() async throws {
    let dir = try TempDir()
    defer { dir.remove() }
    try dir.mkdir("skills")
    try dir.mkdir("skills/old")
    try dir.write("skills/old/SKILL.md", "old")

    let clock = ManualClock(start: t0)
    let actor = try await makeActor(dir, clock: clock)
    _ = try await actor.register(path: dir.path("skills"), kind: .skillsRoot, policy: .autoRevert(seconds: 30))
    try await actor.startWatching()

    try dir.mkdir("skills/demo")
    try dir.write("skills/demo/SKILL.md", "demo skill")
    try dir.write("skills/demo/run.sh", "#!/bin/sh\n", mode: 0o755)
    try dir.mkdir("skills/demo/res")
    try dir.write("skills/demo/res/icon.png", "png")
    try await waitUntil {
        let pending = try await actor.pending()
        return pending.contains { $0.unit == "demo" && $0.added == 3 }
    }
    try await actor.advanceClock(bySeconds: 30)
    try await waitUntil {
        let history = try await actor.history()
        return history.contains { $0.unit == "demo" && $0.state == .reverted }
    }

    try await Task.sleep(for: .seconds(1))
    #expect(try await actor.pending().isEmpty)
    let history = try await actor.history()
    let demoChanges = history.filter { $0.unit == "demo" }
    #expect(demoChanges.count == 1)
    #expect(demoChanges.first?.state == .reverted)
    #expect(!history.contains { $0.state == .pending })

    try dir.mkdir("skills/demo")
    try dir.write("skills/demo/new.txt", "external")
    try await waitUntil {
        let pending = try await actor.pending()
        return pending.contains { $0.unit == "demo" }
    }

    await actor.stopWatching()
}

// MARK: - Decisions

@Test func decide_revertRestoresImmediately() async throws {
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
    let summary = try #require(try await actor.pending().first)
    try await actor.decide(.revert, expected: summary.revision)

    #expect(contentsEqual(dir.path("cfg/a.txt"), "A"))
    let history = try await actor.history()
    #expect(history.contains { $0.id == summary.id && $0.state == .reverted && $0.reason == "user" })

    await actor.stopWatching()
}

@Test func decide_revertWithStaleGenerationThrows() async throws {
    let dir = try TempDir()
    defer { dir.remove() }
    try dir.mkdir("cfg")
    try dir.write("cfg/a.txt", "A")

    let clock = ManualClock(start: t0)
    let actor = try await makeActor(dir, clock: clock)
    _ = try await actor.register(path: dir.path("cfg"), kind: .directory, policy: .autoRevert(seconds: 30))
    try await actor.startWatching()

    try dir.write("cfg/a.txt", "B")
    try await waitUntil { try await actor.pending().first?.generation == 1 }
    let first = try #require(try await actor.pending().first)
    let stale = Revision(changeID: first.id, generation: 1, manifestDigest: first.candidateDigest)

    try dir.write("cfg/a.txt", "C")
    try await waitUntil { try await actor.pending().first?.generation == 2 }

    do {
        try await actor.decide(.revert, expected: stale)
        Issue.record("expected revisionConflict for stale revert")
    } catch let error as GateFSError {
        guard case .revisionConflict(let expected) = error else {
            Issue.record("expected revisionConflict, got \(error)")
            await actor.stopWatching()
            return
        }
        #expect(expected == stale)
    } catch {
        Issue.record("expected GateFSError, got \(error)")
    }
    #expect(contentsEqual(dir.path("cfg/a.txt"), "C"))

    await actor.stopWatching()
}

// MARK: - Lifecycle and records

@Test func stopWatching_stopsDetection() async throws {
    let dir = try TempDir()
    defer { dir.remove() }
    try dir.mkdir("cfg")
    try dir.write("cfg/a.txt", "A")

    let clock = ManualClock(start: t0)
    let actor = try await makeActor(dir, clock: clock)
    _ = try await actor.register(path: dir.path("cfg"), kind: .directory, policy: .manual)
    try await actor.startWatching()
    await actor.stopWatching()

    try dir.write("cfg/changed.txt", "changed")
    try await Task.sleep(for: .milliseconds(300))
    #expect(try await actor.pending().isEmpty)
}

@Test func operationsRecordedForRevert() async throws {
    let dir = try TempDir()
    defer { dir.remove() }
    try dir.mkdir("skills")
    try dir.mkdir("skills/old")
    try dir.write("skills/old/SKILL.md", "old")

    let clock = ManualClock(start: t0)
    let actor = try await makeActor(dir, clock: clock)
    _ = try await actor.register(path: dir.path("skills"), kind: .skillsRoot, policy: .autoRevert(seconds: 30))
    try await actor.startWatching()

    try dir.mkdir("skills/demo")
    try dir.write("skills/demo/SKILL.md", "demo skill")
    try dir.write("skills/demo/run.sh", "#!/bin/sh\n", mode: 0o755)
    try dir.mkdir("skills/demo/res")
    try dir.write("skills/demo/res/icon.png", "png")
    try await waitUntil {
        let pending = try await actor.pending()
        return pending.contains { $0.unit == "demo" && $0.added == 3 }
    }
    let changeID = try #require(try await makePending(actor, unit: "demo")?.id)
    try await actor.advanceClock(bySeconds: 30)
    try await waitUntil {
        let history = try await actor.history()
        return history.contains { $0.id == changeID && $0.state == .reverted }
    }
    let history = try await actor.history()
    #expect(history.filter { $0.unit == "demo" }.count == 1)
    await actor.stopWatching()

    let store = try StateStore(directory: URL(fileURLWithPath: dir.path("state")))
    let operations = try store.operations(changeID: changeID)
    #expect(operations.count == 1)
    let operation = try #require(operations.first)
    #expect(operation.action == "revert")
    #expect(operation.result == "applied")
    let plan = try JSONCodec.decoder.decode(RestorePlan.self, from: operation.plan)
    #expect(plan.changeID == changeID)
    #expect(plan.steps.count == 4)
}
