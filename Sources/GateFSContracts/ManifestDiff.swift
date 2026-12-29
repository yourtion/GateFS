import Foundation

/// How an entry changed between the baseline and candidate manifests.
public enum ChangeKind: String, Codable, Sendable, Hashable { case added, modified, removed }

/// One changed entry in a manifest diff.
public struct FileChange: Codable, Sendable, Hashable {
    public let relativePath: String
    public let kind: ChangeKind
    /// True only when a file kept its digest but its executable bit flipped, or changed alongside content.
    public let executableChanged: Bool
    /// True when the entry is a directory; counts ignore directory entries.
    public let isDirectory: Bool

    public init(
        relativePath: String,
        kind: ChangeKind,
        executableChanged: Bool = false,
        isDirectory: Bool = false
    ) {
        self.relativePath = relativePath
        self.kind = kind
        self.executableChanged = executableChanged
        self.isDirectory = isDirectory
    }
}

/// The difference between a baseline manifest and a candidate manifest.
public struct ManifestDiff: Codable, Sendable, Hashable {
    /// Sorted by relativePath. Directories appear only as `.added` / `.removed` (never `.modified`).
    public let changes: [FileChange]

    public init(changes: [FileChange]) {
        self.changes = changes
    }

    /// Count of `.added` entries whose path is a file in the candidate.
    public var added: Int {
        changes.filter { $0.kind == .added && !$0.isDirectory }.count
    }

    /// Count of `.modified` file entries.
    public var modified: Int {
        changes.filter { $0.kind == .modified && !$0.isDirectory }.count
    }

    /// Count of `.removed` entries whose path was a file in the baseline.
    public var removed: Int {
        changes.filter { $0.kind == .removed && !$0.isDirectory }.count
    }

    public var isEmpty: Bool { changes.isEmpty }

    public static func compare(baseline: Manifest, candidate: Manifest) -> ManifestDiff {
        let base = baseline.entries
        let cand = candidate.entries
        var changes: [FileChange] = []
        var baseIndex = 0
        var candIndex = 0

        while baseIndex < base.count || candIndex < cand.count {
            let order: Int
            if baseIndex == base.count {
                order = 1
            } else if candIndex == cand.count {
                order = -1
            } else {
                order = comparePaths(base[baseIndex].relativePath, cand[candIndex].relativePath)
            }

            if order < 0 {
                let entry = base[baseIndex]
                changes.append(
                    FileChange(
                        relativePath: entry.relativePath,
                        kind: .removed,
                        executableChanged: false,
                        isDirectory: entry.kind == .directory
                    )
                )
                baseIndex += 1
            } else if order > 0 {
                let entry = cand[candIndex]
                changes.append(
                    FileChange(
                        relativePath: entry.relativePath,
                        kind: .added,
                        executableChanged: false,
                        isDirectory: entry.kind == .directory
                    )
                )
                candIndex += 1
            } else {
                let baseEntry = base[baseIndex]
                let candEntry = cand[candIndex]
                if baseEntry.kind != candEntry.kind {
                    // A path switching between file and directory is a removal plus an addition.
                    changes.append(
                        FileChange(
                            relativePath: baseEntry.relativePath,
                            kind: .removed,
                            executableChanged: false,
                            isDirectory: baseEntry.kind == .directory
                        )
                    )
                    changes.append(
                        FileChange(
                            relativePath: candEntry.relativePath,
                            kind: .added,
                            executableChanged: false,
                            isDirectory: candEntry.kind == .directory
                        )
                    )
                } else if baseEntry.kind == .file {
                    let executableChanged = baseEntry.executable != candEntry.executable
                    if baseEntry.digest != candEntry.digest || executableChanged {
                        changes.append(
                            FileChange(
                                relativePath: baseEntry.relativePath,
                                kind: .modified,
                                executableChanged: executableChanged,
                                isDirectory: false
                            )
                        )
                    }
                }
                // Directories have no attributes of their own, so matching directory entries are ignored.
                baseIndex += 1
                candIndex += 1
            }
        }

        return ManifestDiff(changes: changes)
    }
}

private func comparePaths(_ lhs: String, _ rhs: String) -> Int {
    if lhs.utf8.lexicographicallyPrecedes(rhs.utf8) { return -1 }
    if rhs.utf8.lexicographicallyPrecedes(lhs.utf8) { return 1 }
    return 0
}
