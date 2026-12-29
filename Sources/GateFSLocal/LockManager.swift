import Darwin
import Foundation
import GateFSContracts

/// One object GateFS locks, with the flags it had before GateFS touched it.
public struct LockEntry: Codable, Sendable, Hashable {
    /// Absolute path.
    public let path: String
    /// Relative to the rule root ("" for the root of a file/directory rule).
    public let relativePath: String
    public let identity: ObjectIdentity
    /// st_flags when GateFS first saw the object.
    public let originalFlags: UInt32
    /// Bits GateFS added. 0 when the object was already immutable before GateFS touched it.
    public var appliedMask: UInt32

    public init(
        path: String,
        relativePath: String,
        identity: ObjectIdentity,
        originalFlags: UInt32,
        appliedMask: UInt32
    ) {
        self.path = path
        self.relativePath = relativePath
        self.identity = identity
        self.originalFlags = originalFlags
        self.appliedMask = appliedMask
    }
}

/// Everything a rule locks, root first then depth-first.
public struct LockPlan: Codable, Sendable, Hashable {
    public let ruleID: UUID
    public let entries: [LockEntry]

    public init(ruleID: UUID, entries: [LockEntry]) {
        self.ruleID = ruleID
        self.entries = entries
    }
}

/// A discrepancy between the persisted lock record and the object on disk.
public struct LockDrift: Sendable, Hashable {
    public enum Kind: String, Sendable, Hashable {
        case identityChanged = "identity-changed"
        case flagCleared = "flag-cleared"
        case missing
    }

    public let entry: LockEntry
    public let kind: Kind

    public init(entry: LockEntry, kind: Kind) {
        self.entry = entry
        self.kind = kind
    }
}

/// Result of applying a lock plan.
public struct LockApplyOutcome: Sendable {
    /// Entries locked by this call.
    public let applied: [LockEntry]
    /// The first entry that failed, if any.
    public let failed: (entry: LockEntry, error: GateFSError)?
    /// Entries undone after the failure.
    public let rolledBack: [LockEntry]
    /// Entries that could not be undone during rollback (identity changed underneath).
    public let rollbackFailures: [LockEntry]

    public init(
        applied: [LockEntry],
        failed: (entry: LockEntry, error: GateFSError)?,
        rolledBack: [LockEntry],
        rollbackFailures: [LockEntry]
    ) {
        self.applied = applied
        self.failed = failed
        self.rolledBack = rolledBack
        self.rollbackFailures = rollbackFailures
    }
}

/// Result of releasing a lock plan.
public struct LockReleaseOutcome: Sendable {
    public let released: [LockEntry]
    /// Left untouched because the identity changed, the object is missing, or GateFS never locked it.
    public let skipped: [LockEntry]

    public init(released: [LockEntry], skipped: [LockEntry]) {
        self.released = released
        self.skipped = skipped
    }
}

/// Applies and removes `UF_IMMUTABLE` on objects without clobbering user flags.
///
/// `chflags(2)` replaces the whole flag word, so every write is a read-modify-write:
/// lock = `current | appliedMask`, unlock = `current & ~appliedMask`. Objects that were already
/// immutable before GateFS touched them carry `appliedMask == 0` and are never modified.
public struct LockManager: Sendable {
    /// Test seam: applying to this exact path fails with EPERM without calling chflags. nil in production.
    public var failingPath: String?

    public init() {
        self.failingPath = nil
    }

    /// Human-readable notes about the known gaps, shown on every block rule.
    public static let knownLimitations: [String] = [
        "Handles opened for writing before the lock stay writable",
        "Writable memory mappings made before the lock stay writable",
        "The parent directory of a locked file can still be moved",
        "The owner can clear the lock with chflags; this guards against accidents, not against a same-user process that intends to bypass it",
    ]

