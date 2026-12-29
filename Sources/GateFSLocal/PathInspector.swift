import Darwin
import Foundation
import GateFSContracts

/// POSIX-only path inspection built on lstat; never follows links except where explicitly documented.
public enum PathInspector {
    /// lstat-based attributes. Throws GateFSError.ioFailure if the path does not exist.
    public static func attributes(atPath path: String) throws -> FileAttributes {
        var info = stat()
        let result = path.withCString { lstat($0, &info) }
        guard result == 0 else {
            throw PosixErrorMapping.map(errno, operation: "lstat", path: path)
        }
        return attributes(from: info, path: path)
    }

    /// lstat-based; true for any symlink, including a dangling one.
    public static func isSymbolicLink(atPath path: String) -> Bool {
        var info = stat()
        let result = path.withCString { lstat($0, &info) }
        guard result == 0 else { return false }
        return entryType(forMode: info.st_mode) == .symlink
    }

    /// Immediate child names (no "." / ".."), unsorted, no following. Throws ioFailure if not a directory.
    public static func childNames(atPath path: String) throws -> [String] {
        guard let directory = path.withCString({ opendir($0) }) else {
            throw PosixErrorMapping.map(errno, operation: "opendir", path: path)
        }
        defer { _ = closedir(directory) }

        var names: [String] = []
        // readdir returns nil both at end-of-directory and on error; reset errno to tell them apart.
        errno = 0
        while let entry = readdir(directory) {
            let rawName = entry.pointee.d_name
            let name = withUnsafeBytes(of: rawName) { bytes -> String in
                let length = bytes.firstIndex(of: 0) ?? bytes.count
                return String(decoding: bytes.prefix(length), as: UTF8.self)
            }
            if !name.isEmpty && name != "." && name != ".." {
                names.append(name)
            }
            errno = 0
        }
        if errno != 0 {
            throw PosixErrorMapping.map(errno, operation: "readdir", path: path)
        }
        return names
    }

    /// realpath(3); nil on failure.
    public static func realPath(_ path: String) -> String? {
        guard let resolved = path.withCString({ realpath($0, nil) }) else {
            return nil
        }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    // MARK: - Internal helpers shared with StableReader and Preflight

    /// Classifies `st_mode` without following anything.
    static func entryType(forMode mode: mode_t) -> EntryType {
        switch mode & S_IFMT {
        case S_IFREG:
            return .file
        case S_IFDIR:
            return .directory
        case S_IFLNK:
            return .symlink
        default:
            return .other
        }
    }

    /// Builds model attributes from an already-obtained `stat` (from lstat or fstat).
    static func attributes(from info: stat, path: String) -> FileAttributes {
        let type = entryType(forMode: info.st_mode)
        let modeBits = UInt16(info.st_mode & 0o7777)
        let mtime = info.st_mtimespec
        let modifiedAt = Date(
            timeIntervalSince1970: TimeInterval(mtime.tv_sec)
                + TimeInterval(mtime.tv_nsec) / 1_000_000_000
        )
        return FileAttributes(
            identity: ObjectIdentity(device: Int64(info.st_dev), inode: UInt64(info.st_ino)),
            type: type,
            size: Int64(info.st_size),
            executable: type == .file && (info.st_mode & 0o111) != 0,
            mode: modeBits,
            flags: UInt32(info.st_flags),
            linkCount: UInt32(info.st_nlink),
            modifiedAt: modifiedAt,
            volume: volumeIdentifier(path: path, device: info.st_dev)
        )
    }

    /// Falls back to st_dev if statfs fails, so volume comparison still has a stable value.
    private static func volumeIdentifier(path: String, device: Int32) -> String {
        var info = statfs()
        if path.withCString({ statfs($0, &info) }) == 0 {
            return "\(info.f_fsid.val.0)/\(info.f_fsid.val.1)"
        }
        return String(device)
    }
}
