import Darwin
import Foundation
import Synchronization
import Testing
import GateFSContracts
import GateFSCore
import GateFSLocal
import GateFSStore
@testable import GateFSEngine

private func appendTestByte(to path: String) {
    let fd = path.withCString { open($0, O_WRONLY | O_APPEND | O_NOFOLLOW | O_CLOEXEC) }
    guard fd >= 0 else { return }
    defer { _ = close(fd) }
    var byte: UInt8 = 0x41
    _ = withUnsafeBytes(of: &byte) { buffer in
        write(fd, buffer.baseAddress, 1)
    }
}

private func writeBytes(_ dir: TempDir, _ rel: String, _ bytes: [UInt8]) throws {
    try Data(bytes).write(to: URL(fileURLWithPath: dir.path(rel)))
}

/// Clears user flags recursively so block-rule scratch directories can be removed.
private func clearFlags(_ path: String) {
    if let attributes = try? PathInspector.attributes(atPath: path),
       attributes.type == .directory,
       let names = try? PathInspector.childNames(atPath: path)
    {
        for name in names {
            let child = path.hasSuffix("/") ? path + name : path + "/" + name
            clearFlags(child)
        }
    }
    _ = path.withCString { Darwin.chflags($0, 0) }
}

private final class EventLog: Sendable {
    private let events = Mutex<[EngineEvent]>([])

    func append(_ event: EngineEvent) {
        events.withLock { $0.append(event) }
    }

    var all: [EngineEvent] {
        events.withLock { $0 }
    }
}

private func eventStreamCollector(
    _ stream: AsyncStream<EngineEvent>
) -> (Task<Void, Never>, EventLog) {
    let log = EventLog()
    let task = Task {
        for await event in stream {
            log.append(event)
        }
    }
    return (task, log)
}

// MARK: - setPolicy

@Test func setPolicy_autoRevertToManual_clearsDeadlineOnNextChange() async throws {
    let dir = try TempDir()
    defer { dir.remove() }
    try dir.mkdir("cfg")
    try dir.write("cfg/a.txt", "A")

    let clock = ManualClock(start: t0)
    let actor = try await makeActor(dir, clock: clock)
    let registered = try await actor.register(
        path: dir.path("cfg"),
        kind: .directory,
        policy: .autoRevert(seconds: 30)
    )
    let updated = try await actor.setPolicy(ruleID: registered.ruleID, policy: .manual)
    #expect(updated.mode == "manual")

    try await actor.startWatching()
    try dir.write("cfg/a.txt", "B")
    try await waitUntil { try await actor.pending().count == 1 }
    let pending = try #require(try await actor.pending().first)
    #expect(pending.mode == "manual")
    #expect(pending.deadline == nil)

    await actor.stopWatching()
}

@Test func setPolicy_manualToAutoRevert_nextChangeUsesNewDelay() async throws {
    let dir = try TempDir()
    defer { dir.remove() }
    try dir.mkdir("cfg")
    try dir.write("cfg/a.txt", "A")

    let clock = ManualClock(start: t0)
    let actor = try await makeActor(dir, clock: clock)
    let registered = try await actor.register(
        path: dir.path("cfg"),
        kind: .directory,
        policy: .manual
    )
    let updated = try await actor.setPolicy(ruleID: registered.ruleID, policy: .autoRevert(seconds: 10))
    #expect(updated.mode == "auto-revert")

    try await actor.startWatching()
    try dir.write("cfg/a.txt", "B")
    try await waitUntil { try await actor.pending().count == 1 }
    let pending = try #require(try await actor.pending().first)
    #expect(pending.firstSeen == t0)
    #expect(pending.deadline == t0.addingTimeInterval(10))

    await actor.stopWatching()
}

