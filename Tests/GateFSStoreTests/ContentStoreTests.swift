import Foundation
import Testing
@testable import GateFSStore

private func permissions(of url: URL) throws -> Int {
    let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
    let number = try #require(attributes[.posixPermissions] as? NSNumber)
    return number.intValue & 0o777
}

private func regularFiles(under directory: URL) throws -> [URL] {
    guard let enumerator = FileManager.default.enumerator(
        at: directory,
        includingPropertiesForKeys: [.isRegularFileKey]
    ) else {
        return []
    }
    var files: [URL] = []
    for case let url as URL in enumerator {
        if try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true {
            files.append(url)
        }
    }
    return files
}

@Test func putReturnsSha256AndIsIdempotent() throws {
    let dir = try TempStateDir()
    defer { dir.remove() }
    let store = try ContentStore(directory: dir.url)
    let data = Data("hello".utf8)
    let expected = "2cf24dba5fb0a30e26e83b2ac5b9e29e1b161e5c1fa7425e73043362938b9824"

    let first = try store.put(data)
    let second = try store.put(data)
    #expect(first == expected)
    #expect(second == expected)

    let objects = dir.url.appending(path: "objects")
    let files = try regularFiles(under: objects)
    #expect(files.count == 1)
    #expect(files.first?.lastPathComponent == expected)
}

@Test func getRoundTrips() throws {
    let dir = try TempStateDir()
    defer { dir.remove() }
    let store = try ContentStore(directory: dir.url)
    let data = Data("round trip payload".utf8)
    let digest = try store.put(data)

    #expect(try store.get(digest) == data)
    #expect(store.exists(digest))
}

@Test func getMissingReturnsNil() throws {
    let dir = try TempStateDir()
    defer { dir.remove() }
    let store = try ContentStore(directory: dir.url)

    #expect(try store.get(String(repeating: "0", count: 64)) == nil)
    #expect(try store.get("not-a-digest") == nil)
}

@Test func existsFalseForMalformedDigest() throws {
    let dir = try TempStateDir()
    defer { dir.remove() }
    let store = try ContentStore(directory: dir.url)

    #expect(!store.exists("not-a-digest"))
    #expect(!store.exists(String(repeating: "A", count: 64)))
    #expect(!store.exists("abc"))
    #expect(!store.exists(String(repeating: "0", count: 64)))
}

@Test func removeDeletesFile() throws {
    let dir = try TempStateDir()
    defer { dir.remove() }
    let store = try ContentStore(directory: dir.url)
    let data = Data("remove me".utf8)
    let digest = try store.put(data)
    #expect(store.exists(digest))

    try store.remove(digest)
    #expect(!store.exists(digest))
    #expect(try store.get(digest) == nil)
    try store.remove(digest)
    try store.remove("not-a-digest")
}

@Test func directoriesAre0700AndFiles0600() throws {
    let dir = try TempStateDir()
    defer { dir.remove() }
    let store = try ContentStore(directory: dir.url)
    let digest = try store.put(Data("permissions".utf8))

    let objects = dir.url.appending(path: "objects")
    let firstShard = objects.appending(path: String(digest.prefix(2)))
    let secondShard = firstShard.appending(path: String(digest.dropFirst(2).prefix(2)))
    let temporary = dir.url.appending(path: "tmp")

    #expect(try permissions(of: dir.url) == 0o700)
    #expect(try permissions(of: objects) == 0o700)
    #expect(try permissions(of: firstShard) == 0o700)
    #expect(try permissions(of: secondShard) == 0o700)
    #expect(try permissions(of: temporary) == 0o700)
    #expect(try permissions(of: store.path(for: digest)) == 0o600)
}

@Test func noTempFilesRemainAfterPut() throws {
    let dir = try TempStateDir()
    defer { dir.remove() }
    let store = try ContentStore(directory: dir.url)
    _ = try store.put(Data("first".utf8))
    _ = try store.put(Data("second".utf8))

    let temporary = dir.url.appending(path: "tmp")
    let entries = try FileManager.default.contentsOfDirectory(atPath: temporary.path)
    #expect(entries.isEmpty)
}
