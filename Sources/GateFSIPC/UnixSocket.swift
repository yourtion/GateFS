import Foundation
import Darwin
import GateFSContracts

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
    private var handler: Handler?

    public init(path: String) {
        self.path = path
    }

    /// Creates, binds, secures and starts listening on the socket path.
    public func start(handler: @escaping Handler) throws {
        self.handler = handler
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
        if listenFD >= 0 {
            close(listenFD)
            listenFD = -1
        }
        unlink(path)
    }

    private func acceptPending() async {
        guard listenFD >= 0, let handler else { return }
        while true {
            let clientFD = accept(listenFD, nil, nil)
            if clientFD < 0 {
                if errno == EINTR { continue }
                // EAGAIN / EWOULDBLOCK: the backlog is drained.
                return
            }
            // Accepted sockets can inherit O_NONBLOCK; serve() relies on blocking reads.
            let flags = fcntl(clientFD, F_GETFL, 0)
            if flags >= 0 {
                _ = fcntl(clientFD, F_SETFL, flags & ~O_NONBLOCK)
            }
            await serve(clientFD, handler: handler)
        }
    }

    private func serve(_ clientFD: Int32, handler: Handler) async {
        defer { close(clientFD) }
        var timeout = timeval(tv_sec: 10, tv_usec: 0)
        _ = setsockopt(clientFD, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))

        let response: IPCResponse
        do {
            guard let frame = try Framing.readMessage(clientFD) else { return }
            let request = try Framing.decode(IPCRequest.self, from: frame)
            let output = try await handler(request)
            response = IPCResponse(ok: true, output: output, error: nil)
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
            try? Framing.writeAll(clientFD, data)
        }
        shutdown(clientFD, SHUT_WR)
    }
}

/// Synchronous one-shot client for an IPC socket.
public enum UnixSocketClient {
    /// Sends one request and waits for one response.
    public static func send(_ request: IPCRequest, to path: String, timeout: TimeInterval = 30) throws -> IPCResponse {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw GateFSError.ioFailure("socket failed: \(String(cString: strerror(errno)))")
        }
        defer { close(fd) }

        var address = try makeUnixSocketAddress(path)
        let connectResult = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { socketAddress in
                connect(fd, socketAddress, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard connectResult == 0 else {
            throw GateFSError.serviceUnavailable("lab session is not running")
        }

        // Avoid a zero timeval: SO_RCVTIMEO of zero means "block forever".
        let seconds = max(0, Int(timeout))
        let microseconds = Int32(max(0, min(999_999, ((timeout - Double(seconds)) * 1_000_000).rounded())))
        var receiveTimeout = timeval(tv_sec: seconds, tv_usec: microseconds == 0 && seconds == 0 ? 1000 : microseconds)
        _ = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &receiveTimeout, socklen_t(MemoryLayout<timeval>.size))

        try Framing.writeAll(fd, try Framing.encode(request))

        guard let frame = try Framing.readMessage(fd) else {
            throw GateFSError.ioFailure("connection closed before response")
        }
        do {
            return try Framing.decode(IPCResponse.self, from: frame)
        } catch {
            throw GateFSError.ioFailure("invalid response: \(error)")
        }
    }
}
