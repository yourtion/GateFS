import Foundation
import Synchronization
import Testing
import GateFSContracts
@testable import GateFSLocal

@Test func readsContentAndAttributes() throws {
    let dir = try TempDir()
    defer { dir.remove() }
    try dir.write("hello.txt", "hello")

    let content = try StableReader().readFile(atPath: dir.path("hello.txt"))
    #expect(content.data == Data("hello".utf8))
    #expect(content.attributes.size == 5)
    #expect(content.attributes.type == .file)
}

@Test func symlinkThrowsUnsupported() throws {
    let dir = try TempDir()
    defer { dir.remove() }
    try dir.write("target.txt", "x")
    try dir.symlink("link", to: "target.txt")

    let error = thrownGateFSError {
        _ = try StableReader().readFile(atPath: dir.path("link"))
    }
    guard let error, case .unsupported = error else {
        Issue.record("expected unsupported, got \(String(describing: error))")
        return
    }
}

@Test func directoryThrowsUnsupported() throws {
    let dir = try TempDir()
    defer { dir.remove() }
    try dir.mkdir("sub")

    let error = thrownGateFSError {
        _ = try StableReader().readFile(atPath: dir.path("sub"))
    }
    guard let error, case .unsupported = error else {
        Issue.record("expected unsupported, got \(String(describing: error))")
        return
    }
}

@Test func missingThrowsIOFailure() throws {
    let dir = try TempDir()
    defer { dir.remove() }

    let error = thrownGateFSError {
        _ = try StableReader().readFile(atPath: dir.path("missing.txt"))
    }
    guard let error, case .ioFailure = error else {
        Issue.record("expected ioFailure, got \(String(describing: error))")
        return
    }
}

@Test func changingFileThrowsBusy() throws {
    let dir = try TempDir()
    defer { dir.remove() }
    try dir.write("live.txt", "hello")
    let filePath = dir.path("live.txt")

    var reader = StableReader(maxAttempts: 3)
    reader.afterReadHook = {
        appendByte(0x21, to: filePath)
    }

    let error = thrownGateFSError {
        _ = try reader.readFile(atPath: filePath)
    }
    guard let error, case .busy(let message) = error else {
        Issue.record("expected busy, got \(String(describing: error))")
        return
    }
    #expect(message.contains("file kept changing during read"))
}

@Test func changesOnceThenStableSucceeds() throws {
    let dir = try TempDir()
    defer { dir.remove() }
    try dir.write("once.txt", "hello")
    let filePath = dir.path("once.txt")

    let calls = Mutex(0)
    var reader = StableReader(maxAttempts: 5)
    reader.afterReadHook = {
        let shouldAppend = calls.withLock { count -> Bool in
            count += 1
            return count == 1
        }
        if shouldAppend {
            appendByte(0x21, to: filePath)
        }
    }

    let content = try reader.readFile(atPath: filePath)
    #expect(content.data == Data("hello!".utf8))
    #expect(content.data.count == 6)
    #expect(content.attributes.size == 6)
}

/// Appends one byte by opening a write handle, seeking to the end and writing.
private func appendByte(_ byte: UInt8, to path: String) {
    guard let handle = try? FileHandle(forWritingTo: URL(fileURLWithPath: path)) else {
        return
    }
    defer { try? handle.close() }
    _ = try? handle.seekToEnd()
    try? handle.write(contentsOf: Data([byte]))
}