@Test func setPolicy_withPendingChangeThrows() async throws {
    let dir = try TempDir()
    defer { dir.remove() }
    try dir.mkdir("cfg")
    try dir.write("cfg/a.txt", "A")

    let clock = ManualClock(start: t0)
    let actor = try await makeActor(dir, clock: clock)
    let registered = try await actor.register(
        path: dir.path("cfg"),
        kind: .directory,
        policy: .autoRevert(seconds: 30)
    )
    try await actor.startWatching()
    try dir.write("cfg/a.txt", "B")
    try await waitUntil { try await actor.pending().count == 1 }

    do {
        _ = try await actor.setPolicy(ruleID: registered.ruleID, policy: .manual)
        Issue.record("expected invalidArgument while a change is pending")
    } catch let error as GateFSError {
        guard case .invalidArgument(let message) = error else {
            Issue.record("expected invalidArgument, got \(error)")
            await actor.stopWatching()
            return
        }
        #expect(message == "rule has pending changes; accept or revert them first")
    }

    // Turn the pending change into a conflict: stop watching, change the candidate, pass the deadline, wake.
    await actor.stopWatching()
    try dir.write("cfg/a.txt", "C")
    try await actor.advanceClock(bySeconds: 30)
    await actor.handleWake()
    let conflicted = try #require(try await actor.pending().first)
    #expect(conflicted.state == .conflict)

    do {
        _ = try await actor.setPolicy(ruleID: registered.ruleID, policy: .manual)
        Issue.record("expected invalidArgument while a change is in conflict")
    } catch let error as GateFSError {
        guard case .invalidArgument(let message) = error else {
            Issue.record("expected invalidArgument, got \(error)")
            return
        }
        #expect(message == "rule has pending changes; accept or revert them first")
    }
}

@Test func setPolicy_involvingBlockThrowsUnsupported() async throws {
    let dir = try TempDir()
    defer {
        clearFlags(dir.path)
        dir.remove()
    }
    try dir.mkdir("blockcfg")
    try dir.write("blockcfg/a.txt", "A")
    try dir.mkdir("manualcfg")
    try dir.write("manualcfg/b.txt", "B")

    let clock = ManualClock(start: t0)
    let actor = try await makeActor(dir, clock: clock)
    let blockStatus = try await actor.register(
        path: dir.path("blockcfg"),
        kind: .directory,
        policy: .block
    )
    do {
        _ = try await actor.setPolicy(ruleID: blockStatus.ruleID, policy: .manual)
        Issue.record("expected unsupported when switching from block")
    } catch let error as GateFSError {
        guard case .unsupported(let message) = error else {
            Issue.record("expected unsupported, got \(error)")
            return
        }
        #expect(message == "switching to or from block is not supported; remove and re-add the rule")
    }

    let manualStatus = try await actor.register(
        path: dir.path("manualcfg"),
        kind: .directory,
        policy: .manual
    )
    do {
        _ = try await actor.setPolicy(ruleID: manualStatus.ruleID, policy: .block)
        Issue.record("expected unsupported when switching to block")
    } catch let error as GateFSError {
        guard case .unsupported(let message) = error else {
            Issue.record("expected unsupported, got \(error)")
            return
        }
        #expect(message == "switching to or from block is not supported; remove and re-add the rule")
    }
}

@Test func setPolicy_unknownRuleThrows() async throws {
    let dir = try TempDir()
    defer { dir.remove() }

    let clock = ManualClock(start: t0)
    let actor = try await makeActor(dir, clock: clock)
    do {
        _ = try await actor.setPolicy(ruleID: UUID(), policy: .manual)
        Issue.record("expected invalidArgument for an unknown rule")
    } catch let error as GateFSError {
        guard case .invalidArgument(let message) = error else {
            Issue.record("expected invalidArgument, got \(error)")
            return
        }
        #expect(message == "unknown rule")
    }
}

@Test func setPolicy_samePolicyNoop() async throws {
    let dir = try TempDir()
    defer { dir.remove() }
    try dir.mkdir("cfg")
    try dir.write("cfg/a.txt", "A")

    let clock = ManualClock(start: t0)
    let actor = try await makeActor(dir, clock: clock)
    let registered = try await actor.register(
        path: dir.path("cfg"),
        kind: .directory,
        policy: .manual
    )
    let again = try await actor.setPolicy(ruleID: registered.ruleID, policy: .manual)
    #expect(again == registered)

    let events = try await actor.events(ruleID: registered.ruleID, limit: 100)
    #expect(!events.contains { $0.kind == "policy-changed" })
}