    /// What a rule locks. Rejects with GateFSError.unsupported (naming the relative path) any symlink, special file, or multi-hardlink file in the tree.
    /// - file rule: the file itself. - directory / skillsRoot: the root directory, every subdirectory (including empty ones), every regular file; root first, then depth-first in sorted name order.
    public func plan(ruleID: UUID, root: String, kind: TargetKind) throws -> LockPlan {
        var entries: [LockEntry] = []
        switch kind {
        case .file:
            let attributes = try PathInspector.attributes(atPath: root)
            try rejectUnsupported(attributes: attributes, label: Self.basename(root))
            guard attributes.type == .file else {
                throw GateFSError.unsupported("not a regular file at \(Self.basename(root))")
            }
            entries.append(makeEntry(path: root, relativePath: "", attributes: attributes))
        case .directory, .skillsRoot:
            let rootAttributes = try PathInspector.attributes(atPath: root)
            try rejectUnsupported(attributes: rootAttributes, label: Self.basename(root))
            guard rootAttributes.type == .directory else {
                throw GateFSError.unsupported("not a directory at \(Self.basename(root))")
            }
            entries.append(makeEntry(path: root, relativePath: "", attributes: rootAttributes))
            try walk(directory: root, relativePrefix: "", entries: &entries)
        }
        return LockPlan(ruleID: ruleID, entries: entries)
    }

    /// Applies in order. Per entry: lstat → identity must match → if appliedMask == 0 skip → chflags(path, current | appliedMask) → lstat again to confirm the bits are set.
    /// On the first failure, undoes every entry applied by this call in reverse order (lstat → identity must match → chflags(path, current & ~appliedMask)), then returns the outcome. Does not throw for an apply failure; throws only if the root itself cannot be inspected.
    public func apply(
        _ plan: LockPlan,
        onEntry: (LockEntry, Bool) -> Void = { _, _ in }
    ) throws -> LockApplyOutcome {
        var applied: [LockEntry] = []
        for (index, entry) in plan.entries.enumerated() {
            let current: FileAttributes
            do {
                current = try PathInspector.attributes(atPath: entry.path)
            } catch let error as GateFSError {
                if index == 0 { throw error }
                return rollbackAfterFailure(entry: entry, error: error, applied: applied)
            }
            guard current.identity == entry.identity else {
                let error = GateFSError.ioFailure("identity changed for \(entry.path)")
                if index == 0 { throw error }
                return rollbackAfterFailure(entry: entry, error: error, applied: applied)
            }
            if entry.appliedMask == 0 {
                onEntry(entry, false)
                continue
            }
            if let failingPath, entry.path == failingPath {
                let error = GateFSError.ioFailure(
                    "chflags failed for \(entry.path): \(String(cString: strerror(EPERM)))"
                )
                return rollbackAfterFailure(entry: entry, error: error, applied: applied)
            }
            let result = entry.path.withCString {
                Darwin.chflags($0, current.flags | entry.appliedMask)
            }
            guard result == 0 else {
                let error = Self.mapChflagsError(errno, path: entry.path)
                return rollbackAfterFailure(entry: entry, error: error, applied: applied)
            }
            guard let confirmed = try? PathInspector.attributes(atPath: entry.path),
                  confirmed.identity == entry.identity,
                  (confirmed.flags & entry.appliedMask) == entry.appliedMask
            else {
                let error = GateFSError.ioFailure("chflags did not set the requested flags for \(entry.path)")
                return rollbackAfterFailure(entry: entry, error: error, applied: applied)
            }
            applied.append(entry)
            onEntry(entry, true)
        }
        return LockApplyOutcome(applied: applied, failed: nil, rolledBack: [], rollbackFailures: [])
    }

    /// Removes only the bits GateFS added, only on objects whose identity still matches. Never touches entries with appliedMask == 0.
    public func release(
        _ plan: LockPlan,
        onEntry: (LockEntry, Bool) -> Void = { _, _ in }
    ) throws -> LockReleaseOutcome {
        var released: [LockEntry] = []
        var skipped: [LockEntry] = []
        for entry in plan.entries {
            guard entry.appliedMask != 0 else {
                onEntry(entry, false)
                skipped.append(entry)
                continue
            }
            guard let current = try? PathInspector.attributes(atPath: entry.path),
                  current.identity == entry.identity
            else {
                onEntry(entry, false)
                skipped.append(entry)
                continue
            }
            let result = entry.path.withCString {
                Darwin.chflags($0, current.flags & ~entry.appliedMask)
            }
            guard result == 0 else {
                throw Self.mapChflagsError(errno, path: entry.path)
            }
            guard let confirmed = try? PathInspector.attributes(atPath: entry.path),
                  confirmed.identity == entry.identity,
                  (confirmed.flags & entry.appliedMask) == 0
            else {
                throw GateFSError.ioFailure("chflags did not clear the requested flags for \(entry.path)")
            }
            released.append(entry)
            onEntry(entry, true)
        }
        return LockReleaseOutcome(released: released, skipped: skipped)
    }

