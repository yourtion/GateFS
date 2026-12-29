import Foundation
import Darwin
import GateFSContracts

extension IPCErrorInfo: Error {}

/// Runs blocking socket work on a Grand Central Dispatch queue and bridges the result back.
///
/// Swift actors and tasks share a cooperative pool with one thread per core and no pre-emption:
/// a thread blocked in `read(2)` is lost until the call returns. On a 3-core hosted CI runner five
/// concurrent client sends parked the whole pool, so the server's accept task never ran and every
/// client timed out. Blocking I/O therefore belongs on a GCD queue, which does pre-empt.
private func offCooperativePool<T: Sendable>(
    _ body: @escaping @Sendable () throws -> T
) async throws -> T {
    try await withCheckedThrowingContinuation { continuation in
        DispatchQueue.global(qos: .userInitiated).async {
            continuation.resume(with: Result { try body() })
        }
    }
}

/// Non-throwing variant for fire-and-forget writes.
private func offCooperativePool(_ body: @escaping @Sendable () -> Void) async {
    await withCheckedContinuation { continuation in
        DispatchQueue.global(qos: .userInitiated).async {
            body()
            continuation.resume()
        }
    }
}

/// Request handler with the accepted peer's audit token (nil when capture failed).
public typealias IPCHandler = @Sendable (IPCRequest, PeerToken?) async throws -> String
/// Returns false to drop the connection without a reply.
public typealias IPCAdmit = @Sendable (PeerToken?) -> Bool

/// Builds a sockaddr_un for `path`; throws when the path does not fit in sun_path.
public func makeUnixSocketAddress(_ path: String) throws -> sockaddr_un {
    var address = sockaddr_un()
    let capacity = MemoryLayout.size(ofValue: address.sun_path)
    let bytes = Array(path.utf8)
    guard bytes.count < capacity else {
        throw GateFSError.ioFailure("socket path is too long: \(path)")
    }
    address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
    address.sun_family = sa_family_t(AF_UNIX)
    withUnsafeMutableBytes(of: &address.sun_path) { buffer in
        for (index, byte) in bytes.enumerated() {
            buffer[index] = byte
        }
        buffer[bytes.count] = 0
    }
    return address
}

