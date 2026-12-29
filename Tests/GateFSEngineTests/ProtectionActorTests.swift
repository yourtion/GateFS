import Foundation
import Testing
import GateFSContracts
import GateFSCore
import GateFSStore
@testable import GateFSEngine

let t0 = Date(timeIntervalSince1970: 1_700_000_000)

func makeEngine(
    state: String,
    clock: ManualClock = ManualClock(start: t0)
) async throws -> ProtectionActor {
    let actor = try ProtectionActor(stateDirectory: state, clock: clock)
    try await actor.load()
    return actor
}

@Test func methodsBeforeLoadThrow() async throws {
    let dir = try TempDir()
    defer { dir.remove() }

    let actor = try ProtectionActor(stateDirectory: dir.path("state"), clock: ManualClock(start: t0))
    do {
        _ = try await actor.status()
        Issue.record("expected serviceUnavailable before load")
    } catch let error as GateFSError {
        guard case .serviceUnavailable(let message) = error else {
            Issue.record("expected serviceUnavailable, got \(error)")
            return
        }
        #expect(message == "engine not loaded")
    } catch {
        Issue.record("expected GateFSError, got \(error)")
    }
}

@Test func registerDirectoryRule_buildsBaseline() async throws {
    let dir = try TempDir()
    defer { dir.remove() }
    try dir.mkdir("cfg")
    try dir.write("cfg/a.json", "{\"a\":1}")
    try dir.write("cfg/b.txt", "b")
    let state = dir.path("state")

    let engine = try await makeEngine(state: state)
    let ruleStatus = try await engine.register(
        path: dir.path("cfg"),
        kind: .directory,
        policy: .manual
    )
    #expect(ruleStatus.health == .running)
    #expect(ruleStatus.unitCount == 1)
    #expect(ruleStatus.pendingCount == 0)

    let status = try await engine.status()
    #expect(status.rules.count == 1)
    #expect(status.schemaVersion == 1)
    #expect(status.state == "running")

    let store = try StateStore(directory: URL(fileURLWithPath: state))
    let rules = try store.rules()
    #expect(rules.count == 1)
    let units = try store.units(ruleID: ruleStatus.ruleID)
    #expect(units.first?.relativePath == "")
    let baselineDigest = try #require(units.first?.baselineDigest)
    let manifest = try #require(try store.manifest(digest: baselineDigest))
    #expect(manifest.entries.filter { $0.kind == .file }.count == 2)
    let aEntry = try #require(manifest.entry(at: "a.json"))
    #expect(store.content.exists(aEntry.digest))
}

@Test func registerFileRule_singleEntryBaseline() async throws {
    let dir = try TempDir()
    defer { dir.remove() }
    try dir.write("cfg.json", "{\"a\":1}")
    let state = dir.path("state")

    let engine = try await makeEngine(state: state)
    let ruleStatus = try await engine.register(
        path: dir.path("cfg.json"),
        kind: .file,
        policy: .manual
    )
    #expect(ruleStatus.unitCount == 1)

    let store = try StateStore(directory: URL(fileURLWithPath: state))
    let units = try store.units(ruleID: ruleStatus.ruleID)
    let unit = try #require(units.first)
    #expect(unit.relativePath == "")
    let manifest = try #require(try store.manifest(digest: unit.baselineDigest))
    #expect(manifest.entries.count == 1)
    #expect(manifest.entries.first?.relativePath == "cfg.json")
    #expect(manifest.entries.first?.kind == .file)
}

@Test func registerSkillsRoot_eachChildIsUnit() async throws {
    let dir = try TempDir()
    defer { dir.remove() }
    try dir.mkdir("skills")
    try dir.mkdir("skills/a")
    try dir.mkdir("skills/b")
    try dir.write("skills/a/SKILL.md", "a")
    try dir.write("skills/b/SKILL.md", "b")
    try dir.write("skills/loose.md", "loose")
    let state = dir.path("state")

    let engine = try await makeEngine(state: state)
    let ruleStatus = try await engine.register(
        path: dir.path("skills"),
        kind: .skillsRoot,
        policy: .manual
    )
    #expect(ruleStatus.unitCount == 3)
    #expect(ruleStatus.health == .running)
}

@Test func registerSkillsRoot_skipsSymlinkChild() async throws {
    let dir = try TempDir()
    defer { dir.remove() }
    try dir.mkdir("skills")
    try dir.mkdir("skills/a")
    try dir.mkdir("skills/b")
    try dir.write("skills/a/SKILL.md", "a")
    try dir.write("skills/b/SKILL.md", "b")
    try dir.write("skills/loose.md", "loose")
    try dir.symlink("skills/link", to: "a")
    let state = dir.path("state")

    let engine = try await makeEngine(state: state)
    let ruleStatus = try await engine.register(
        path: dir.path("skills"),
        kind: .skillsRoot,
        policy: .manual
    )
    #expect(ruleStatus.unitCount == 3)
    #expect(ruleStatus.reasons.contains("skipped symbolic link child: link"))
}

