import Foundation
import CryptoKit
import GateFSContracts

/// Content-addressed blobs under `<directory>/objects/`. Write path: temp file → fsync → verify digest → rename → fsync parent directory.
public final class ContentStore {
    public let directory: URL
    private let objectsDirectory: URL
    private let temporaryDirectory: URL

    /// Creates `directory` (0700), `<directory>/objects/` (0700), and `<directory>/tmp/` (0700).
    public init(directory: URL) throws {
        let objects = directory.appending(path: "objects")
        let temporary = directory.appending(path: "tmp")
        try Self.ensureDirectory(directory)
        try Self.ensureDirectory(objects)
        try Self.ensureDirectory(temporary)
        self.directory = directory
        self.objectsDirectory = objects
        self.temporaryDirectory = temporary
    }

    /// Stores `data` (deduplicated), returns lowercase hex SHA-256.
    public func put(_ data: Data) throws -> String {
        let digest = Self.sha256Hex(data)
        if exists(digest) {
            return digest
        }

        let temporaryURL = temporaryDirectory.appending(path: UUID().uuidString)
        let fd = open(temporaryURL.path, O_WRONLY | O_CREAT | O_EXCL, 0o600)
        guard fd >= 0 else {
            throw Self.posixFailure("create temp file")
        }
        var writeFailure: Error?
        do {
            try Self.writeAll(data, to: fd)
            if fsync(fd) != 0 {
                throw Self.posixFailure("fsync temp file")
            }
        } catch {
            writeFailure = error
        }
        close(fd)
        if let writeFailure {
            _ = unlink(temporaryURL.path)
            throw writeFailure
        }

        let stored: Data
        do {
            stored = try Data(contentsOf: temporaryURL)
        } catch {
            _ = unlink(temporaryURL.path)
            throw GateFSError.storageFailure("content verification read failed: \(error.localizedDescription)")
        }
        guard Self.sha256Hex(stored) == digest else {
            _ = unlink(temporaryURL.path)
            throw GateFSError.storageFailure("content verification failed")
        }

        let firstLevel = objectsDirectory.appending(path: String(digest.prefix(2)))
        let secondLevel = firstLevel.appending(path: String(digest.dropFirst(2).prefix(2)))
        let destination = path(for: digest)

        do {
            try Self.ensureDirectory(firstLevel)
            try Self.ensureDirectory(secondLevel)
            if FileManager.default.fileExists(atPath: destination.path) {
                _ = unlink(temporaryURL.path)
                return digest
            }
            if rename(temporaryURL.path, destination.path) != 0 {
                let failure = Self.posixFailure("rename object")
                _ = unlink(temporaryURL.path)
                throw failure
            }
            let directoryFD = open(secondLevel.path, O_RDONLY)
            guard directoryFD >= 0 else {
                throw Self.posixFailure("open object directory")
            }
            defer { close(directoryFD) }
            if fsync(directoryFD) != 0 {
                throw Self.posixFailure("fsync object directory")
            }
            return digest
        } catch {
            _ = unlink(temporaryURL.path)
            throw error
        }
    }

    /// Returns the object bytes, or nil if absent or `digest` is malformed.
    public func get(_ digest: String) throws -> Data? {
        guard Self.isValidDigest(digest) else { return nil }
        let url = path(for: digest)
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        do {
            return try Data(contentsOf: url)
        } catch {
            if !FileManager.default.fileExists(atPath: url.path) {
                return nil
            }
            throw GateFSError.storageFailure("read object failed: \(error.localizedDescription)")
        }
    }

    /// False for malformed digests and missing objects.
    public func exists(_ digest: String) -> Bool {
        guard Self.isValidDigest(digest) else { return false }
        var isDirectory: ObjCBool = false
        let found = FileManager.default.fileExists(atPath: path(for: digest).path, isDirectory: &isDirectory)
        return found && !isDirectory.boolValue
    }

    /// Removes the object if present. Malformed digests are a no-op.
    public func remove(_ digest: String) throws {
        guard Self.isValidDigest(digest) else { return }
        if unlink(path(for: digest).path) != 0 {
            let code = errno
            if code != ENOENT {
                throw GateFSError.storageFailure("remove object failed: \(Self.errorDescription(code))")
            }
        }
    }

    /// `<objects>/<d.0,2>/<d.2,4>/<digest>`
    func path(for digest: String) -> URL {
        let firstLevel = objectsDirectory.appending(path: String(digest.prefix(2)))
        let secondLevel = firstLevel.appending(path: String(digest.dropFirst(2).prefix(2)))
        return secondLevel.appending(path: digest)
    }

    private static func isValidDigest(_ digest: String) -> Bool {
        let bytes = Array(digest.utf8)
        guard bytes.count == 64 else { return false }
        return bytes.allSatisfy { byte in
            (byte >= 0x30 && byte <= 0x39) || (byte >= 0x61 && byte <= 0x66)
        }
    }

    private static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private static func ensureDirectory(_ url: URL) throws {
        let fileManager = FileManager.default
        var isDirectory: ObjCBool = false
        if fileManager.fileExists(atPath: url.path, isDirectory: &isDirectory) {
            guard isDirectory.boolValue else {
                throw GateFSError.storageFailure("not a directory: \(url.path)")
            }
        } else {
            do {
                try fileManager.createDirectory(
                    at: url,
                    withIntermediateDirectories: true,
                    attributes: [.posixPermissions: 0o700]
                )
            } catch {
                throw GateFSError.storageFailure("create directory failed: \(error.localizedDescription)")
            }
        }
        if chmod(url.path, 0o700) != 0 {
            throw Self.posixFailure("chmod directory")
        }
    }

    private static func writeAll(_ data: Data, to fd: Int32) throws {
        try data.withUnsafeBytes { buffer in
            guard let base = buffer.baseAddress else { return }
            var offset = 0
            var remaining = buffer.count
            while remaining > 0 {
                let written = write(fd, base.advanced(by: offset), remaining)
                if written < 0 {
                    if errno == EINTR {
                        continue
                    }
                    throw Self.posixFailure("write temp file")
                }
                if written == 0 {
                    throw GateFSError.storageFailure("write temp file failed: no progress")
                }
                offset += written
                remaining -= written
            }
        }
    }

    private static func posixFailure(_ operation: String) -> GateFSError {
        .storageFailure("\(operation) failed: \(errorDescription(errno))")
    }

    private static func errorDescription(_ code: Int32) -> String {
        if let message = strerror(code) {
            return String(cString: message)
        }
        return "errno \(code)"
    }
}