// MARK: - Events

@Test func events_changeLifecycle() async throws {
    let dir = try TempDir()
    defer { dir.remove() }
    try dir.mkdir("cfg")
    try dir.write("cfg/a.txt", "A")

    let clock = ManualClock(start: t0)
    let actor = try await makeActor(dir, clock: clock)
    let stream = await actor.events()
    let (collector, log) = eventStreamCollector(stream)

    let registered = try await actor.register(
        path: dir.path("cfg"),
        kind: .directory,
        policy: .manual
    )
    try await actor.startWatching()
    try dir.write("cfg/a.txt", "B")
    try await waitUntil { try await actor.pending().count == 1 }
    let pending = try #require(try await actor.pending().first)
    try await actor.decide(.accept, expected: pending.revision)
    try await Task.sleep(for: .milliseconds(200))

    let events = log.all
    #expect(events.contains(.ruleRegistered(registered.ruleID)))
    #expect(events.contains(.changeOpened(pending.id)))
    #expect(events.contains(.changeClosed(pending.id, state: .accepted)))

    collector.cancel()
    await actor.stopWatching()
    _ = await collector.value
}

@Test func events_conflictEmitsReason() async throws {
    let dir = try TempDir()
    defer { dir.remove() }
    try dir.mkdir("cfg")
    try dir.write("cfg/w.txt", "A")

    let clock = ManualClock(start: t0)
    let actor = try await makeActor(dir, clock: clock)
    let stream = await actor.events()
    let (collector, log) = eventStreamCollector(stream)

    _ = try await actor.register(
        path: dir.path("cfg"),
        kind: .directory,
        policy: .autoRevert(seconds: 30)
    )
    try await actor.startWatching()
    try dir.write("cfg/w.txt", "B")
    try await waitUntil { try await actor.pending().count == 1 }
    let changeID = try #require(try await actor.pending().first?.id)

    let path = dir.path("cfg/w.txt")
    // Tight and non-yielding on purpose; TightLoop keeps it off the cooperative pool.
    let writer = TightLoop { appendTestByte(to: path) }
    writer.start()
    try await actor.advanceClock(bySeconds: 30)
    try await waitUntil {
        try await actor.history().contains {
            $0.unit == "" && $0.state == .conflict && !($0.reason ?? "").isEmpty
        }
    }
    writer.cancel()

    try await waitUntil {
        log.all.contains { event in
            if case .conflict(let id, let reason) = event {
                return id == changeID && !reason.isEmpty
            }
            return false
        }
    }

    collector.cancel()
    await actor.stopWatching()
    _ = await collector.value
}

@Test func events_stopWatchingFinishesStream() async throws {
    let dir = try TempDir()
    defer { dir.remove() }

    let clock = ManualClock(start: t0)
    let actor = try await makeActor(dir, clock: clock)
    let stream = await actor.events()
    let finished = Mutex(false)
    let consumer = Task {
        for await _ in stream {}
        finished.withLock { $0 = true }
    }
    defer { consumer.cancel() }
    try await Task.sleep(for: .milliseconds(50))

    await actor.stopWatching()
    try await waitUntil(.seconds(2)) { finished.withLock { $0 } }
    _ = await consumer.value
    #expect(finished.withLock { $0 })
}

// MARK: - Snapshot