    /// identity changed / applied bits cleared / object missing.
    public func verify(_ plan: LockPlan) -> [LockDrift] {
        var drifts: [LockDrift] = []
        for entry in plan.entries {
            guard let current = try? PathInspector.attributes(atPath: entry.path) else {
                drifts.append(LockDrift(entry: entry, kind: .missing))
                continue
            }
            guard current.identity == entry.identity else {
                drifts.append(LockDrift(entry: entry, kind: .identityChanged))
                continue
            }
            if entry.appliedMask != 0,
               (current.flags & entry.appliedMask) != entry.appliedMask {
                drifts.append(LockDrift(entry: entry, kind: .flagCleared))
            }
        }
        return drifts
    }

    // MARK: - Private

    private func walk(
        directory: String,
        relativePrefix: String,
        entries: inout [LockEntry]
    ) throws {
        let names = try PathInspector.childNames(atPath: directory).sorted()
        for name in names {
            let fullPath = Self.join(directory, name)
            let relativePath = relativePrefix.isEmpty ? name : relativePrefix + "/" + name
            let attributes = try PathInspector.attributes(atPath: fullPath)
            try rejectUnsupported(attributes: attributes, label: relativePath)
            entries.append(makeEntry(path: fullPath, relativePath: relativePath, attributes: attributes))
            if attributes.type == .directory {
                try walk(directory: fullPath, relativePrefix: relativePath, entries: &entries)
            }
        }
    }

    private func rejectUnsupported(attributes: FileAttributes, label: String) throws {
        switch attributes.type {
        case .symlink:
            throw GateFSError.unsupported("symbolic link at \(label)")
        case .other:
            throw GateFSError.unsupported("special file at \(label)")
        case .file where attributes.linkCount > 1:
            throw GateFSError.unsupported("multiple hard links at \(label)")
        case .file, .directory:
            break
        }
    }

    private func makeEntry(
        path: String,
        relativePath: String,
        attributes: FileAttributes
    ) -> LockEntry {
        let immutable = UInt32(UF_IMMUTABLE)
        let appliedMask = (attributes.flags & immutable) != 0 ? 0 : immutable
        return LockEntry(
            path: path,
            relativePath: relativePath,
            identity: attributes.identity,
            originalFlags: attributes.flags,
            appliedMask: appliedMask
        )
    }

    /// Undoes entries applied by this call in reverse order, keeping user flags intact.
    private func rollbackAfterFailure(
        entry: LockEntry,
        error: GateFSError,
        applied: [LockEntry]
    ) -> LockApplyOutcome {
        var rolledBack: [LockEntry] = []
        var rollbackFailures: [LockEntry] = []
        for done in applied.reversed() {
            guard let current = try? PathInspector.attributes(atPath: done.path),
                  current.identity == done.identity
            else {
                rollbackFailures.append(done)
                continue
            }
            let result = done.path.withCString {
                Darwin.chflags($0, current.flags & ~done.appliedMask)
            }
            guard result == 0,
                  let confirmed = try? PathInspector.attributes(atPath: done.path),
                  confirmed.identity == done.identity,
                  (confirmed.flags & done.appliedMask) == 0
            else {
                rollbackFailures.append(done)
                continue
            }
            rolledBack.append(done)
        }
        return LockApplyOutcome(
            applied: applied,
            failed: (entry: entry, error: error),
            rolledBack: rolledBack,
            rollbackFailures: rollbackFailures
        )
    }

    private static func mapChflagsError(_ code: Int32, path: String) -> GateFSError {
        switch code {
        case ELOOP:
            return .unsupported("symbolic link loop at \(path)")
        case ENOSPC:
            return .ioFailure("disk full: chflags failed for \(path)")
        default:
            return .ioFailure("chflags failed for \(path): \(String(cString: strerror(code)))")
        }
    }

    private static func join(_ directory: String, _ name: String) -> String {
        directory.hasSuffix("/") ? directory + name : directory + "/" + name
    }

    private static func basename(_ path: String) -> String {
        path.split(separator: "/").last.map(String.init) ?? path
    }
}
