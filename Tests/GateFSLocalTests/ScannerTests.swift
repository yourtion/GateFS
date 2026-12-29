import Foundation
import Testing
import GateFSContracts
@testable import GateFSLocal

@Test func emptyDirectoryYieldsEmptyManifest() throws {
    let dir = try TempDir()
    defer { dir.remove() }

    let manifest = try Scanner().scanDirectory(root: dir.path)
    #expect(manifest.entries.isEmpty)
    #expect(manifest.digest == Manifest.empty.digest)
}

@Test func nestedTreeIsSortedWithDigestAndExecutable() throws {
    let dir = try TempDir()
    defer { dir.remove() }
    try dir.mkdir("a")
    try dir.write("a/x.txt", "x")
    try dir.write("b.txt", "b")
    try dir.write("script.sh", "#!/bin/sh\n", mode: 0o755)
    try dir.mkdir("empty")

    let manifest = try Scanner().scanDirectory(root: dir.path)
    #expect(manifest.entries.map(\.relativePath) == ["a", "a/x.txt", "b.txt", "empty", "script.sh"])

    let a = try #require(manifest.entry(at: "a"))
    #expect(a.kind == .directory)
    #expect(a.digest == "")
    #expect(a.executable == false)

    let empty = try #require(manifest.entry(at: "empty"))
    #expect(empty.kind == .directory)
    #expect(empty.digest == "")
    #expect(empty.executable == false)

    let script = try #require(manifest.entry(at: "script.sh"))
    #expect(script.kind == .file)
    #expect(script.executable == true)

    let b = try #require(manifest.entry(at: "b.txt"))
    #expect(b.kind == .file)
    #expect(b.size == 1)
    #expect(b.digest == Digesting.sha256Hex(Data("b".utf8)))

    let x = try #require(manifest.entry(at: "a/x.txt"))
    #expect(x.kind == .file)
    #expect(x.digest == Digesting.sha256Hex(Data("x".utf8)))
}

@Test func symlinkInsideThrowsUnsupported() throws {
    let dir = try TempDir()
    defer { dir.remove() }
    try dir.write("a.txt", "a")
    try dir.symlink("link", to: "a.txt")

    let error = thrownGateFSError {
        _ = try Scanner().scanDirectory(root: dir.path)
    }
    guard let error, case .unsupported(let message) = error else {
        Issue.record("expected unsupported, got \(String(describing: error))")
        return
    }
    #expect(message.contains("symbolic link"))
}

@Test func hardLinkedFileThrowsUnsupported() throws {
    let dir = try TempDir()
    defer { dir.remove() }
    try dir.write("a.txt", "a")
    try dir.hardLink("a.txt", as: "b.txt")

    let error = thrownGateFSError {
        _ = try Scanner().scanDirectory(root: dir.path)
    }
    guard let error, case .unsupported(let message) = error else {
        Issue.record("expected unsupported, got \(String(describing: error))")
        return
    }
    #expect(message.contains("hard links"))
}

@Test func fifoThrowsUnsupported() throws {
    let dir = try TempDir()
    defer { dir.remove() }
    try dir.mkfifo("pipe")

    let error = thrownGateFSError {
        _ = try Scanner().scanDirectory(root: dir.path)
    }
    guard let error, case .unsupported(let message) = error else {
        Issue.record("expected unsupported, got \(String(describing: error))")
        return
    }
    #expect(message.contains("special file"))
}

@Test func missingRootThrowsIOFailure() throws {
    let dir = try TempDir()
    defer { dir.remove() }

    let error = thrownGateFSError {
        _ = try Scanner().scanDirectory(root: dir.path("missing"))
    }
    guard let error, case .ioFailure = error else {
        Issue.record("expected ioFailure, got \(String(describing: error))")
        return
    }
}

@Test func fileAsRootThrowsIOFailure() throws {
    let dir = try TempDir()
    defer { dir.remove() }
    try dir.write("file.txt", "x")

    let error = thrownGateFSError {
        _ = try Scanner().scanDirectory(root: dir.path("file.txt"))
    }
    guard let error, case .ioFailure = error else {
        Issue.record("expected ioFailure, got \(String(describing: error))")
        return
    }
}

@Test func childrenListsTypesWithoutFollowingLinks() throws {
    let dir = try TempDir()
    defer { dir.remove() }
    try dir.write("a.txt", "a")
    try dir.mkdir("sub")
    try dir.symlink("link", to: "a.txt")

    let children = try Scanner().children(of: dir.path)
    #expect(children.count == 3)
    let byName = Dictionary(uniqueKeysWithValues: children.map { ($0.name, $0.type) })
    #expect(byName["a.txt"] == .file)
    #expect(byName["sub"] == .directory)
    #expect(byName["link"] == .symlink)
}

@Test func scanFileSingleEntryWithBasename() throws {
    let dir = try TempDir()
    defer { dir.remove() }
    let text = "{\"name\":\"gatefs\"}\n"
    try dir.write("cfg.json", text)
    let filePath = dir.path("cfg.json")

    let manifest = try Scanner().scanFile(filePath)
    #expect(manifest.entries.count == 1)
    let entry = try #require(manifest.entries.first)
    #expect(entry.relativePath == "cfg.json")
    #expect(entry.kind == .file)
    #expect(entry.digest == Digesting.sha256Hex(Data(text.utf8)))
    #expect(entry.size == text.utf8.count)

    try dir.symlink("cfg-link.json", to: "cfg.json")
    let error = thrownGateFSError {
        _ = try Scanner().scanFile(dir.path("cfg-link.json"))
    }
    guard let error, case .unsupported(let message) = error else {
        Issue.record("expected unsupported, got \(String(describing: error))")
        return
    }
    #expect(message.contains("symbolic link"))
}

@Test func scanRecordsFileModeBits() throws {
    let dir = try TempDir()
    defer { dir.remove() }
    try dir.write("a.txt", "A", mode: 0o600)
    try dir.write("b.sh", "#!/bin/sh\n", mode: 0o755)
    let manifest = try Scanner().scanDirectory(root: dir.path)
    #expect(manifest.entry(at: "a.txt")?.mode == 0o600)
    #expect(manifest.entry(at: "b.sh")?.mode == 0o755)
    let single = try Scanner().scanFile(dir.path("a.txt"))
    #expect(single.entry(at: "a.txt")?.mode == 0o600)
}
