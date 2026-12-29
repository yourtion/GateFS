import Darwin
import Foundation
import GateFSContracts

/// The outcome of validating a user-provided target path.
public struct PreflightResult: Sendable, Hashable {
    public let canonicalPath: String
    public let identity: ObjectIdentity
    public let type: EntryType
    public let volume: String

    public init(canonicalPath: String, identity: ObjectIdentity, type: EntryType, volume: String) {
        self.canonicalPath = canonicalPath
        self.identity = identity
        self.type = type
        self.volume = volume
    }
}

/// Validates a user-provided path before a rule is created.
public enum Preflight {
    /// Validates a user-provided path before a rule is created.
    /// 1. Expand "~" with NSString.expandingTildeInPath; empty or still relative → .invalidArgument("path must be absolute").
    /// 2. Walk every component from "/" with lstat: any symlink → .unsupported("contains a symbolic link: <component path>").
    /// 3. Final object must exist → else .unsupported("path does not exist: <path>"); and:
    ///    kind .file needs a regular file with linkCount == 1 (else .unsupported("file has multiple hard links"));
    ///    kind .skillsRoot and .directory need a directory; anything else → .unsupported("not a <expected>: <path>").
    /// 4. canonicalPath = realpath; if it differs from the normalized input string (standardizing ".."/".") → .unsupported("path resolves elsewhere: <canonical>").
    /// 5. If canonicalPath == stateDirectory or has it as a prefix (component-wise) or stateDirectory has canonicalPath as prefix → .unsupported("overlaps the GateFS state directory") (the state directory is realpath'd when it exists).
    public static func inspect(
        path: String,
        kind: TargetKind,
        stateDirectory: String
    ) throws -> PreflightResult {
        let expanded = (path as NSString).expandingTildeInPath
        guard !expanded.isEmpty, expanded.hasPrefix("/") else {
            throw GateFSError.invalidArgument("path must be absolute")
        }
        let normalized = normalize(expanded)

        let attributes = try inspectComponents(normalized: normalized)

        switch kind {
        case .file:
            guard attributes.type == .file else {
                throw GateFSError.unsupported("not a file: \(normalized)")
            }
            guard attributes.linkCount == 1 else {
                throw GateFSError.unsupported("file has multiple hard links")
            }
        case .directory, .skillsRoot:
            guard attributes.type == .directory else {
                throw GateFSError.unsupported("not a directory: \(normalized)")
            }
        }

        guard let canonical = PathInspector.realPath(normalized) else {
            throw GateFSError.ioFailure("realpath failed for \(normalized)")
        }
        guard canonical == normalized else {
            throw GateFSError.unsupported("path resolves elsewhere: \(canonical)")
        }

        let normalizedState = normalize((stateDirectory as NSString).expandingTildeInPath)
        let statePath = PathInspector.realPath(normalizedState) ?? normalizedState
        if overlaps(canonical, statePath) {
            throw GateFSError.unsupported("overlaps the GateFS state directory")
        }

        return PreflightResult(
            canonicalPath: canonical,
            identity: attributes.identity,
            type: attributes.type,
            volume: attributes.volume
        )
    }

    // MARK: - Private

    /// Lexically collapses ".." and "." without touching the filesystem.
    static func normalize(_ path: String) -> String {
        var components: [String] = []
        for component in path.split(separator: "/") {
            if component == "." { continue }
            if component == ".." {
                if !components.isEmpty { components.removeLast() }
                continue
            }
            components.append(String(component))
        }
        return "/" + components.joined(separator: "/")
    }

    /// Walks each component from "/" with lstat; rejects any symlink along the way.
    private static func inspectComponents(normalized: String) throws -> FileAttributes {
        let components = normalized.split(separator: "/")
        if components.isEmpty {
            return try PathInspector.attributes(atPath: "/")
        }

        var current = ""
        var lastAttributes: FileAttributes?
        for component in components {
            current += "/" + component
            var info = stat()
            let result = current.withCString { lstat($0, &info) }
            guard result == 0 else {
                if errno == ENOENT || errno == ENOTDIR {
                    throw GateFSError.unsupported("path does not exist: \(normalized)")
                }
                throw PosixErrorMapping.map(errno, operation: "lstat", path: current)
            }
            let attributes = PathInspector.attributes(from: info, path: current)
            if attributes.type == .symlink {
                throw GateFSError.unsupported("contains a symbolic link: \(current)")
            }
            lastAttributes = attributes
        }

        guard let attributes = lastAttributes else {
            throw GateFSError.unsupported("path does not exist: \(normalized)")
        }
        return attributes
    }

    /// Component-wise prefix check in either direction.
    private static func overlaps(_ lhs: String, _ rhs: String) -> Bool {
        let left = lhs.split(separator: "/")
        let right = rhs.split(separator: "/")
        let shared = min(left.count, right.count)
        return left.prefix(shared).elementsEqual(right.prefix(shared))
    }
}