@Test func registerDuplicatePathThrows() async throws {
    let dir = try TempDir()
    defer { dir.remove() }
    try dir.mkdir("cfg")
    try dir.write("cfg/a.txt", "a")
    let state = dir.path("state")

    let engine = try await makeEngine(state: state)
    _ = try await engine.register(path: dir.path("cfg"), kind: .directory, policy: .manual)
    do {
        _ = try await engine.register(path: dir.path("cfg"), kind: .directory, policy: .manual)
        Issue.record("expected invalidArgument for duplicate path")
    } catch let error as GateFSError {
        guard case .invalidArgument(let message) = error else {
            Issue.record("expected invalidArgument, got \(error)")
            return
        }
        #expect(message.contains("already managed"))
    } catch {
        Issue.record("expected GateFSError, got \(error)")
    }
}

@Test func registerOverlappingPathThrows() async throws {
    let dir = try TempDir()
    defer { dir.remove() }
    try dir.mkdir("cfg")
    try dir.mkdir("cfg/sub")
    try dir.write("cfg/sub/a.txt", "a")
    let state = dir.path("state")

    let engine = try await makeEngine(state: state)
    let subStatus = try await engine.register(
        path: dir.path("cfg/sub"),
        kind: .directory,
        policy: .manual
    )
    do {
        _ = try await engine.register(path: dir.path("cfg"), kind: .directory, policy: .manual)
        Issue.record("expected invalidArgument for overlapping parent")
    } catch let error as GateFSError {
        guard case .invalidArgument(let message) = error else {
            Issue.record("expected invalidArgument, got \(error)")
            return
        }
        #expect(message.contains("overlaps"))
    } catch {
        Issue.record("expected GateFSError, got \(error)")
    }

    try await engine.remove(ruleID: subStatus.ruleID)
    _ = try await engine.register(path: dir.path("cfg"), kind: .directory, policy: .manual)
    do {
        _ = try await engine.register(path: dir.path("cfg/sub"), kind: .directory, policy: .manual)
        Issue.record("expected invalidArgument for overlapping child")
    } catch let error as GateFSError {
        guard case .invalidArgument(let message) = error else {
            Issue.record("expected invalidArgument, got \(error)")
            return
        }
        #expect(message.contains("overlaps"))
    } catch {
        Issue.record("expected GateFSError, got \(error)")
    }
}

@Test func registerSymlinkPathThrowsUnsupported() async throws {
    let dir = try TempDir()
    defer { dir.remove() }
    try dir.mkdir("cfg")
    try dir.symlink("link", to: "cfg")
    let state = dir.path("state")

    let engine = try await makeEngine(state: state)
    do {
        _ = try await engine.register(path: dir.path("link"), kind: .directory, policy: .manual)
        Issue.record("expected unsupported for symlink path")
    } catch let error as GateFSError {
        guard case .unsupported = error else {
            Issue.record("expected unsupported, got \(error)")
            return
        }
    } catch {
        Issue.record("expected GateFSError, got \(error)")
    }
}

@Test func registerBlockPolicyThrowsUnsupported() async throws {
    let dir = try TempDir()
    defer { dir.remove() }
    try dir.mkdir("cfg")
    try dir.write("cfg/a.txt", "a")
    let state = dir.path("state")

    let engine = try await makeEngine(state: state)
    do {
        _ = try await engine.register(path: dir.path("cfg"), kind: .directory, policy: .block)
        Issue.record("expected unsupported for block policy")
    } catch let error as GateFSError {
        guard case .unsupported(let message) = error else {
            Issue.record("expected unsupported, got \(error)")
            return
        }
        #expect(message == "block policy is not available yet")
    } catch {
        Issue.record("expected GateFSError, got \(error)")
    }
}

@Test func reconcileDetectsModification() async throws {
    let dir = try TempDir()
    defer { dir.remove() }
    try dir.mkdir("cfg")
    try dir.write("cfg/a.json", "{\"a\":1}")
    try dir.write("cfg/b.txt", "b")
    let state = dir.path("state")

    let engine = try await makeEngine(state: state)
    let ruleStatus = try await engine.register(
        path: dir.path("cfg"),
        kind: .directory,
        policy: .manual
    )
    try dir.write("cfg/a.json", "{\"a\":2}")
    try await engine.reconcile(ruleStatus.ruleID)

    let pending = try await engine.pending()
    #expect(pending.count == 1)
    let summary = try #require(pending.first)
    #expect(summary.unit == "")
    #expect(summary.state == .pending)
    #expect(summary.generation == 1)
    #expect(summary.modified == 1)
    #expect(summary.added == 0)
    #expect(summary.removed == 0)
    #expect(summary.deadline == nil)
    #expect(summary.mode == "manual")
}

