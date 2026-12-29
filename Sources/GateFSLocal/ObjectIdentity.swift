import Foundation

/// The kind of a filesystem object observed via lstat.
public enum EntryType: String, Codable, Sendable, Hashable {
    case file, directory, symlink, other
}

/// Identity of a filesystem object on one volume; stable across renames, changes when the object is replaced.
public struct ObjectIdentity: Codable, Sendable, Hashable, CustomStringConvertible {
    public let device: Int64
    public let inode: UInt64

    public init(device: Int64, inode: UInt64) {
        self.device = device
        self.inode = inode
    }

    /// Parses "<device>:<inode>"; nil if malformed.
    public init?(string: String) {
        let parts = string.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 2,
              let device = Int64(parts[0]),
              let inode = UInt64(parts[1])
        else {
            return nil
        }
        self.init(device: device, inode: inode)
    }

    public var description: String {
        "\(device):\(inode)"
    }
}

/// lstat-level facts about one path. Never follows symlinks.
public struct FileAttributes: Sendable, Hashable {
    public let identity: ObjectIdentity
    public let type: EntryType
    public let size: Int64
    /// `mode & 0o111 != 0`; false for directories.
    public let executable: Bool
    /// Permission bits only (`st_mode & 0o7777`).
    public let mode: UInt16
    /// `st_flags` (chflags bits).
    public let flags: UInt32
    /// `st_nlink`.
    public let linkCount: UInt32
    public let modifiedAt: Date
    /// Device identifier of the volume, from statfs(path).f_fsid (two UInt32 values joined as "<val>/<val>").
    public let volume: String

    public init(
        identity: ObjectIdentity,
        type: EntryType,
        size: Int64,
        executable: Bool,
        mode: UInt16,
        flags: UInt32,
        linkCount: UInt32,
        modifiedAt: Date,
        volume: String
    ) {
        self.identity = identity
        self.type = type
        self.size = size
        self.executable = executable
        self.mode = mode
        self.flags = flags
        self.linkCount = linkCount
        self.modifiedAt = modifiedAt
        self.volume = volume
    }
}
