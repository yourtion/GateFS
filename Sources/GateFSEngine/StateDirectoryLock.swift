import Darwin
import Foundation
import GateFSContracts

/// Creates the state directory and takes the exclusive flock that makes this process the single writer (PRD section 4.1).
/// Not Sendable on purpose: whoever owns the engine owns the lock for exactly as long.
public final class StateDirectoryLock {
    public let path: String
    private var fileDescriptor: Int32

    /// - Creates `<path>` with mode 0700 if missing (parents too).
    /// - Opens `<path>/gatefs.lock` (O_RDWR | O_CREAT, 0600) and takes flock(LOCK_EX | LOCK_NB).
    /// - Throws GateFSError.serviceUnavailable("another GateFS instance holds the lock on <path>") when the lock is taken.
    public init(path: String) throws {
        self.path = path
        let url = URL(fileURLWithPath: path)
        let fileManager = FileManager.default
        var isDirectory: ObjCBool = false
        if fileManager.fileExists(atPath: path, isDirectory: &isDirectory) {
            guard isDirectory.boolValue else {
                throw GateFSError.storageFailure("not a directory: \(path)")
            }
        } else {
            do {
                try fileManager.createDirectory(
                    at: url,
                    withIntermediateDirectories: true,
                    attributes: [.posixPermissions: 0o700]
                )
            } catch {
                throw GateFSError.storageFailure(
                    "create state directory failed for \(path): \(error.localizedDescription)"
                )
            }
        }

        let lockPath = path.hasSuffix("/") ? path + "gatefs.lock" : path + "/gatefs.lock"
        let fd = lockPath.withCString {
            open($0, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        }
        guard fd >= 0 else {
            throw Self.posixFailure("open", lockPath, code: errno)
        }
        // Force the mode regardless of the process umask.
        if fchmod(fd, 0o600) != 0 {
            let code = errno
            _ = close(fd)
            throw Self.posixFailure("fchmod", lockPath, code: code)
        }
        if flock(fd, LOCK_EX | LOCK_NB) != 0 {
            let code = errno
            _ = close(fd)
            if code == EWOULDBLOCK || code == EAGAIN {
                throw GateFSError.serviceUnavailable(
                    "another GateFS instance holds the lock on \(path)"
                )
            }
            throw Self.posixFailure("flock", lockPath, code: code)
        }
        self.fileDescriptor = fd
    }

    deinit {
        _ = flock(fileDescriptor, LOCK_UN)
        _ = close(fileDescriptor)
    }

    private static func posixFailure(_ operation: String, _ target: String, code: Int32) -> GateFSError {
        if let message = strerror(code) {
            return GateFSError.storageFailure(
                "\(operation) failed for \(target): \(String(cString: message))"
            )
        }
        return GateFSError.storageFailure("\(operation) failed for \(target): errno \(code)")
    }
}
