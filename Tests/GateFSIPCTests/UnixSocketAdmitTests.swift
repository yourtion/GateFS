import Darwin
import Foundation
import Synchronization
import Testing
import GateFSContracts
@testable import GateFSIPC

private func makeTempDirectory() throws -> String {
    let path = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString).path
    try FileManager.default.createDirectory(
        atPath: path,
        withIntermediateDirectories: true,
        attributes: [.posixPermissions: 0o700]
    )
    return path
}

private func expectUnauthorized(_ body: () throws -> Void, sourceLocation: SourceLocation = #_sourceLocation) {
    do {
        try body()
        Issue.record("expected IPCClientError.unauthorized but send succeeded", sourceLocation: sourceLocation)
    } catch let error as IPCClientError {
        #expect(error == .unauthorized, sourceLocation: sourceLocation)
    } catch {
        Issue.record("expected IPCClientError.unauthorized, got \(error)", sourceLocation: sourceLocation)
    }
}

@Test func admitTrue_roundTrips() async throws {
    let dir = try makeTempDirectory()
    defer { try? FileManager.default.removeItem(atPath: dir) }
    let socketPath = dir + "/ipc.sock"
    let server = UnixSocketServer(path: socketPath)
    try await server.start(
        handler: { request, _ in "echo:\(request.command)" },
        admit: { _ in true }
    )

    let response = try UnixSocketClient.send(
        IPCRequest(command: "ping", arguments: []),
        to: socketPath,
        timeout: 5
    )
    #expect(response.ok)
    #expect(response.output == "echo:ping")
    await server.stop()
}

@Test func admitFalse_clientSeesUnauthorized() async throws {
    let dir = try makeTempDirectory()
    defer { try? FileManager.default.removeItem(atPath: dir) }
    let socketPath = dir + "/ipc.sock"
    let server = UnixSocketServer(path: socketPath)
    try await server.start(
        handler: { request, _ in request.command },
        admit: { _ in false }
    )

    expectUnauthorized {
        _ = try UnixSocketClient.send(
            IPCRequest(command: "ping", arguments: []),
            to: socketPath,
            timeout: 5
        )
    }
    await server.stop()
}

@Test func admitReceivesPeerTokenWithOwnPid() async throws {
    let dir = try makeTempDirectory()
    defer { try? FileManager.default.removeItem(atPath: dir) }
    let socketPath = dir + "/ipc.sock"
    let recorded = Mutex<Int32?>(nil)
    let server = UnixSocketServer(path: socketPath)
    try await server.start(
        handler: { request, _ in "ok:\(request.command)" },
        admit: { token in
            recorded.withLock { $0 = token?.pid }
            return true
        }
    )

    let response = try UnixSocketClient.send(
        IPCRequest(command: "ping", arguments: []),
        to: socketPath,
        timeout: 5
    )
    #expect(response.ok)
    let admittedPid = recorded.withLock { $0 }
    #expect(admittedPid == getpid())
    await server.stop()
}

@Test func client_connectMissingSocketThrowsNotRunning() {
    let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString).path
    do {
        _ = try UnixSocketClient.send(
            IPCRequest(command: "ping", arguments: []),
            to: dir + "/missing.sock",
            timeout: 1
        )
        Issue.record("expected IPCClientError.notRunning but send succeeded")
    } catch let error as IPCClientError {
        #expect(error == .notRunning)
    } catch {
        Issue.record("expected IPCClientError.notRunning, got \(error)")
    }
}

@Test func handlerReceivesToken() async throws {
    let dir = try makeTempDirectory()
    defer { try? FileManager.default.removeItem(atPath: dir) }
    let socketPath = dir + "/ipc.sock"
    let sawToken = Mutex<Bool>(false)
    let server = UnixSocketServer(path: socketPath)
    try await server.start(
        handler: { request, token in
            sawToken.withLock { $0 = token != nil }
            return request.command
        },
        admit: { _ in true }
    )

    let response = try UnixSocketClient.send(
        IPCRequest(command: "ping", arguments: []),
        to: socketPath,
        timeout: 5
    )
    #expect(response.ok)
    let received = sawToken.withLock { $0 }
    #expect(received)
    await server.stop()
}