@Test func reconcileMergesConsecutiveEdits() async throws {
    let dir = try TempDir()
    defer { dir.remove() }
    try dir.mkdir("cfg")
    try dir.write("cfg/a.json", "{\"a\":1}")
    let state = dir.path("state")

    let engine = try await makeEngine(state: state)
    let ruleStatus = try await engine.register(
        path: dir.path("cfg"),
        kind: .directory,
        policy: .manual
    )
    try dir.write("cfg/a.json", "{\"a\":2}")
    try await engine.reconcile(ruleStatus.ruleID)
    let first = try #require(try await engine.pending().first)

    try dir.write("cfg/a.json", "{\"a\":3}")
    try await engine.reconcile(ruleStatus.ruleID)
    let pending = try await engine.pending()
    #expect(pending.count == 1)
    let second = try #require(pending.first)
    #expect(second.id == first.id)
    #expect(second.generation == 2)
    #expect(second.modified == 1)
}

@Test func reconcileDetectsNewSkill() async throws {
    let dir = try TempDir()
    defer { dir.remove() }
    try dir.mkdir("skills")
    try dir.mkdir("skills/a")
    try dir.write("skills/a/SKILL.md", "a")
    let state = dir.path("state")

    let engine = try await makeEngine(state: state)
    let ruleStatus = try await engine.register(
        path: dir.path("skills"),
        kind: .skillsRoot,
        policy: .autoRevert(seconds: 30)
    )
    try dir.mkdir("skills/new")
    try dir.mkdir("skills/new/res")
    try dir.write("skills/new/SKILL.md", "new skill")
    try dir.write("skills/new/run.sh", "#!/bin/sh\n", mode: 0o755)
    try dir.write("skills/new/res/icon.png", "png")
    try await engine.reconcile(ruleStatus.ruleID)

    let pending = try await engine.pending()
    #expect(pending.count == 1)
    let summary = try #require(pending.first)
    #expect(summary.unit == "new")
    #expect(summary.added == 3)
    #expect(summary.firstSeen == t0)
    #expect(summary.deadline == t0.addingTimeInterval(30))

    let detail = try await engine.detail(changeID: summary.id)
    let addedFiles = detail.changes.filter { $0.kind == .added && !$0.isDirectory }
    #expect(addedFiles.count == 3)
    let resDirectory = try #require(detail.changes.first { $0.relativePath == "res" })
    #expect(resDirectory.isDirectory)
    #expect(resDirectory.kind == .added)
    #expect(detail.unitPath == dir.path("skills/new"))
}

@Test func reconcileDetectsDeletedSkill() async throws {
    let dir = try TempDir()
    defer { dir.remove() }
    try dir.mkdir("skills")
    try dir.mkdir("skills/a")
    try dir.mkdir("skills/b")
    try dir.write("skills/a/SKILL.md", "a")
    try dir.write("skills/b/SKILL.md", "b")
    let state = dir.path("state")

    let engine = try await makeEngine(state: state)
    let ruleStatus = try await engine.register(
        path: dir.path("skills"),
        kind: .skillsRoot,
        policy: .manual
    )
    try FileManager.default.removeItem(atPath: dir.path("skills/a"))
    try await engine.reconcile(ruleStatus.ruleID)

    let pending = try await engine.pending()
    #expect(pending.count == 1)
    let summary = try #require(pending.first)
    #expect(summary.unit == "a")
    #expect(summary.removed == 1)
    #expect(summary.added == 0)
}

@Test func reconcileExternalRevertClosesChange() async throws {
    let dir = try TempDir()
    defer { dir.remove() }
    try dir.mkdir("cfg")
    try dir.write("cfg/a.txt", "original")
    let state = dir.path("state")

    let engine = try await makeEngine(state: state)
    let ruleStatus = try await engine.register(
        path: dir.path("cfg"),
        kind: .directory,
        policy: .manual
    )
    try dir.write("cfg/a.txt", "modified")
    try await engine.reconcile(ruleStatus.ruleID)
    let opened = try await engine.pending()
    #expect(opened.count == 1)

    try dir.write("cfg/a.txt", "original")
    try await engine.reconcile(ruleStatus.ruleID)
    let closed = try await engine.pending()
    #expect(closed.isEmpty)
}

