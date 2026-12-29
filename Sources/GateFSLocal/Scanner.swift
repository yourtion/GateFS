import Foundation
import GateFSContracts

/// One immediate child of a directory as reported by `Scanner.children(of:)`.
public struct DirectoryChild: Sendable, Hashable {
    public let name: String
    public let type: EntryType

    public init(name: String, type: EntryType) {
        self.name = name
        self.type = type
    }
}

/// Depth-first lstat-only directory scanner producing a `Manifest`.
public struct Scanner: Sendable {
    public let reader: StableReader

    public init(reader: StableReader = StableReader()) {
        self.reader = reader
    }

    /// Depth-first scan of a directory tree with lstat only. Root must be an existing directory.
    /// - Entries: directories (digest "", size 0, executable false) and files (sha256 digest, size, executable).
    /// - Throws GateFSError.ioFailure if root is missing or not a directory.
    /// - Throws GateFSError.unsupported at the first offending entry, with the relative path in the message, when it is:
    ///       a symlink ("symbolic link at <rel>"), not a regular file or directory ("special file at <rel>"),
    ///       a regular file with linkCount > 1 ("multiple hard links at <rel>"),
    ///       a directory on another volume than root ("crosses a mount point at <rel>", compare FileAttributes.volume).
    /// - Throws GateFSError.busy if a file keeps changing (from StableReader).
    /// Relative paths use "/" and carry no leading slash. Order is whatever `Manifest.init` enforces (sorted).
    public func scanDirectory(root: String) throws -> Manifest {
        let rootAttributes = try PathInspector.attributes(atPath: root)
        guard rootAttributes.type == .directory else {
            throw GateFSError.ioFailure("not a directory: \(root)")
        }
        var entries: [ManifestEntry] = []
        try walk(
            directory: root,
            relativePrefix: "",
            volume: rootAttributes.volume,
            entries: &entries
        )
        return Manifest(entries: entries)
    }

    /// Manifest for a single-file unit: exactly one entry whose relativePath is the file's basename.
    /// Rejects symlinks / non-regular files / linkCount > 1 the same way as scanDirectory.
    public func scanFile(_ path: String) throws -> Manifest {
        let name = path.split(separator: "/").last.map(String.init) ?? path
        let attributes = try PathInspector.attributes(atPath: path)
        switch attributes.type {
        case .symlink:
            throw GateFSError.unsupported("symbolic link at \(name)")
        case .other:
            throw GateFSError.unsupported("special file at \(name)")
        case .directory:
            throw GateFSError.unsupported("not a regular file at \(name)")
        case .file:
            break
        }
        guard attributes.linkCount <= 1 else {
            throw GateFSError.unsupported("multiple hard links at \(name)")
        }
        let content = try reader.readFile(atPath: path)
        let entry = ManifestEntry(
            relativePath: name,
            kind: .file,
            executable: content.attributes.executable,
            size: Int(content.attributes.size),
            digest: Digesting.sha256Hex(content.data)
        )
        return Manifest(entries: [entry])
    }

    /// Immediate children with their types; symlinks are reported with type .symlink and not followed.
    public func children(of directory: String) throws -> [DirectoryChild] {
        let names = try PathInspector.childNames(atPath: directory)
        return try names.map { name in
            let attributes = try PathInspector.attributes(atPath: Self.join(directory, name))
            return DirectoryChild(name: name, type: attributes.type)
        }
    }

    // MARK: - Private

    private func walk(
        directory: String,
        relativePrefix: String,
        volume: String,
        entries: inout [ManifestEntry]
    ) throws {
        let names = try PathInspector.childNames(atPath: directory)
        for name in names {
            let relative = relativePrefix.isEmpty ? name : relativePrefix + "/" + name
            let fullPath = Self.join(directory, name)
            let attributes = try PathInspector.attributes(atPath: fullPath)
            switch attributes.type {
            case .symlink:
                throw GateFSError.unsupported("symbolic link at \(relative)")
            case .other:
                throw GateFSError.unsupported("special file at \(relative)")
            case .file:
                guard attributes.linkCount <= 1 else {
                    throw GateFSError.unsupported("multiple hard links at \(relative)")
                }
                let content = try reader.readFile(atPath: fullPath)
                entries.append(
                    ManifestEntry(
                        relativePath: relative,
                        kind: .file,
                        executable: content.attributes.executable,
                        size: Int(content.attributes.size),
                        digest: Digesting.sha256Hex(content.data)
                    )
                )
            case .directory:
                guard attributes.volume == volume else {
                    throw GateFSError.unsupported("crosses a mount point at \(relative)")
                }
                entries.append(ManifestEntry(relativePath: relative, kind: .directory))
                try walk(
                    directory: fullPath,
                    relativePrefix: relative,
                    volume: volume,
                    entries: &entries
                )
            }
        }
    }

    private static func join(_ base: String, _ name: String) -> String {
        base.hasSuffix("/") ? base + name : base + "/" + name
    }
}
