import Darwin
import Foundation
import Testing
@testable import GateFSIPC

private func string(fromCString buffer: [CChar]) -> String {
    let bytes = buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
    return String(decoding: bytes, as: UTF8.self)
}

private func selfExecutablePath() -> String {    var size: UInt32 = 1024
    var buffer = [CChar](repeating: 0, count: Int(size))
    if _NSGetExecutablePath(&buffer, &size) == 0 {
        let path = string(fromCString: buffer)
        if let resolved = realpath(path, nil) {
            defer { free(resolved) }
            let length = strlen(resolved)
            return String(
                decoding: UnsafeBufferPointer(start: resolved, count: length).map { UInt8(bitPattern: $0) },
                as: UTF8.self
            )
        }
        return path
    }
    if let url = Bundle.main.executableURL, FileManager.default.isExecutableFile(atPath: url.path) {
        return url.path
    }
    return CommandLine.arguments[0]
}

private func makeSocketPair() -> (Int32, Int32) {
    var fds: [Int32] = [-1, -1]
    let result = socketpair(AF_UNIX, SOCK_STREAM, 0, &fds)
    precondition(result == 0, "socketpair failed: errno \(errno)")
    return (fds[0], fds[1])
}

@Test func capture_returnsTokenWithOwnPid() throws {
    let (local, remote) = makeSocketPair()
    defer {
        close(local)
        close(remote)
    }
    let token = try #require(PeerToken.capture(clientFD: remote))
    #expect(token.pid == getpid())
    #expect(token.bytes.count == 32)
}

@Test func signature_matchesCodesignOfSelf() throws {
    let (local, remote) = makeSocketPair()
    defer {
        close(local)
        close(remote)
    }
    let token = try #require(PeerToken.capture(clientFD: remote))
    let signature = try #require(PeerIdentity.signature(of: token))

    let executable = selfExecutablePath()
    let fileHash = try #require(PeerIdentity.cdHash(ofBinaryAt: executable))
    #expect(signature.cdHash == fileHash)
    #expect(fileHash.count == 40)
    #expect(fileHash == fileHash.lowercased())
}

@Test func cdHash_ofUnsignedFileIsNil() throws {
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }

    let file = directory.appending(path: "plain.txt")
    try Data("not a signed binary\n".utf8).write(to: file)
    #expect(PeerIdentity.cdHash(ofBinaryAt: file.path) == nil)
}

@Test func signature_ofGarbageTokenIsNil() {
    let garbage = PeerToken(bytes: Array(repeating: 0, count: 32))
    #expect(PeerIdentity.signature(of: garbage) == nil)
}
