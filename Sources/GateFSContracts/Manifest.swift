import Foundation
import CryptoKit

/// The type of a manifest entry.
public enum EntryKind: String, Codable, Sendable, Hashable { case file, directory }

/// One file or directory inside a protected unit, identified relative to the unit root.
public struct ManifestEntry: Codable, Sendable, Hashable {
    /// Relative to the unit root, "/" separated, no leading or trailing slash.
    public let relativePath: String
    public let kind: EntryKind
    /// Files only; directories report false.
    public let executable: Bool
    /// Files only; directories report 0.
    public let size: Int
    /// Lowercase hex SHA-256 of the file bytes; empty for directories.
    public let digest: String

    public init(
        relativePath: String,
        kind: EntryKind,
        executable: Bool = false,
        size: Int = 0,
        digest: String = ""
    ) {
        self.relativePath = relativePath
        self.kind = kind
        self.executable = executable
        self.size = size
        self.digest = digest
    }
}

/// A complete, sorted snapshot of a unit's tree with a digest over its canonical bytes.
public struct Manifest: Codable, Sendable, Hashable {
    /// Sorted by relativePath (lexicographic over UTF-8), no duplicates, never contains "" itself.
    public let entries: [ManifestEntry]
    /// Lowercase hex SHA-256 of `Manifest.canonicalData(entries)`.
    public let digest: String

    public init(entries: [ManifestEntry]) {
        let sorted = entries.sorted { utf8Precedes($0.relativePath, $1.relativePath) }
        if sorted.count > 1 {
            for index in 1..<sorted.count where sorted[index].relativePath == sorted[index - 1].relativePath {
                preconditionFailure("Manifest entries contain duplicate relativePath: \(sorted[index].relativePath)")
            }
        }
        self.entries = sorted
        self.digest = Self.sha256Hex(Self.canonicalData(entries: sorted))
    }

    public static let empty = Manifest(entries: [])

    public func entry(at relativePath: String) -> ManifestEntry? {
        entries.first { $0.relativePath == relativePath }
    }

    /// One entry per line: "<relativePath>\0<kind>\0<executable 0|1>\0<size>\0<digest>\n",
    /// concatenated in sorted order and encoded as UTF-8.
    public static func canonicalData(entries: [ManifestEntry]) -> Data {
        let sorted = entries.sorted { utf8Precedes($0.relativePath, $1.relativePath) }
        var text = ""
        text.reserveCapacity(sorted.count * 48)
        for entry in sorted {
            text += entry.relativePath
            text += "\u{0}"
            text += entry.kind.rawValue
            text += "\u{0}"
            text += entry.executable ? "1" : "0"
            text += "\u{0}"
            text += String(entry.size)
            text += "\u{0}"
            text += entry.digest
            text += "\n"
        }
        return Data(text.utf8)
    }

    static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}

/// Byte-wise lexicographic comparison of two paths, matching the manifest ordering contract.
func utf8Precedes(_ lhs: String, _ rhs: String) -> Bool {
    lhs.utf8.lexicographicallyPrecedes(rhs.utf8)
}
