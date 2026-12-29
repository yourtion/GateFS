import Foundation
import Testing
import GateFSContracts
@testable import GateFSEngine

private func posixMode(atPath path: String) throws -> Int {
    let attributes = try FileManager.default.attributesOfItem(atPath: path)
    return try #require(attributes[.posixPermissions] as? NSNumber).intValue
}

@Test func createsDirectoryWith0700AndTakesLock() throws {
    let dir = try TempDir()
    defer { dir.remove() }
    let state = dir.path("state")

    let lock = try StateDirectoryLock(path: state)
    #expect(lock.path == state)

    var isDirectory: ObjCBool = false
    #expect(FileManager.default.fileExists(atPath: state, isDirectory: &isDirectory))
    #expect(isDirectory.boolValue)
    #expect(try posixMode(atPath: state) & 0o777 == 0o700)

    let lockFile = dir.path("state/gatefs.lock")
    #expect(FileManager.default.fileExists(atPath: lockFile))
    #expect(try posixMode(atPath: lockFile) & 0o777 == 0o600)
}

@Test func secondLockOnSamePathThrowsServiceUnavailable() throws {
    let dir = try TempDir()
    defer { dir.remove() }
    let state = dir.path("state")

    let first = try StateDirectoryLock(path: state)
    #expect(first.path == state)

    let error = thrownGateFSError {
        _ = try StateDirectoryLock(path: state)
    }
    guard let error, case .serviceUnavailable(let message) = error else {
        Issue.record("expected serviceUnavailable, got \(String(describing: error))")
        return
    }
    #expect(message.contains("another GateFS instance holds the lock on"))
    #expect(message.contains(state))
}

@Test func lockIsRetakenAfterRelease() throws {
    let dir = try TempDir()
    defer { dir.remove() }
    let state = dir.path("state")

    var first: StateDirectoryLock? = try StateDirectoryLock(path: state)
    #expect(first != nil)
    first = nil

    let second = try StateDirectoryLock(path: state)
    #expect(second.path == state)
}