@Test func reconcileRootReplacedDegrades() async throws {
    let dir = try TempDir()
    defer { dir.remove() }
    try dir.mkdir("cfg")
    try dir.write("cfg/a.txt", "a")
    let state = dir.path("state")

    let engine = try await makeEngine(state: state)
    let ruleStatus = try await engine.register(
        path: dir.path("cfg"),
        kind: .directory,
        policy: .manual
    )
    try FileManager.default.moveItem(atPath: dir.path("cfg"), toPath: dir.path("cfg-old"))
    try dir.mkdir("cfg")
    try await engine.reconcile(ruleStatus.ruleID)

    let status = try await engine.status()
    let rule = try #require(status.rules.first)
    #expect(rule.health == .degraded)
    #expect(rule.reasons.contains { $0.contains("root replaced") })
    let pending = try await engine.pending()
    #expect(pending.isEmpty)
}

@Test func removeWithPendingThrows() async throws {
    let dir = try TempDir()
    defer { dir.remove() }
    try dir.mkdir("cfg")
    try dir.write("cfg/a.txt", "original")
    let state = dir.path("state")

    let engine = try await makeEngine(state: state)
    let ruleStatus = try await engine.register(
        path: dir.path("cfg"),
        kind: .directory,
        policy: .manual
    )
    try dir.write("cfg/a.txt", "modified")
    try await engine.reconcile(ruleStatus.ruleID)

    do {
        try await engine.remove(ruleID: ruleStatus.ruleID)
        Issue.record("expected invalidArgument while pending")
    } catch let error as GateFSError {
        guard case .invalidArgument(let message) = error else {
            Issue.record("expected invalidArgument, got \(error)")
            return
        }
        #expect(message.contains("pending changes"))
    } catch {
        Issue.record("expected GateFSError, got \(error)")
    }

    try dir.write("cfg/a.txt", "original")
    try await engine.reconcile(ruleStatus.ruleID)
    let pending = try await engine.pending()
    #expect(pending.isEmpty)

    try await engine.remove(ruleID: ruleStatus.ruleID)
    let status = try await engine.status()
    #expect(status.rules.isEmpty)

    let store = try StateStore(directory: URL(fileURLWithPath: state))
    #expect(try store.rules().isEmpty)
}

@Test func loadRebuildsPendingState() async throws {
    let dir = try TempDir()
    defer { dir.remove() }
    try dir.mkdir("cfg")
    try dir.write("cfg/a.txt", "one")
    let state = dir.path("state")

    func firstRun() async throws -> (ruleID: UUID, changeID: UUID) {
        let engine = try await makeEngine(state: state, clock: ManualClock(start: t0))
        let ruleStatus = try await engine.register(
            path: dir.path("cfg"),
            kind: .directory,
            policy: .manual
        )
        try dir.write("cfg/a.txt", "two")
        try await engine.reconcile(ruleStatus.ruleID)
        let pending = try await engine.pending()
        let changeID = try #require(pending.first?.id)
        return (ruleStatus.ruleID, changeID)
    }
    let (ruleID, changeID) = try await firstRun()

    let secondClock = ManualClock(start: t0.addingTimeInterval(100))
    let engine = try await makeEngine(state: state, clock: secondClock)
    let restoredPending = try await engine.pending()
    let restored = try #require(restoredPending.first)
    #expect(restored.id == changeID)
    #expect(restored.generation == 1)

    try dir.write("cfg/a.txt", "three")
    try await engine.reconcile(ruleID)
    let mergedPending = try await engine.pending()
    let merged = try #require(mergedPending.first)
    #expect(merged.id == changeID)
    #expect(merged.generation == 2)
}

@Test func advanceClockOnManualClock() async throws {
    let dir = try TempDir()
    defer { dir.remove() }
    let state = dir.path("state")
    let clock = ManualClock(start: t0)

    let engine = try await makeEngine(state: state, clock: clock)
    try await engine.advanceClock(bySeconds: 30)
    let now = await clock.now()
    #expect(now == t0.addingTimeInterval(30))

    let systemEngine = try ProtectionActor(
        stateDirectory: dir.path("state-system"),
        clock: SystemClock()
    )
    try await systemEngine.load()
    do {
        try await systemEngine.advanceClock(bySeconds: 1)
        Issue.record("expected unsupported for SystemClock")
    } catch let error as GateFSError {
        guard case .unsupported(let message) = error else {
            Issue.record("expected unsupported, got \(error)")
            return
        }
        #expect(message == "clock is not adjustable")
    } catch {
        Issue.record("expected GateFSError, got \(error)")
    }
}

@Test func unknownChangeDetailThrows() async throws {
    let dir = try TempDir()
    defer { dir.remove() }
    let engine = try await makeEngine(state: dir.path("state"))
    do {
        _ = try await engine.detail(changeID: UUID())
        Issue.record("expected invalidArgument for unknown change")
    } catch let error as GateFSError {
        guard case .invalidArgument(let message) = error else {
            Issue.record("expected invalidArgument, got \(error)")
            return
        }
        #expect(message.contains("unknown change"))
    } catch {
        Issue.record("expected GateFSError, got \(error)")
    }
}
