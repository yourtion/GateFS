import Darwin
import Foundation
import Testing
import GateFSContracts
@testable import GateFSLocal

@Test func sameObjectMatches() throws {
    let dir = try TempDir()
    defer { dir.remove() }
    try dir.write("file.txt", "content")
    let path = dir.path("file.txt")
    let identity = try PathInspector.attributes(atPath: path).identity

    #expect(IdentityGuard.matches(path: path, expected: identity))
    try IdentityGuard.verify(path: path, expected: identity, what: "file")
}

@Test func replacedFileDoesNotMatch() throws {
    let dir = try TempDir()
    defer { dir.remove() }
    try dir.write("file.txt", "original")
    let path = dir.path("file.txt")
    let identity = try PathInspector.attributes(atPath: path).identity

    // Create a new object and atomically rename it over the original path.
    try dir.write("new.txt", "replacement")
    let result = dir.path("new.txt").withCString { source in
        path.withCString { destination in
            rename(source, destination)
        }
    }
    try #require(result == 0)

    #expect(!IdentityGuard.matches(path: path, expected: identity))
    let error = thrownGateFSError {
        try IdentityGuard.verify(path: path, expected: identity, what: "file")
    }
    guard let error, case .ioFailure(let message) = error else {
        Issue.record("expected ioFailure, got \(String(describing: error))")
        return
    }
    #expect(message == "file was replaced: \(path)")
}

@Test func missingPathVerifyThrows() throws {
    let dir = try TempDir()
    defer { dir.remove() }
    let missing = dir.path("missing.txt")
    let identity = ObjectIdentity(device: 1, inode: 1)

    #expect(!IdentityGuard.matches(path: missing, expected: identity))
    let error = thrownGateFSError {
        try IdentityGuard.verify(path: missing, expected: identity, what: "file")
    }
    guard let error, case .ioFailure(let message) = error else {
        Issue.record("expected ioFailure, got \(String(describing: error))")
        return
    }
    #expect(message.contains("was replaced"))
}