@Test func snapshot_containsStatusPendingRecent() async throws {
    let dir = try TempDir()
    defer { dir.remove() }
    try dir.mkdir("cfg")
    try dir.write("cfg/a.txt", "A")

    let clock = ManualClock(start: t0)
    let actor = try await makeActor(dir, clock: clock)
    let registered = try await actor.register(
        path: dir.path("cfg"),
        kind: .directory,
        policy: .manual
    )

    try dir.write("cfg/a.txt", "B")
    try await actor.reconcile(registered.ruleID)
    let first = try #require(try await actor.pending().first)
    try await actor.decide(.revert, expected: first.revision)

    try dir.write("cfg/a.txt", "C")
    try await actor.reconcile(registered.ruleID)
    let pendingBefore = try await actor.pending()
    #expect(pendingBefore.count == 1)

    let snapshot = try await actor.snapshot()
    #expect(snapshot.generatedAt == t0)
    #expect(snapshot.status.state == "running")
    #expect(snapshot.status.rules.count == 1)
    #expect(snapshot.status.rules.first?.ruleID == registered.ruleID)
    #expect(snapshot.status.rules.first?.mode == "manual")
    #expect(snapshot.status.pendingCount == 1)
    #expect(snapshot.pending.count == 1)
    #expect(snapshot.pending.first?.id == pendingBefore.first?.id)
    #expect(snapshot.pending.first?.state == .pending)
    #expect(snapshot.recent.count == 2)
    #expect(snapshot.recent.contains { $0.id == first.id && $0.state == .reverted })
    #expect(snapshot.recent.contains { $0.id == pendingBefore.first?.id && $0.state == .pending })
}

// MARK: - Text diff

@Test func textDiff_textFiles() async throws {
    let dir = try TempDir()
    defer { dir.remove() }
    try dir.mkdir("cfg")
    try dir.write("cfg/a.txt", "one\ntwo\nthree\n")
    try dir.write("cfg/d.txt", "gone\n")

    let clock = ManualClock(start: t0)
    let actor = try await makeActor(dir, clock: clock)
    _ = try await actor.register(
        path: dir.path("cfg"),
        kind: .directory,
        policy: .manual
    )
    try await actor.startWatching()

    try dir.write("cfg/a.txt", "one\nTWO\nthree\n")
    try dir.write("cfg/n.txt", "new\n")
    try FileManager.default.removeItem(atPath: dir.path("cfg/d.txt"))
    try await waitUntil {
        try await actor.pending().contains {
            $0.unit == "" && $0.modified == 1 && $0.added == 1 && $0.removed == 1
        }
    }
    let changeID = try #require(try await actor.pending().first?.id)

    let result = try await actor.textDiff(changeID: changeID)
    #expect(result.detail.summary.id == changeID)
    #expect(result.files.count == 3)
    #expect(result.files.allSatisfy { !$0.isBinary && !$0.busy })
    #expect(result.files.map(\.relativePath) == ["a.txt", "d.txt", "n.txt"])

    let a = try #require(result.files.first { $0.relativePath == "a.txt" })
    #expect(a.kind == .modified)
    #expect(!a.isDirectory)
    #expect(a.oldSize == 14)
    #expect(a.newSize == 14)
    #expect(a.oldExecutable == false)
    #expect(a.newExecutable == false)
    let aDiff = try #require(a.diff)
    #expect(aDiff.removed == 1)
    #expect(aDiff.added == 1)
    #expect(aDiff.lines.count == 4)
    #expect(aDiff.lines[0].kind == .context)
    #expect(aDiff.lines[0].text == "one")
    #expect(aDiff.lines[0].oldLineNumber == 1)
    #expect(aDiff.lines[0].newLineNumber == 1)
    #expect(aDiff.lines[1].kind == .removed)
    #expect(aDiff.lines[1].text == "two")
    #expect(aDiff.lines[1].oldLineNumber == 2)
    #expect(aDiff.lines[1].newLineNumber == nil)
    #expect(aDiff.lines[2].kind == .added)
    #expect(aDiff.lines[2].text == "TWO")
    #expect(aDiff.lines[2].oldLineNumber == nil)
    #expect(aDiff.lines[2].newLineNumber == 2)
    #expect(aDiff.lines[3].kind == .context)
    #expect(aDiff.lines[3].text == "three")
    #expect(aDiff.lines[3].oldLineNumber == 3)
    #expect(aDiff.lines[3].newLineNumber == 3)

    let n = try #require(result.files.first { $0.relativePath == "n.txt" })
    #expect(n.kind == .added)
    #expect(n.oldSize == nil)
    #expect(n.newSize == 4)
    let nDiff = try #require(n.diff)
    #expect(nDiff.added == 1)
    #expect(nDiff.removed == 0)
    #expect(nDiff.lines.first?.text == "new")

    let d = try #require(result.files.first { $0.relativePath == "d.txt" })
    #expect(d.kind == .removed)
    #expect(d.newSize == nil)
    #expect(d.oldSize == 5)
    let dDiff = try #require(d.diff)
    #expect(dDiff.removed == 1)
    #expect(dDiff.added == 0)
    #expect(dDiff.lines.first?.text == "gone")

    await actor.stopWatching()
}

