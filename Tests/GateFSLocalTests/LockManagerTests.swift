import Darwin
import Foundation
import Testing
import GateFSContracts
@testable import GateFSLocal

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

@Test func plan_file_oneEntryAppliedMaskImmutable() throws {
    let dir = try TempDir()
    defer { cleanup(dir) }
    try dir.write("cfg.json", "{}")

    let plan = try LockManager().plan(ruleID: UUID(), root: dir.path("cfg.json"), kind: .file)
    #expect(plan.entries.count == 1)
    let entry = try #require(plan.entries.first)
    #expect(entry.path == dir.path("cfg.json"))
    #expect(entry.relativePath == "")
    #expect(entry.originalFlags == 0)
    #expect(entry.appliedMask == immutableBit)
}

@Test func plan_directory_rootAndEveryChild() throws {
    let dir = try TempDir()
    defer { cleanup(dir) }
    try dir.mkdir("a")
    try dir.mkdir("a/sub")
    try dir.write("a/x.txt", "x")
    try dir.write("b.txt", "b")

    let plan = try LockManager().plan(ruleID: UUID(), root: dir.path, kind: .directory)
    #expect(plan.entries.map(\.relativePath) == ["", "a", "a/sub", "a/x.txt", "b.txt"])
    #expect(plan.entries.count == 5)
    #expect(plan.entries.allSatisfy { $0.appliedMask == immutableBit })
}

@Test func plan_rejectsSymlink() throws {
    let dir = try TempDir()
    defer { cleanup(dir) }
    try dir.mkdir("root")
    try dir.write("root/target.txt", "t")
    try dir.symlink("root/link", to: "target.txt")

    let error = thrownGateFSError {
        _ = try LockManager().plan(ruleID: UUID(), root: dir.path("root"), kind: .directory)
    }
    guard let error, case .unsupported(let message) = error else {
        Issue.record("expected unsupported, got \(String(describing: error))")
        return
    }
    #expect(message.contains("link"))
}

@Test func plan_rejectsFifo() throws {
    let dir = try TempDir()
    defer { cleanup(dir) }
    try dir.mkdir("root")
    try dir.mkfifo("root/pipe")

    let error = thrownGateFSError {
        _ = try LockManager().plan(ruleID: UUID(), root: dir.path("root"), kind: .directory)
    }
    guard let error, case .unsupported(let message) = error else {
        Issue.record("expected unsupported, got \(String(describing: error))")
        return
    }
    #expect(message.contains("pipe"))
}

@Test func plan_rejectsHardlinkedFile() throws {
    let dir = try TempDir()
    defer { cleanup(dir) }
    try dir.write("outside.txt", "o")
    try dir.mkdir("root")
    try dir.hardLink("outside.txt", as: "root/linked.txt")

    let error = thrownGateFSError {
        _ = try LockManager().plan(ruleID: UUID(), root: dir.path("root"), kind: .directory)
    }
    guard let error, case .unsupported(let message) = error else {
        Issue.record("expected unsupported, got \(String(describing: error))")
        return
    }
    #expect(message.contains("linked.txt"))
}

@Test func plan_alreadyImmutable_appliedMaskZero() throws {
    let dir = try TempDir()
    defer { cleanup(dir) }
    try dir.mkdir("root")
    try dir.write("root/b.txt", "b")
    try setFlags(dir.path("root/b.txt"), immutableBit)

    let plan = try LockManager().plan(ruleID: UUID(), root: dir.path("root"), kind: .directory)
    let entry = try #require(plan.entries.first { $0.relativePath == "b.txt" })
    #expect(entry.appliedMask == 0)
    #expect(entry.originalFlags & immutableBit != 0)
    let rootEntry = try #require(plan.entries.first { $0.relativePath == "" })
    #expect(rootEntry.appliedMask == immutableBit)
}

@Test func apply_setsImmutable_blocksWriteRenameUnlink() throws {
    let dir = try TempDir()
    defer { cleanup(dir) }
    try dir.mkdir("cfg")
    try dir.write("cfg/settings.json", "{\"a\":1}")
    let target = dir.path("cfg/settings.json")

    let manager = LockManager()
    let plan = try manager.plan(ruleID: UUID(), root: target, kind: .file)
    let outcome = try manager.apply(plan)
    #expect(outcome.failed == nil)

    let lockedFlags = try flags(of: target)
    #expect(lockedFlags & immutableBit != 0)
    #expect(writeFails(target))

    try dir.write("cfg/tmp", "new")
    let temp = dir.path("cfg/tmp")
    let renameResult = temp.withCString { source in
        target.withCString { destination in
            Darwin.rename(source, destination)
        }
    }
    let renameErrno = errno
    #expect(renameResult != 0)
    #expect(renameErrno == EPERM)
    _ = temp.withCString { Darwin.unlink($0) }

    let unlinkResult = target.withCString { Darwin.unlink($0) }
    let unlinkErrno = errno
    #expect(unlinkResult != 0)
    #expect(unlinkErrno == EPERM)
    #expect(try Data(contentsOf: URL(fileURLWithPath: target)) == Data("{\"a\":1}".utf8))
}

@Test func apply_preservesUserFlags_releaseRestoresThem() throws {
    let dir = try TempDir()
    defer { cleanup(dir) }
    try dir.mkdir("root")
    try dir.write("root/b.txt", "b")
    let file = dir.path("root/b.txt")
    try setFlags(file, nodumpBit)

    let manager = LockManager()
    let plan = try manager.plan(ruleID: UUID(), root: dir.path("root"), kind: .directory)
    _ = try manager.apply(plan)
    #expect(try flags(of: file) == nodumpBit | immutableBit)

    _ = try manager.release(plan)
    #expect(try flags(of: file) == nodumpBit)
    #expect(try flags(of: dir.path("root")) == 0)
}