/// Listens on a Unix domain socket; each connection handles exactly one request and one response.
public actor UnixSocketServer {
    public typealias Handler = @Sendable (IPCRequest) async throws -> String

    private let path: String
    private var listenFD: Int32 = -1
    private var source: DispatchSourceRead?
    private var handler: IPCHandler?
    private var admit: IPCAdmit?

    public init(path: String) {
        self.path = path
    }

    /// Convenience overload: accepts every peer (the lab).
    public func start(handler: @escaping Handler) throws {
        try start(handler: { request, _ in try await handler(request) }, admit: nil)
    }

    /// Creates, binds, secures and starts listening on the socket path.
    ///
    /// `admit == nil` accepts everyone. With `admit`, the peer token is captured right after accept and
    /// a rejected peer's connection is closed before any byte of the request is read.
    public func start(handler: @escaping IPCHandler, admit: IPCAdmit?) throws {
        self.handler = handler
        self.admit = admit
        unlink(path)
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw GateFSError.ioFailure("socket failed: \(String(cString: strerror(errno)))")
        }
        do {
            var address = try makeUnixSocketAddress(path)
            let bindResult = withUnsafePointer(to: &address) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { socketAddress in
                    bind(fd, socketAddress, socklen_t(MemoryLayout<sockaddr_un>.size))
                }
            }
            guard bindResult == 0 else {
                throw GateFSError.ioFailure("bind \(path) failed: \(String(cString: strerror(errno)))")
            }
            guard chmod(path, 0o600) == 0 else {
                throw GateFSError.ioFailure("chmod \(path) failed: \(String(cString: strerror(errno)))")
            }
            guard listen(fd, 16) == 0 else {
                throw GateFSError.ioFailure("listen failed: \(String(cString: strerror(errno)))")
            }
            // Non-blocking accept lets the dispatch source drain pending connections without stalling the actor.
            let flags = fcntl(fd, F_GETFL, 0)
            if flags >= 0 {
                _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
            }
        } catch {
            close(fd)
            unlink(path)
            throw error
        }
        listenFD = fd
        let readSource = DispatchSource.makeReadSource(fileDescriptor: fd, queue: DispatchQueue.global())
        readSource.setEventHandler { [server = self] in
            Task { await server.acceptPending() }
        }
        source = readSource
        readSource.resume()
    }

    /// Cancels the dispatch source, closes the listening socket and unlinks the socket file.
    public func stop() {
        source?.cancel()
        source = nil
        handler = nil
        admit = nil
        if listenFD >= 0 {
            close(listenFD)
            listenFD = -1
        }
        unlink(path)
    }

    /// Drains every pending connection without awaiting, so a slow client never delays the next accept,
    /// then serves each admitted client in its own task.
    private func acceptPending() async {
        guard listenFD >= 0, let handler else { return }
        var accepted: [(fd: Int32, token: PeerToken?)] = []
        while true {
            let clientFD = accept(listenFD, nil, nil)
            if clientFD < 0 {
                if errno == EINTR { continue }
                // EAGAIN / EWOULDBLOCK: the backlog is drained.
                break
            }
            // Accepted sockets can inherit O_NONBLOCK; serve() relies on blocking reads.
            let flags = fcntl(clientFD, F_GETFL, 0)
            if flags >= 0 {
                _ = fcntl(clientFD, F_SETFL, flags & ~O_NONBLOCK)
            }
            var noSigPipe: Int32 = 1
            _ = setsockopt(
                clientFD,
                SOL_SOCKET,
                SO_NOSIGPIPE,
                &noSigPipe,
                socklen_t(MemoryLayout<Int32>.size)
            )
            // Capture the peer identity right after accept, before reading any request bytes.
            accepted.append((clientFD, PeerToken.capture(clientFD: clientFD)))
        }
        if let admit {
            for (clientFD, token) in accepted {
                // The production admit resolves a code signature through Security.framework; keep that
                // synchronous work off the cooperative pool (see offCooperativePool).
                // The throwing overload is selected because it is the only one that returns a value;
                // `admit` cannot throw, so the result is always a value.
                let allowed = (try? await offCooperativePool { admit(token) }) ?? false
                if allowed {
                    Task { await self.serve(clientFD, handler: handler, token: token) }
                } else {
                    close(clientFD)
                }
            }
        } else {
            for (clientFD, token) in accepted {
                Task { await self.serve(clientFD, handler: handler, token: token) }
            }
        }
    }

    /// Reads one request, runs the handler and writes one response. The blocking read and write
    /// run off the cooperative pool (see `offCooperativePool`); each connection is served by its own
    /// task, so while one waits the others proceed.
    private func serve(_ clientFD: Int32, handler: IPCHandler, token: PeerToken?) async {
        defer { close(clientFD) }
        var timeout = timeval(tv_sec: 10, tv_usec: 0)
        _ = setsockopt(clientFD, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))

        let response: IPCResponse
        do {
            guard let frame = try await offCooperativePool({ try Framing.readMessage(clientFD) }) else {
                return
            }
            let request = try Framing.decode(IPCRequest.self, from: frame)
            let output = try await handler(request, token)
            response = IPCResponse(ok: true, output: output, error: nil)
        } catch let error as IPCErrorInfo {
            response = IPCResponse(ok: false, output: nil, error: error)
        } catch let error as GateFSError {
            response = IPCResponse(
                ok: false,
                output: nil,
                error: IPCErrorInfo(code: error.code, message: error.message, exitCode: error.exitCode)
            )
        } catch {
            let message = (error as? LocalizedError)?.errorDescription ?? "\(error)"
            response = IPCResponse(
                ok: false,
                output: nil,
                error: IPCErrorInfo(code: "internal-error", message: message, exitCode: 6)
            )
        }

        if let data = try? Framing.encode(response) {
            await offCooperativePool { _ = try? Framing.writeAll(clientFD, data) }
        }
        await offCooperativePool { _ = shutdown(clientFD, SHUT_WR) }
    }
}