@Test func textDiff_binaryFile() async throws {
    let dir = try TempDir()
    defer { dir.remove() }
    try dir.mkdir("cfg")
    try dir.write("cfg/a.txt", "A")

    let clock = ManualClock(start: t0)
    let actor = try await makeActor(dir, clock: clock)
    _ = try await actor.register(
        path: dir.path("cfg"),
        kind: .directory,
        policy: .manual
    )
    try await actor.startWatching()

    try writeBytes(dir, "cfg/b.bin", [0x61, 0x00, 0x62])
    try await waitUntil { try await actor.pending().first?.added == 1 }
    let changeID = try #require(try await actor.pending().first?.id)

    let result = try await actor.textDiff(changeID: changeID)
    let binary = try #require(result.files.first { $0.relativePath == "b.bin" })
    #expect(binary.isBinary)
    #expect(binary.diff == nil)
    #expect(binary.newSize == 3)
    #expect(binary.oldSize == nil)
    #expect(!binary.busy)
    #expect(!binary.isDirectory)

    await actor.stopWatching()
}

@Test func textDiff_redactsSecrets() async throws {
    let dir = try TempDir()
    defer { dir.remove() }
    try dir.mkdir("cfg")
    try dir.write("cfg/a.json", "{\n  \"name\": \"demo\"\n}\n")

    let clock = ManualClock(start: t0)
    let actor = try await makeActor(dir, clock: clock)
    _ = try await actor.register(
        path: dir.path("cfg"),
        kind: .directory,
        policy: .manual
    )
    try await actor.startWatching()

    try dir.write("cfg/a.json", "{\n  \"name\": \"demo\",\n  \"api_key\": \"sk-123\"\n}\n")
    try await waitUntil { try await actor.pending().first?.modified == 1 }
    let changeID = try #require(try await actor.pending().first?.id)

    let result = try await actor.textDiff(changeID: changeID)
    let file = try #require(result.files.first { $0.relativePath == "a.json" })
    let diff = try #require(file.diff)
    #expect(diff.lines.allSatisfy { !$0.text.contains("sk-123") })
    let addedTexts = diff.lines.filter { $0.kind == .added }.map(\.text)
    #expect(addedTexts.contains { $0.contains("••••••••") })
    #expect(addedTexts.contains { $0.contains(#""api_key": "••••••••""#) })

    await actor.stopWatching()
}

@Test func textDiff_changedSecretShowsAsRemovedAndAdded() async throws {
    let dir = try TempDir()
    defer { dir.remove() }
    try dir.mkdir("cfg")
    try dir.write("cfg/a.txt", "api_key = \"sk-legit-111\"\nname = \"x\"\n")

    let clock = ManualClock(start: t0)
    let actor = try await makeActor(dir, clock: clock)
    _ = try await actor.register(path: dir.path("cfg"), kind: .directory, policy: .manual)
    try await actor.startWatching()

    try dir.write("cfg/a.txt", "api_key = \"sk-attacker-222\"\nname = \"x\"\n")
    try await waitUntil { try await actor.pending().first?.modified == 1 }
    let changeID = try #require(try await actor.pending().first?.id)

    let result = try await actor.textDiff(changeID: changeID)
    let file = try #require(result.files.first { $0.relativePath == "a.txt" })
    let diff = try #require(file.diff)
    // Compared on the raw lines, so the swap is visible; the output is still redacted.
    #expect(diff.removed == 1)
    #expect(diff.added == 1)
    let removed = try #require(diff.lines.first { $0.kind == .removed })
    #expect(removed.text == "api_key = \"••••••••\"")
    #expect(removed.oldLineNumber == 1)
    let added = try #require(diff.lines.first { $0.kind == .added })
    #expect(added.text == "api_key = \"••••••••\"")
    #expect(added.newLineNumber == 1)
    #expect(diff.lines.allSatisfy { !$0.text.contains("sk-") })
    await actor.stopWatching()
}

