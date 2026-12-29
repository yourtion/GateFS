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

private func expectUnauthorized(
    _ body: () async throws -> Void,
    sourceLocation: SourceLocation = #_sourceLocation
) async {
    do {
        try await body()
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

    let response = try await UnixSocketClient.send(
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

    await expectUnauthorized {
        _ = try await UnixSocketClient.send(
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

    let response = try await UnixSocketClient.send(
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
        // The synchronous overload on purpose: connect fails at once, nothing blocks here.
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

@Test func concurrentSends_allAnswered() async throws {
    let dir = try makeTempDirectory()
    defer { try? FileManager.default.removeItem(atPath: dir) }
    let socketPath = dir + "/ipc.sock"
    let server = UnixSocketServer(path: socketPath)
    try await server.start(handler: { request, _ in "echo:\(request.command)" }, admit: { _ in true })

    // More requests in flight than a small hosted runner has cooperative threads. If the client's
    // blocking read or the server's blocking accept path sat on that pool, every thread would be
    // parked and no response would ever come back.
    let count = 16
    try await withThrowingTaskGroup(of: String.self) { group in
        for index in 0..<count {
            group.addTask {
                let response = try await UnixSocketClient.send(
                    IPCRequest(command: "c\(index)", arguments: []),
                    to: socketPath,
                    timeout: 10
                )
                return response.output ?? ""
            }
        }
        var outputs = Set<String>()
        for try await output in group {
            outputs.insert(output)
        }
        #expect(outputs == Set((0..<count).map { "echo:c\($0)" }))
    }
    await server.stop()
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

    let response = try await UnixSocketClient.send(
        IPCRequest(command: "ping", arguments: []),
        to: socketPath,
        timeout: 5
    )
    #expect(response.ok)
    let received = sawToken.withLock { $0 }
    #expect(received)
    await server.stop()
}

@Test func rejectedPeerDoesNotBlockTheNextConnection() async throws {
    let dir = try makeTempDirectory()
    defer { try? FileManager.default.removeItem(atPath: dir) }
    let socketPath = dir + "/ipc.sock"
    let admitted = Mutex<Int>(0)
    let server = UnixSocketServer(path: socketPath)
    try await server.start(
        handler: { request, _ in "echo:\(request.command)" },
        admit: { _ in
            admitted.withLock { count -> Bool in
                count += 1
                return count > 1
            }
        }
    )

    await expectUnauthorized {
        _ = try await UnixSocketClient.send(
            IPCRequest(command: "first", arguments: []),
            to: socketPath,
            timeout: 5
        )
    }
    let response = try await UnixSocketClient.send(
        IPCRequest(command: "second", arguments: []),
        to: socketPath,
        timeout: 5
    )
    #expect(response.ok)
    #expect(response.output == "echo:second")
    await server.stop()
}

@Test func slowHandlerDoesNotDelayAFastConnection() async throws {
    let dir = try makeTempDirectory()
    defer { try? FileManager.default.removeItem(atPath: dir) }
    let socketPath = dir + "/ipc.sock"
    let server = UnixSocketServer(path: socketPath)
    try await server.start(
        handler: { request, _ in
            if request.command == "slow" {
                try await Task.sleep(for: .seconds(2))
            }
            return "echo:\(request.command)"
        },
        admit: { _ in true }
    )

    // Both connections are accepted up front; the fast one must not queue behind the slow one.
    var order: [String] = []
    try await withThrowingTaskGroup(of: String.self) { group in
        group.addTask {
            _ = try await UnixSocketClient.send(IPCRequest(command: "slow", arguments: []), to: socketPath, timeout: 10)
            return "slow"
        }
        group.addTask {
            _ = try await UnixSocketClient.send(IPCRequest(command: "fast", arguments: []), to: socketPath, timeout: 10)
            return "fast"
        }
        for try await which in group {
            order.append(which)
        }
    }
    #expect(order == ["fast", "slow"])
    await server.stop()
}
