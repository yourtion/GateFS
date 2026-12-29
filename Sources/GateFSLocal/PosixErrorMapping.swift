import Darwin
import GateFSContracts

enum PosixErrorMapping {
    /// Converts a failing syscall's errno into GateFSError.
    static func map(_ errno: Int32, operation: String, path: String) -> GateFSError {
        switch errno {
        case ELOOP:
            return .unsupported("symbolic link loop at \(path)")
        case ENOSPC:
            return .ioFailure("disk full: \(operation) \(path)")
        default:
            return .ioFailure("\(operation) failed for \(path): \(String(cString: strerror(errno)))")
        }
    }
}