@Test func textDiff_directoryEntriesHaveNoDiff() async throws {
    let dir = try TempDir()
    defer { dir.remove() }
    try dir.mkdir("cfg")
    try dir.write("cfg/a.txt", "A")

    let clock = ManualClock(start: t0)
    let actor = try await makeActor(dir, clock: clock)
    _ = try await actor.register(
        path: dir.path("cfg"),
        kind: .directory,
        policy: .manual
    )
    try await actor.startWatching()

    try dir.mkdir("cfg/sub")
    try dir.write("cfg/sub/x.txt", "x")
    try await waitUntil { try await actor.pending().first?.added == 1 }
    let changeID = try #require(try await actor.pending().first?.id)

    let result = try await actor.textDiff(changeID: changeID)
    let dirEntry = try #require(result.files.first { $0.relativePath == "sub" })
    #expect(dirEntry.isDirectory)
    #expect(dirEntry.kind == .added)
    #expect(dirEntry.diff == nil)
    #expect(dirEntry.oldSize == nil)
    #expect(dirEntry.newSize == nil)
    #expect(!dirEntry.busy)

    let fileEntry = try #require(result.files.first { $0.relativePath == "sub/x.txt" })
    #expect(!fileEntry.isDirectory)
    #expect(try #require(fileEntry.diff).added == 1)

    await actor.stopWatching()
}

@Test func textDiff_busyWhenDiskChangedAgain() async throws {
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
    try await actor.startWatching()

    try dir.write("cfg/a.txt", "B")
    try await waitUntil { try await actor.pending().count == 1 }
    let changeID = try #require(try await actor.pending().first?.id)
    await actor.stopWatching()
    try dir.write("cfg/a.txt", "C")

    let result = try await actor.textDiff(changeID: changeID)
    let file = try #require(result.files.first { $0.relativePath == "a.txt" })
    #expect(file.busy)
    #expect(file.diff == nil)
}

@Test func textDiff_revertedChangeUsesArchivedBytes() async throws {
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
    try await actor.startWatching()

    try dir.write("cfg/a.txt", "B")
    try await waitUntil { try await actor.pending().count == 1 }
    let changeID = try #require(try await actor.pending().first?.id)

    try await actor.advanceClock(bySeconds: 30)
    try await waitUntil {
        try await actor.history().contains { $0.id == changeID && $0.state == .reverted }
    }

    let result = try await actor.textDiff(changeID: changeID)
    let file = try #require(result.files.first { $0.relativePath == "a.txt" })
    #expect(!file.busy)
    #expect(!file.isBinary)
    let diff = try #require(file.diff)
    #expect(diff.removed == 1)
    #expect(diff.added == 1)
    #expect(diff.lines.map(\.text) == ["A", "B"])

    await actor.stopWatching()
}

@Test func status_carriesRevertDelayOnlyForAutoRevert() async throws {
    let dir = try TempDir()
    defer { dir.remove() }
    try dir.mkdir("a")
    try dir.mkdir("b")
    let actor = try await makeActor(dir, clock: ManualClock(start: t0))
    let autoStatus = try await actor.register(path: dir.path("a"), kind: .directory, policy: .autoRevert(seconds: 45))
    #expect(autoStatus.revertDelay == 45)
    _ = try await actor.register(path: dir.path("b"), kind: .directory, policy: .manual)
    let status = try await actor.status()
    #expect(status.rules.first { $0.path == dir.path("a") }?.revertDelay == 45)
    #expect(status.rules.first { $0.path == dir.path("b") }?.revertDelay == nil)
}
