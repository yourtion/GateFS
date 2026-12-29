import Foundation

/// Errors surfaced by the GateFS service and CLI, each mapped to a stable exit code and code string.
public enum GateFSError: Error, Codable, Sendable, Hashable {
    /// exit 2
    case invalidArgument(String)
    /// exit 2: a target the path preflight rejects (symlinks, external mounts, special files, multiple hard links, …)
    case unsupported(String)
    /// exit 3
    case serviceUnavailable(String)
    /// exit 4
    case unauthorized(String)
    /// exit 5
    case revisionConflict(Revision)
    /// exit 6
    case storageFailure(String)
    /// exit 6
    case ioFailure(String)
    /// exit 6: stable read failed or reconcile still in progress
    case busy(String)
    /// exit 7
    case timedOut(String)

    /// 0 success, 2 invalid argument, 3 service unavailable, 4 unauthorized, 5 revision conflict,
    /// 6 IO or storage failure, 7 wait timed out.
    public var exitCode: Int32 {
        switch self {
        case .invalidArgument, .unsupported:
            2
        case .serviceUnavailable:
            3
        case .unauthorized:
            4
        case .revisionConflict:
            5
        case .storageFailure, .ioFailure, .busy:
            6
        case .timedOut:
            7
        }
    }

    /// Short stable code for diagnostics on stderr: "invalid-argument", "unsupported",
    /// "service-unavailable", "unauthorized", "revision-conflict", "storage-failure",
    /// "io-failure", "busy", "timed-out".
    public var code: String {
        switch self {
        case .invalidArgument:
            "invalid-argument"
        case .unsupported:
            "unsupported"
        case .serviceUnavailable:
            "service-unavailable"
        case .unauthorized:
            "unauthorized"
        case .revisionConflict:
            "revision-conflict"
        case .storageFailure:
            "storage-failure"
        case .ioFailure:
            "io-failure"
        case .busy:
            "busy"
        case .timedOut:
            "timed-out"
        }
    }
}
