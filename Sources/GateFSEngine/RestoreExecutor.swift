import Darwin
import Foundation
import GateFSContracts
import GateFSCore
import GateFSLocal

/// Reported before and after every step so the caller can persist progress (PRD 5.4: record progress per step).
public struct RestoreProgress: Sendable, Hashable {
    /// 0-based index into `RestorePlan.steps`.
    public let stepIndex: Int
    public let stepCount: Int
    public let step: RestoreStep
    public let completed: Bool

    public init(stepIndex: Int, stepCount: Int, step: RestoreStep, completed: Bool) {
        self.stepIndex = stepIndex
        self.stepCount = stepCount
        self.step = step
        self.completed = completed
    }
}

/// Executes a RestorePlan on disk. Each write goes through a same-directory temp file and rename; missing files are recreated exclusively.
/// Not `Sendable`: `apply` is called synchronously from the owning actor and its callbacks never escape.
public struct RestoreExecutor {
    public let reader: StableReader
    /// nil unless the caller wants progress.
    public var onProgress: ((RestoreProgress) -> Void)?

    public init(
        reader: StableReader = StableReader(),
        onProgress: ((RestoreProgress) -> Void)? = nil
    ) {
        self.reader = reader
        self.onProgress = onProgress
    }

    /// - Parameters:
    ///   - unitRoot: the directory that `relativePath`s are joined to. For a file unit pass the file's parent directory (the step's relativePath is then the basename).
    ///   - currentDigest: the unit manifest digest the caller just verified on disk (for a resumed plan, its candidate digest).
    ///   - resumeFrom: skip the first `resumeFrom` steps, which are already completed on disk and must have been checked with `verifyCompletedSteps`. Progress callbacks are only emitted for the steps that run, with their absolute plan index.
    ///   - content: returns the stored bytes for `targetDigest`; nil means the baseline object is missing.
    ///   - archive: receives the bytes of every file about to be deleted or overwritten, before that happens ("封存待撤回内容").
    public func apply(
        _ plan: RestorePlan,
        unitRoot: String,
        currentDigest: String,
        resumeFrom stepIndex: Int = 0,
        content: (String) throws -> Data?,
        archive: (String, Data) throws -> Void
    ) throws {
        guard currentDigest == plan.candidateDigest else {
            throw GateFSError.busy("unit changed since the plan was made")
        }
        let start = min(max(stepIndex, 0), plan.steps.count)

        for (index, step) in plan.steps.enumerated() where index >= start {
            onProgress?(
                RestoreProgress(stepIndex: index, stepCount: plan.steps.count, step: step, completed: false)
            )
            try execute(step, unitRoot: unitRoot, content: content, archive: archive)
            onProgress?(
                RestoreProgress(stepIndex: index, stepCount: plan.steps.count, step: step, completed: true)
            )
        }
    }

    /// Checks that the steps with index `< stepCount` already left the disk in their completed state:
    /// restored/recreated files hold `targetDigest`, removed added files are gone, and recreated/removed
    /// directories exist or are absent as their action requires. Throws `GateFSError.busy` on the first mismatch.
    public func verifyCompletedSteps(_ plan: RestorePlan, unitRoot: String, stepCount: Int) throws {
        let limit = min(max(stepCount, 0), plan.steps.count)
        for index in 0..<limit {
            let step = plan.steps[index]
            let path = Self.join(unitRoot, step.relativePath)
            let completed: Bool
            switch step.action {
            case .removeAdded:
                completed = !Self.exists(path)
            case .restoreModified:
                completed = Self.fileDigest(reader: reader, atPath: path) == step.targetDigest
            case .recreateMissing:
                if step.isDirectory {
                    completed = Self.isDirectory(path)
                } else {
                    completed = Self.fileDigest(reader: reader, atPath: path) == step.targetDigest
                }
            case .setExecutable:
                if let attributes = try? PathInspector.attributes(atPath: path),
                   attributes.type == .file,
                   attributes.executable == step.executable,
                   let digest = Self.fileDigest(reader: reader, atPath: path)
                {
                    completed = digest == step.expectedCurrentDigest
                } else {
                    completed = false
                }
            }
            guard completed else {
                throw GateFSError.busy("step \(index) \(step.relativePath) is not in its completed state")
            }
        }
    }

    // MARK: - Step execution

    private func execute(
        _ step: RestoreStep,
        unitRoot: String,
        content: (String) throws -> Data?,
        archive: (String, Data) throws -> Void
    ) throws {
        switch step.action {
        case .removeAdded:
            if step.isDirectory {
                try removeAddedDirectory(step, unitRoot: unitRoot)
            } else {
                try removeAddedFile(step, unitRoot: unitRoot, archive: archive)
            }
        case .restoreModified:
            try restoreModifiedFile(step, unitRoot: unitRoot, content: content, archive: archive)
        case .recreateMissing:
            if step.isDirectory {
                try recreateMissingDirectory(step, unitRoot: unitRoot)
            } else {
                try recreateMissingFile(step, unitRoot: unitRoot, content: content)
            }
        case .setExecutable:
            try setExecutableBit(step, unitRoot: unitRoot)
        }
    }

