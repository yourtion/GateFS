import Darwin
import Foundation
import GateFSContracts

/// The bytes of a regular file together with the lstat-equivalent attributes observed around the read.
public struct StableContent: Sendable, Hashable {
    public let data: Data
    /// Identical before and after the read.
    public let attributes: FileAttributes

    public init(data: Data, attributes: FileAttributes) {
        self.data = data
        self.attributes = attributes
    }
}

/// Reads a regular file and retries until the file's identity, size and mtime are unchanged across the read.
public struct StableReader: Sendable {
    public var maxAttempts: Int
    /// Test seam, called after the read and before the second fstat. nil in production.
    public var afterReadHook: (@Sendable () -> Void)?

    public init(maxAttempts: Int = 5) {
        self.maxAttempts = maxAttempts
        self.afterReadHook = nil
    }

    /// open(O_RDONLY | O_NOFOLLOW | O_CLOEXEC) → fstat → read to EOF → fstat → compare (identity, size, mtime). Retry while changed.
    /// - Throws GateFSError.unsupported if not a regular file (symlink / directory / other).
    /// - Throws GateFSError.busy("file kept changing during read: <path>") after maxAttempts.
    public func readFile(atPath path: String) throws -> StableContent {
        let attempts = max(1, maxAttempts)
        for _ in 0..<attempts {
            let fd = path.withCString { open($0, O_RDONLY | O_NOFOLLOW | O_CLOEXEC) }
            guard fd >= 0 else {
                // O_NOFOLLOW turns a symlink into ELOOP, which PosixErrorMapping reports as unsupported.
                throw PosixErrorMapping.map(errno, operation: "open", path: path)
            }
            defer { _ = close(fd) }

            var before = stat()
            guard fstat(fd, &before) == 0 else {
                throw PosixErrorMapping.map(errno, operation: "fstat", path: path)
            }
            guard PathInspector.entryType(forMode: before.st_mode) == .file else {
                throw GateFSError.unsupported("not a regular file at \(path)")
            }

            let bufferSize = 65536
            let buffer = UnsafeMutableRawPointer.allocate(byteCount: bufferSize, alignment: 1)
            defer { buffer.deallocate() }

            var data = Data()
            while true {
                let count = read(fd, buffer, bufferSize)
                if count < 0 {
                    if errno == EINTR { continue }
                    throw PosixErrorMapping.map(errno, operation: "read", path: path)
                }
                if count == 0 { break }
                data.append(
                    contentsOf: UnsafeBufferPointer(
                        start: buffer.assumingMemoryBound(to: UInt8.self),
                        count: count
                    )
                )
            }

            afterReadHook?()

            var after = stat()
            guard fstat(fd, &after) == 0 else {
                throw PosixErrorMapping.map(errno, operation: "fstat", path: path)
            }

            let unchanged = before.st_ino == after.st_ino
                && before.st_size == after.st_size
                && before.st_mtimespec.tv_sec == after.st_mtimespec.tv_sec
                && before.st_mtimespec.tv_nsec == after.st_mtimespec.tv_nsec
            if unchanged {
                return StableContent(
                    data: data,
                    attributes: PathInspector.attributes(from: before, path: path)
                )
            }
        }
        throw GateFSError.busy("file kept changing during read: \(path)")
    }
}