@Test func apply_skipsAlreadyLocked_releaseLeavesIt() throws {
    let dir = try TempDir()
    defer { cleanup(dir) }
    try dir.mkdir("root")
    try dir.write("root/b.txt", "b")
    let file = dir.path("root/b.txt")
    try setFlags(file, immutableBit)

    let manager = LockManager()
    let plan = try manager.plan(ruleID: UUID(), root: dir.path("root"), kind: .directory)
    var callbacks: [(String, Bool)] = []
    let outcome = try manager.apply(plan) { entry, applied in
        callbacks.append((entry.relativePath, applied))
    }
    #expect(callbacks.contains { $0.0 == "b.txt" && $0.1 == false })
    #expect(!outcome.applied.contains { $0.relativePath == "b.txt" })
    #expect(try flags(of: file) & immutableBit != 0)

    let released = try manager.release(plan)
    #expect(released.skipped.contains { $0.relativePath == "b.txt" })
    #expect(try flags(of: file) & immutableBit != 0)
}

@Test func apply_partialFailureRollsBack() throws {
    let dir = try TempDir()
    defer { cleanup(dir) }
    try dir.mkdir("root")
    try dir.mkdir("root/a")
    try dir.write("root/a/x.txt", "x")
    try dir.write("root/b.txt", "b")

    var manager = LockManager()
    manager.failingPath = dir.path("root/a/x.txt")
    let plan = try manager.plan(ruleID: UUID(), root: dir.path("root"), kind: .directory)
    let outcome = try manager.apply(plan)

    let failed = try #require(outcome.failed)
    #expect(failed.entry.relativePath == "a/x.txt")
    let rolledBack = Set(outcome.rolledBack.map(\.relativePath))
    #expect(rolledBack.contains(""))
    #expect(rolledBack.contains("a"))
    #expect(outcome.rollbackFailures.isEmpty)
    #expect(try flags(of: dir.path("root")) == 0)
    #expect(try flags(of: dir.path("root/a")) == 0)
    #expect(!writeFails(dir.path("root/b.txt")))
}

@Test func release_skipsReplacedIdentity() throws {
    let dir = try TempDir()
    defer { cleanup(dir) }
    try dir.mkdir("cfg")
    try dir.write("cfg/b.txt", "old")
    let file = dir.path("cfg/b.txt")

    let manager = LockManager()
    let plan = try manager.plan(ruleID: UUID(), root: file, kind: .file)
    _ = try manager.apply(plan)
    let originalIdentity = try PathInspector.attributes(atPath: file).identity

    try setFlags(file, 0)
    _ = file.withCString { Darwin.unlink($0) }
    try dir.write("cfg/b.txt", "new")
    let newIdentity = try PathInspector.attributes(atPath: file).identity
    #expect(newIdentity != originalIdentity)

    let outcome = try manager.release(plan)
    #expect(outcome.skipped.contains { $0.path == file })
    #expect(outcome.released.isEmpty)
    #expect(try flags(of: file) == 0)
}

@Test func verify_detectsClearedFlag_identityChanged_missing() throws {
    let dir = try TempDir()
    defer { cleanup(dir) }
    try dir.mkdir("root")
    try dir.write("root/a.txt", "a")
    try dir.write("root/b.txt", "b")
    try dir.write("root/c.txt", "c")

    let manager = LockManager()
    let plan = try manager.plan(ruleID: UUID(), root: dir.path("root"), kind: .directory)
    _ = try manager.apply(plan)

    try setFlags(dir.path("root/a.txt"), 0)
    try setFlags(dir.path("root/b.txt"), 0)
    try setFlags(dir.path("root/c.txt"), 0)
    try setFlags(dir.path("root"), 0)
    let b = dir.path("root/b.txt")
    _ = b.withCString { Darwin.unlink($0) }
    try dir.write("root/b.txt", "new")
    let c = dir.path("root/c.txt")
    _ = c.withCString { Darwin.unlink($0) }

    let drifts = manager.verify(plan)
    let byPath = Dictionary(uniqueKeysWithValues: drifts.map { ($0.entry.relativePath, $0.kind) })
    #expect(byPath["a.txt"] == .flagCleared)
    #expect(byPath["b.txt"] == .identityChanged)
    #expect(byPath["c.txt"] == .missing)
}

@Test func directoryLockAlone_doesNotStopChildWrites_perEntryDoes() throws {
    let dir = try TempDir()
    defer { cleanup(dir) }
    try dir.mkdir("dir")
    try dir.write("dir/f.txt", "orig")
    let directory = dir.path("dir")
    let file = dir.path("dir/f.txt")

    try setFlags(directory, immutableBit)
    #expect(!writeFails(file))
    try setFlags(directory, 0)

    let manager = LockManager()
    let plan = try manager.plan(ruleID: UUID(), root: directory, kind: .directory)
    _ = try manager.apply(plan)
    #expect(writeFails(file))
}

@Test func knownGap_handleOpenedBeforeLockStaysWritable() throws {
    let dir = try TempDir()
    defer { cleanup(dir) }
    try dir.write("f.txt", "orig")
    let file = dir.path("f.txt")

    let fd = file.withCString { open($0, O_WRONLY) }
    guard fd >= 0 else {
        Issue.record("open for writing failed: \(String(cString: strerror(errno)))")
        return
    }
    defer { _ = close(fd) }

    let manager = LockManager()
    let plan = try manager.plan(ruleID: UUID(), root: file, kind: .file)
    _ = try manager.apply(plan)

    let written = "x".withCString { Darwin.write(fd, $0, 1) }
    #expect(written == 1)
}