    private func removeAddedFile(
        _ step: RestoreStep,
        unitRoot: String,
        archive: (String, Data) throws -> Void
    ) throws {
        let path = Self.join(unitRoot, step.relativePath)
        let current: Data
        do {
            current = try reader.readFile(atPath: path).data
        } catch {
            throw GateFSError.ioFailure(
                "added file vanished before removal: \(step.relativePath): \(Self.message(for: error))"
            )
        }
        guard Digesting.sha256Hex(current) == step.expectedCurrentDigest else {
            throw GateFSError.busy("added file changed since the plan: \(step.relativePath)")
        }
        try archive(step.relativePath, current)
        guard unlink(path) == 0 else {
            throw Self.posixError(errno, operation: "unlink", path: path)
        }
    }

    private func removeAddedDirectory(_ step: RestoreStep, unitRoot: String) throws {
        let path = Self.join(unitRoot, step.relativePath)
        let children = try PathInspector.childNames(atPath: path)
        guard children.isEmpty else {
            // Unknown content stays untouched; the caller investigates.
            throw GateFSError.ioFailure("unknown or changed content in added directory: \(step.relativePath)")
        }
        guard rmdir(path) == 0 else {
            throw Self.posixError(errno, operation: "rmdir", path: path)
        }
    }

    private func restoreModifiedFile(
        _ step: RestoreStep,
        unitRoot: String,
        content: (String) throws -> Data?,
        archive: (String, Data) throws -> Void
    ) throws {
        let path = Self.join(unitRoot, step.relativePath)
        let currentContent = try reader.readFile(atPath: path)
        guard Digesting.sha256Hex(currentContent.data) == step.expectedCurrentDigest else {
            throw GateFSError.busy("file changed since the plan: \(step.relativePath)")
        }
        try archive(step.relativePath, currentContent.data)
        let target = try Self.loadTarget(for: step, content: content)
        try Self.replaceFile(
            atPath: path,
            with: target,
            mode: Self.resolveMode(step, current: currentContent.attributes.mode & 0o777)
        )
    }

    private func recreateMissingDirectory(_ step: RestoreStep, unitRoot: String) throws {
        let path = Self.join(unitRoot, step.relativePath)
        guard mkdir(path, 0o755) == 0 else {
            let code = errno
            if code == EEXIST {
                throw GateFSError.ioFailure("missing directory reappeared: \(step.relativePath)")
            }
            throw Self.posixError(code, operation: "mkdir", path: path)
        }
    }

    private func recreateMissingFile(
        _ step: RestoreStep,
        unitRoot: String,
        content: (String) throws -> Data?
    ) throws {
        let path = Self.join(unitRoot, step.relativePath)
        let mode = Self.resolveMode(step, current: nil)
        let fd = path.withCString { open($0, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, mode) }
        guard fd >= 0 else {
            let code = errno
            if code == EEXIST {
                throw GateFSError.ioFailure("missing file reappeared: \(step.relativePath)")
            }
            throw Self.posixError(code, operation: "open", path: path)
        }
        var fdClosed = false
        defer {
            if !fdClosed { _ = close(fd) }
        }
        do {
            // Force the requested mode regardless of the process umask.
            guard fchmod(fd, mode) == 0 else {
                throw Self.posixError(errno, operation: "fchmod", path: path)
            }
            let target = try Self.loadTarget(for: step, content: content)
            try Self.writeAll(target, to: fd, path: path)
            guard fsync(fd) == 0 else {
                throw Self.posixError(errno, operation: "fsync", path: path)
            }
            let closeResult = close(fd)
            fdClosed = true
            guard closeResult == 0 else {
                throw Self.posixError(errno, operation: "close", path: path)
            }
            try Self.fsyncDirectory(Self.directoryName(of: path))
        } catch {
            // This inode was created exclusively by us, so removing it restores the missing state.
            _ = unlink(path)
            throw error
        }
    }

    private func setExecutableBit(_ step: RestoreStep, unitRoot: String) throws {
        let path = Self.join(unitRoot, step.relativePath)
        let currentContent = try reader.readFile(atPath: path)
        guard Digesting.sha256Hex(currentContent.data) == step.expectedCurrentDigest else {
            throw GateFSError.busy("file changed since the plan: \(step.relativePath)")
        }
        let mode = Self.resolveMode(step, current: currentContent.attributes.mode & 0o777)
        guard chmod(path, mode) == 0 else {
            throw Self.posixError(errno, operation: "chmod", path: path)
        }
    }

    // MARK: - File helpers

    /// Permission bits for a file the step writes: the recorded baseline mode when there is one, otherwise
    /// the mode of the file being replaced (baselines that predate mode recording), otherwise 0o600 so a
    /// sensitive file is never widened. The executable bits always follow the step.
    private static func resolveMode(_ step: RestoreStep, current: UInt16?) -> mode_t {
        let base = mode_t(step.mode ?? current ?? 0o600)
        return (base & ~mode_t(0o111)) | (step.executable ? mode_t(0o111) : 0)
    }