/// Synchronous one-shot client for an IPC socket.
public enum UnixSocketClient {
    /// Sends one request and waits for one response.
    ///
    /// Throws `IPCClientError.notRunning` when connect fails, `.unauthorized` when the server closes
    /// the connection before sending any byte, `.timedOut` on SO_RCVTIMEO expiry, `.malformed` on
    /// invalid response framing.
    ///
    /// This call blocks its thread for up to `timeout` seconds. It is meant for synchronous code
    /// such as a CLI's `main`; from a Swift concurrency task use the `async` overload, which keeps
    /// the cooperative thread pool free.
    public static func send(_ request: IPCRequest, to path: String, timeout: TimeInterval = 30) throws -> IPCResponse {
        try sendBlocking(request, to: path, timeout: timeout)
    }

    private static func sendBlocking(_ request: IPCRequest, to path: String, timeout: TimeInterval) throws -> IPCResponse {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw IPCClientError.notRunning
        }
        defer { close(fd) }

        var noSigPipe: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))

        let address: sockaddr_un
        do {
            address = try makeUnixSocketAddress(path)
        } catch {
            throw IPCClientError.notRunning
        }
        var mutableAddress = address
        let connectResult = withUnsafePointer(to: &mutableAddress) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { socketAddress in
                connect(fd, socketAddress, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard connectResult == 0 else {
            throw IPCClientError.notRunning
        }

        // Avoid a zero timeval: SO_RCVTIMEO of zero means "block forever".
        let seconds = max(0, Int(timeout))
        let microseconds = Int32(max(0, min(999_999, ((timeout - Double(seconds)) * 1_000_000).rounded())))
        var receiveTimeout = timeval(tv_sec: seconds, tv_usec: microseconds == 0 && seconds == 0 ? 1000 : microseconds)
        _ = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &receiveTimeout, socklen_t(MemoryLayout<timeval>.size))

        let outgoing: Data
        do {
            outgoing = try Framing.encode(request)
        } catch {
            throw IPCClientError.malformed
        }
        do {
            try Framing.writeAll(fd, outgoing)
        } catch {
            // The server closed the connection before replying (for example, it did not admit us).
            throw IPCClientError.unauthorized
        }

        let frame = try readResponseFrame(fd)
        do {
            return try Framing.decode(IPCResponse.self, from: frame)
        } catch {
            throw IPCClientError.malformed
        }
    }

    private static func readResponseFrame(_ fd: Int32) throws -> Data {
        // EOF or reset before the length prefix: the peer was not admitted.
        guard let header = try readExact(fd, 4) else {
            throw IPCClientError.unauthorized
        }
        let bytes = [UInt8](header)
        let length = (UInt32(bytes[0]) << 24) | (UInt32(bytes[1]) << 16) | (UInt32(bytes[2]) << 8) | UInt32(bytes[3])
        guard length <= UInt32(Framing.maxMessageLength) else {
            throw IPCClientError.malformed
        }
        guard let body = try readExact(fd, Int(length)) else {
            throw IPCClientError.malformed
        }
        var frame = Data(capacity: 4 + Int(length))
        frame.append(header)
        frame.append(body)
        return frame
    }

    /// Reads exactly `count` bytes; returns nil when the stream ends (or errors) before any byte.
    /// Partial reads followed by EOF/error, and timeouts, throw `IPCClientError`.
    private static func readExact(_ fd: Int32, _ count: Int) throws -> Data? {
        if count == 0 { return Data() }
        var buffer = [UInt8](repeating: 0, count: count)
        var offset = 0
        while offset < count {
            let received: Int = buffer.withUnsafeMutableBytes { raw -> Int in
                guard let base = raw.baseAddress else { return 0 }
                return read(fd, base.advanced(by: offset), count - offset)
            }
            if received > 0 {
                offset += received
                continue
            }
            if received == 0 {
                if offset == 0 { return nil }
                throw IPCClientError.malformed
            }
            if errno == EINTR { continue }
            if errno == EAGAIN || errno == EWOULDBLOCK {
                throw IPCClientError.timedOut
            }
            if offset == 0 { return nil }
            throw IPCClientError.malformed
        }
        return Data(buffer)
    }

    /// `send(_:to:timeout:)` for callers on a Swift concurrency task. Same errors; the blocking
    /// socket I/O runs on a GCD queue instead of a cooperative-pool thread (see `offCooperativePool`).
    public static func send(
        _ request: IPCRequest,
        to path: String,
        timeout: TimeInterval = 30
    ) async throws -> IPCResponse {
        try await offCooperativePool { try sendBlocking(request, to: path, timeout: timeout) }
    }
}
