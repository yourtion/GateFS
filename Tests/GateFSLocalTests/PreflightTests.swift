import Foundation
import Testing
import GateFSContracts
@testable import GateFSLocal

/// A canonical state directory that does not overlap any test target directory.
private func makeStateDir() throws -> TempDir {
    try TempDir()
}

@Test func absoluteDirectoryPasses() throws {
    let dir = try TempDir()
    defer { dir.remove() }
    let state = try makeStateDir()
    defer { state.remove() }

    for kind in [TargetKind.directory, TargetKind.skillsRoot] {
        let result = try Preflight.inspect(path: dir.path, kind: kind, stateDirectory: state.path)
        #expect(result.canonicalPath == dir.path)
        #expect(result.type == .directory)
    }
}

@Test func absoluteRegularFilePassesForFileKind() throws {
    let dir = try TempDir()
    defer { dir.remove() }
    let state = try makeStateDir()
    defer { state.remove() }
    try dir.write("cfg.json", "{}")

    let result = try Preflight.inspect(
        path: dir.path("cfg.json"),
        kind: .file,
        stateDirectory: state.path
    )
    #expect(result.type == .file)
    #expect(result.canonicalPath == dir.path("cfg.json"))
}

@Test func relativePathThrowsInvalidArgument() throws {
    let state = try makeStateDir()
    defer { state.remove() }

    for invalid in ["relative/path", ""] {
        let error = thrownGateFSError {
            _ = try Preflight.inspect(path: invalid, kind: .directory, stateDirectory: state.path)
        }
        guard let error, case .invalidArgument(let message) = error else {
            Issue.record("expected invalidArgument for \(invalid), got \(String(describing: error))")
            continue
        }
        #expect(message == "path must be absolute")
    }
}

@Test func tildeExpandsToAbsolute() throws {
    let state = try makeStateDir()
    defer { state.remove() }

    let result = try Preflight.inspect(path: "~", kind: .directory, stateDirectory: state.path)
    #expect(result.canonicalPath.hasPrefix("/"))
}

@Test func missingThrowsUnsupported() throws {
    let dir = try TempDir()
    defer { dir.remove() }
    let state = try makeStateDir()
    defer { state.remove() }

    let error = thrownGateFSError {
        _ = try Preflight.inspect(
            path: dir.path("missing"),
            kind: .directory,
            stateDirectory: state.path
        )
    }
    guard let error, case .unsupported(let message) = error else {
        Issue.record("expected unsupported, got \(String(describing: error))")
        return
    }
    #expect(message.contains("does not exist"))
}

@Test func symlinkComponentThrowsUnsupported() throws {
    let dir = try TempDir()
    defer { dir.remove() }
    let state = try makeStateDir()
    defer { state.remove() }
    try dir.mkdir("real")
    try dir.write("real/file", "x")
    try dir.symlink("link", to: "real")

    let error = thrownGateFSError {
        _ = try Preflight.inspect(
            path: dir.path("link/file"),
            kind: .directory,
            stateDirectory: state.path
        )
    }
    guard let error, case .unsupported(let message) = error else {
        Issue.record("expected unsupported, got \(String(describing: error))")
        return
    }
    #expect(message.contains("symbolic link"))
}

@Test func fileKindOnDirectoryThrowsUnsupported() throws {
    let dir = try TempDir()
    defer { dir.remove() }
    let state = try makeStateDir()
    defer { state.remove() }

    let error = thrownGateFSError {
        _ = try Preflight.inspect(path: dir.path, kind: .file, stateDirectory: state.path)
    }
    guard let error, case .unsupported = error else {
        Issue.record("expected unsupported, got \(String(describing: error))")
        return
    }
}

@Test func directoryKindOnFileThrowsUnsupported() throws {
    let dir = try TempDir()
    defer { dir.remove() }
    let state = try makeStateDir()
    defer { state.remove() }
    try dir.write("file.txt", "x")

    let error = thrownGateFSError {
        _ = try Preflight.inspect(
            path: dir.path("file.txt"),
            kind: .directory,
            stateDirectory: state.path
        )
    }
    guard let error, case .unsupported = error else {
        Issue.record("expected unsupported, got \(String(describing: error))")
        return
    }
}

@Test func hardLinkedFileForFileKindThrowsUnsupported() throws {
    let dir = try TempDir()
    defer { dir.remove() }
    let state = try makeStateDir()
    defer { state.remove() }
    try dir.write("a.txt", "a")
    try dir.hardLink("a.txt", as: "b.txt")

    let error = thrownGateFSError {
        _ = try Preflight.inspect(
            path: dir.path("b.txt"),
            kind: .file,
            stateDirectory: state.path
        )
    }
    guard let error, case .unsupported(let message) = error else {
        Issue.record("expected unsupported, got \(String(describing: error))")
        return
    }
    #expect(message.contains("hard links"))
}

@Test func insideStateDirectoryThrowsUnsupported() throws {
    let dir = try TempDir()
    defer { dir.remove() }
    try dir.write("x", "x")

    let first = thrownGateFSError {
        _ = try Preflight.inspect(
            path: dir.path("x"),
            kind: .file,
            stateDirectory: dir.path
        )
    }
    guard let first, case .unsupported(let message) = first else {
        Issue.record("expected unsupported, got \(String(describing: first))")
        return
    }
    #expect(message.contains("state directory"))

    let second = thrownGateFSError {
        _ = try Preflight.inspect(
            path: dir.path,
            kind: .directory,
            stateDirectory: dir.path("x")
        )
    }
    guard let second, case .unsupported(let secondMessage) = second else {
        Issue.record("expected unsupported, got \(String(describing: second))")
        return
    }
    #expect(secondMessage.contains("state directory"))
}

@Test func identityMatchesLstat() throws {
    let dir = try TempDir()
    defer { dir.remove() }
    let state = try makeStateDir()
    defer { state.remove() }

    let result = try Preflight.inspect(path: dir.path, kind: .directory, stateDirectory: state.path)
    let attributes = try PathInspector.attributes(atPath: dir.path)
    #expect(result.identity == attributes.identity)
}

@Test func stateDirectoryWithSymlinkedAncestorStillOverlaps() throws {
    let dir = try TempDir()
    defer { dir.remove() }
    try dir.write("x", "x")
    // /var is a symlink to /private/var on macOS; hand Preflight the unresolved spelling.
    let unresolved = dir.path.replacingOccurrences(of: "/private/var/", with: "/var/")
    #expect(unresolved != dir.path)
    let error = thrownGateFSError {
        _ = try Preflight.inspect(path: dir.path("x"), kind: .file, stateDirectory: unresolved)
    }
    guard let error, case .unsupported(let message) = error else {
        Issue.record("expected unsupported, got \(String(describing: error))")
        return
    }
    #expect(message.contains("state directory"))
}
