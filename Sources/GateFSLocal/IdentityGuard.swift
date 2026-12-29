import Darwin
import Foundation
import GateFSContracts

/// Checks that a path still refers to the same filesystem object (identity, not contents).
public enum IdentityGuard {
    /// True when `path` currently has exactly `expected` identity.
    public static func matches(path: String, expected: ObjectIdentity) -> Bool {
        var info = stat()
        let result = path.withCString { lstat($0, &info) }
        guard result == 0 else { return false }
        return ObjectIdentity(device: Int64(info.st_dev), inode: UInt64(info.st_ino)) == expected
    }

    /// Throws GateFSError.ioFailure("<what> was replaced: <path>") on mismatch or missing path.
    public static func verify(path: String, expected: ObjectIdentity, what: String) throws {
        guard matches(path: path, expected: expected) else {
            throw GateFSError.ioFailure("\(what) was replaced: \(path)")
        }
    }
}
