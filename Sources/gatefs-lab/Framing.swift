import Foundation
import Darwin
import GateFSContracts

/// One request sent from a CLI client to the daemon.
struct LabRequest: Codable, Sendable {
    let command: String
    /// The raw positional arguments and options following the command.
    let arguments: [String]
}

/// The wire-level error a daemon returns instead of a successful output string.
struct LabErrorInfo: Codable, Sendable {
    let code: String
    let message: String
    let exitCode: Int32
}

/// The wire-level response for one request.
struct LabResponse: Codable, Sendable {
    let ok: Bool
    let output: String?
    let error: LabErrorInfo?
}

/// Internal failure without a GateFSError case; surfaces to clients as internal-error / exit 6.
struct LabInternalError: Error, LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

extension GateFSError {
    /// The human-readable payload carried by the error.
    var message: String {
        switch self {
        case .invalidArgument(let message),
             .unsupported(let message),
             .serviceUnavailable(let message),
             .unauthorized(let message),
             .storageFailure(let message),
             .ioFailure(let message),
             .busy(let message),
             .timedOut(let message):
            return message
        case .revisionConflict(let revision):
            return "revision conflict \(revision.changeID)"
        }
    }
}

/// Length-prefixed UTF-8 JSON messages: 4-byte big-endian UInt32 length followed by the JSON body.
enum Framing {
    /// Upper bound for a single message; anything larger is treated as a corrupted stream.
    static let maxMessageLength = 16 * 1024 * 1024

    /// Encodes a value as a complete frame (length prefix + JSON body).
    static func encode<T: Encodable>(_ value: T) throws -> Data {
        let payload: Data
        do {
            payload = try JSONCodec.encoder.encode(value)
        } catch {
            throw GateFSError.ioFailure("failed to encode message: \(error)")
        }
        guard payload.count <= maxMessageLength else {
            throw GateFSError.ioFailure("message exceeds 16 MiB")
        }
        var frame = Data(capacity: 4 + payload.count)
        let length = UInt32(payload.count)
        frame.append(UInt8((length >> 24) & 0xff))
        frame.append(UInt8((length >> 16) & 0xff))
        frame.append(UInt8((length >> 8) & 0xff))
        frame.append(UInt8(length & 0xff))
        frame.append(payload)
        return frame
    }

    /// Decodes a complete frame (length prefix + JSON body) produced by `encode`.
    static func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        guard data.count >= 4 else {
            throw GateFSError.ioFailure("frame too short")
        }
        let length = decodeLength(data)
        guard data.count == 4 + Int(length) else {
            throw GateFSError.ioFailure("frame length mismatch")
        }
        let payload = Data(data.dropFirst(4))
        do {
            return try JSONCodec.decoder.decode(type, from: payload)
        } catch {
            throw GateFSError.ioFailure("failed to decode message: \(error)")
        }
    }

    /// Reads exactly `count` bytes from `fd`; returns nil on EOF before any byte was read.
    static func readExactly(_ fd: Int32, _ count: Int) throws -> Data? {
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
                throw GateFSError.ioFailure("unexpected end of stream after \(offset) of \(count) bytes")
            }
            if errno == EINTR { continue }
            throw GateFSError.ioFailure("read failed: \(String(cString: strerror(errno)))")
        }
        return Data(buffer)
    }

    /// Reads one complete message (length prefix + body); returns nil when the peer closes cleanly.
    static func readMessage(_ fd: Int32) throws -> Data? {
        guard let header = try readExactly(fd, 4) else { return nil }
        let length = decodeLength(header)
        guard length <= UInt32(maxMessageLength) else {
            throw GateFSError.ioFailure("message length \(length) exceeds 16 MiB")
        }
        guard let body = try readExactly(fd, Int(length)) else {
            throw GateFSError.ioFailure("truncated message")
        }
        var frame = Data(capacity: 4 + Int(length))
        frame.append(header)
        frame.append(body)
        return frame
    }

    /// Writes all bytes of `data` to `fd`.
    static func writeAll(_ fd: Int32, _ data: Data) throws {
        if data.isEmpty { return }
        var offset = 0
        try data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) -> Void in
            guard let base = raw.baseAddress else { return }
            while offset < data.count {
                let written = write(fd, base.advanced(by: offset), data.count - offset)
                if written > 0 {
                    offset += written
                    continue
                }
                if written < 0 && errno == EINTR { continue }
                if written < 0 {
                    throw GateFSError.ioFailure("write failed: \(String(cString: strerror(errno)))")
                }
                throw GateFSError.ioFailure("write returned zero")
            }
        }
    }

    private static func decodeLength(_ data: Data) -> UInt32 {
        let bytes = [UInt8](data.prefix(4))
        return (UInt32(bytes[0]) << 24) | (UInt32(bytes[1]) << 16) | (UInt32(bytes[2]) << 8) | UInt32(bytes[3])
    }
}