    private static func loadTarget(
        for step: RestoreStep,
        content: (String) throws -> Data?
    ) throws -> Data {
        guard let target = try content(step.targetDigest) else {
            throw GateFSError.storageFailure("baseline object missing: \(step.targetDigest)")
        }
        guard Digesting.sha256Hex(target) == step.targetDigest else {
            throw GateFSError.storageFailure("baseline object corrupt: \(step.targetDigest)")
        }
        return target
    }

    /// Same-directory temp file → writeAll → fsync → fchmod → close → rename → fsync directory.
    private static func replaceFile(atPath path: String, with data: Data, mode: mode_t) throws {
        let directory = directoryName(of: path)

        var template = Array((directory + "/.gatefs-restore.XXXXXX").utf8CString)
        let fd = template.withUnsafeMutableBufferPointer { buffer in
            guard let base = buffer.baseAddress else {
                errno = EINVAL
                return Int32(-1)
            }
            return mkstemp(base)
        }
        guard fd >= 0 else {
            throw posixError(errno, operation: "mkstemp", path: directory)
        }
        let temporaryBytes = template.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
        let temporaryPath = String(decoding: temporaryBytes, as: UTF8.self)

        var fdClosed = false
        defer {
            if !fdClosed { _ = close(fd) }
        }
        do {
            try writeAll(data, to: fd, path: temporaryPath)
            guard fsync(fd) == 0 else {
                throw posixError(errno, operation: "fsync", path: temporaryPath)
            }
            guard fchmod(fd, mode) == 0 else {
                throw posixError(errno, operation: "fchmod", path: temporaryPath)
            }
            let closeResult = close(fd)
            fdClosed = true
            guard closeResult == 0 else {
                throw posixError(errno, operation: "close", path: temporaryPath)
            }
            guard rename(temporaryPath, path) == 0 else {
                throw posixError(errno, operation: "rename", path: path)
            }
            try fsyncDirectory(directory)
        } catch {
            _ = unlink(temporaryPath)
            throw error
        }
    }

    private static func writeAll(_ data: Data, to fd: Int32, path: String) throws {
        try data.withUnsafeBytes { buffer in
            guard let base = buffer.baseAddress else { return }
            var offset = 0
            var remaining = buffer.count
            while remaining > 0 {
                let written = write(fd, base.advanced(by: offset), remaining)
                if written < 0 {
                    if errno == EINTR { continue }
                    throw posixError(errno, operation: "write", path: path)
                }
                if written == 0 {
                    throw GateFSError.ioFailure("write failed for \(path): no progress")
                }
                offset += written
                remaining -= written
            }
        }
    }

    private static func fsyncDirectory(_ directory: String) throws {
        let fd = directory.withCString { open($0, O_RDONLY | O_CLOEXEC) }
        guard fd >= 0 else {
            throw posixError(errno, operation: "open", path: directory)
        }
        defer { _ = close(fd) }
        guard fsync(fd) == 0 else {
            throw posixError(errno, operation: "fsync", path: directory)
        }
    }

    private static func join(_ root: String, _ relativePath: String) -> String {
        root.hasSuffix("/") ? root + relativePath : root + "/" + relativePath
    }

    private static func exists(_ path: String) -> Bool {
        (try? PathInspector.attributes(atPath: path)) != nil
    }

    private static func isDirectory(_ path: String) -> Bool {
        (try? PathInspector.attributes(atPath: path))?.type == .directory
    }

    private static func fileDigest(reader: StableReader, atPath path: String) -> String? {
        guard let content = try? reader.readFile(atPath: path) else { return nil }
        return Digesting.sha256Hex(content.data)
    }

    private static func directoryName(of path: String) -> String {
        guard let slash = path.lastIndex(of: "/") else { return "." }
        let prefix = path[..<slash]
        return prefix.isEmpty ? "/" : String(prefix)
    }

    // MARK: - Error mapping

    /// Local copy of PosixErrorMapping.map, which is internal to GateFSLocal.
    private static func posixError(_ code: Int32, operation: String, path: String) -> GateFSError {
        switch code {
        case ELOOP:
            return .unsupported("symbolic link loop at \(path)")
        case ENOSPC:
            return .ioFailure("disk full: \(operation) \(path)")
        default:
            return .ioFailure("\(operation) failed for \(path): \(String(cString: strerror(code)))")
        }
    }

    private static func message(for error: Error) -> String {
        guard let gatefsError = error as? GateFSError else {
            return String(describing: error)
        }
        switch gatefsError {
        case .invalidArgument(let message),
             .unsupported(let message),
             .serviceUnavailable(let message),
             .unauthorized(let message),
             .storageFailure(let message),
             .ioFailure(let message),
             .busy(let message),
             .timedOut(let message):
            return message
        case .revisionConflict(let revision):
            return "revision conflict for change \(revision.changeID)"
        }
    }
}
