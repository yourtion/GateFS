import Foundation
import Testing
import GateFSContracts
@testable import GateFSLocal

@Test func attributesOfFile() throws {
    let dir = try TempDir()
    defer { dir.remove() }
    try dir.write("a.txt", "hello")

    let attributes = try PathInspector.attributes(atPath: dir.path("a.txt"))
    #expect(attributes.type == .file)
    #expect(attributes.size == 5)
    #expect(attributes.executable == false)
    #expect(attributes.mode == 0o644)
    #expect(attributes.linkCount == 1)
    #expect(!attributes.volume.isEmpty)
}

@Test func attributesFollowNoLinks() throws {
    let dir = try TempDir()
    defer { dir.remove() }
    try dir.write("target.txt", "x")
    try dir.symlink("link", to: "target.txt")

    let attributes = try PathInspector.attributes(atPath: dir.path("link"))
    #expect(attributes.type == .symlink)
    #expect(PathInspector.isSymbolicLink(atPath: dir.path("link")))
    #expect(!PathInspector.isSymbolicLink(atPath: dir.path("target.txt")))
}

@Test func attributesOfDirectory() throws {
    let dir = try TempDir()
    defer { dir.remove() }
    try dir.mkdir("sub")

    let attributes = try PathInspector.attributes(atPath: dir.path("sub"))
    #expect(attributes.type == .directory)
    #expect(attributes.executable == false)
}

@Test func missingPathThrowsIOFailure() throws {
    let dir = try TempDir()
    defer { dir.remove() }

    let error = thrownGateFSError {
        _ = try PathInspector.attributes(atPath: dir.path("missing"))
    }
    guard let error, case .ioFailure = error else {
        Issue.record("expected ioFailure, got \(String(describing: error))")
        return
    }
}

@Test func childNames() throws {
    let dir = try TempDir()
    defer { dir.remove() }
    try dir.write("a.txt", "a")
    try dir.mkdir("sub")

    let names = try PathInspector.childNames(atPath: dir.path)
    #expect(names.contains("a.txt"))
    #expect(names.contains("sub"))
    #expect(!names.contains("."))
    #expect(!names.contains(".."))
}

@Test func realPath() throws {
    let dir = try TempDir()
    defer { dir.remove() }
    try dir.mkdir("sub")
    try dir.write("a.txt", "a")

    let resolved = PathInspector.realPath(dir.path + "/sub/../a.txt")
    #expect(resolved == dir.path("a.txt"))
}
