import Foundation
import GateFSContracts

/// The disk operation a restore step performs.
public enum RestoreAction: String, Codable, Sendable, Hashable {
    /// Remove a file or directory the candidate added.
    case removeAdded
    /// Replace a modified file's bytes with the baseline bytes.
    case restoreModified
    /// Recreate a file or directory the candidate removed.
    case recreateMissing
    /// Flip only the executable bit of a file whose bytes did not change.
    case setExecutable
}

/// One ordered disk mutation that moves a unit back toward its baseline.
public struct RestoreStep: Codable, Sendable, Hashable {
    public let action: RestoreAction
    /// Relative to the unit root; a file unit's only path is its basename.
    public let relativePath: String
    public let isDirectory: Bool
    /// Digest the object must have right before the step runs. Empty for directories and for recreateMissing.
    public let expectedCurrentDigest: String
    /// Digest of the bytes to write. Empty unless the step writes a file.
    public let targetDigest: String
    /// Executable bit the file must end with. False for directories.
    public let executable: Bool
    /// Permission bits (0o777) the file must end with; nil when the step writes no file or the baseline predates mode recording.
    public let mode: UInt16?

    public init(
        action: RestoreAction,
        relativePath: String,
        isDirectory: Bool,
        expectedCurrentDigest: String,
        targetDigest: String,
        executable: Bool,
        mode: UInt16? = nil
    ) {
        self.action = action
        self.relativePath = relativePath
        self.isDirectory = isDirectory
        self.expectedCurrentDigest = expectedCurrentDigest
        self.targetDigest = targetDigest
        self.executable = executable
        self.mode = mode
    }
}

/// An ordered list of steps that reverts one change to its baseline.
public struct RestorePlan: Codable, Sendable, Hashable {
    public let changeID: UUID
    public let baselineDigest: String
    public let candidateDigest: String
    public let steps: [RestoreStep]

    public init(
        changeID: UUID,
        baselineDigest: String,
        candidateDigest: String,
        steps: [RestoreStep]
    ) {
        self.changeID = changeID
        self.baselineDigest = baselineDigest
        self.candidateDigest = candidateDigest
        self.steps = steps
    }
}

/// Turns a baseline and candidate manifest into an ordered restore plan.
public enum RestorePlanner {
    /// Ordered so every step's preconditions are met by the steps before it:
    /// 1. removeAdded files (deepest paths first)
    /// 2. removeAdded directories, deepest first
    /// 3. restoreModified files (bytes differ)
    /// 4. recreateMissing directories, shallowest first
    /// 5. recreateMissing files
    /// 6. setExecutable (bytes identical, bit differs)
    /// A path that switched between file and directory shows up as removal + addition and follows the same rules.
    public static func makePlan(changeID: UUID, baseline: Manifest, candidate: Manifest) -> RestorePlan {
        let diff = ManifestDiff.compare(baseline: baseline, candidate: candidate)

        var removeAddedFiles: [RestoreStep] = []
        var removeAddedDirectories: [RestoreStep] = []
        var restoreModifiedFiles: [RestoreStep] = []
        var recreateMissingDirectories: [RestoreStep] = []
        var recreateMissingFiles: [RestoreStep] = []
        var setExecutableSteps: [RestoreStep] = []

        for change in diff.changes {
            let path = change.relativePath
            switch change.kind {
            case .added:
                if change.isDirectory {
                    removeAddedDirectories.append(
                        RestoreStep(
                            action: .removeAdded,
                            relativePath: path,
                            isDirectory: true,
                            expectedCurrentDigest: "",
                            targetDigest: "",
                            executable: false
                        )
                    )
                } else {
                    let candidateEntry = candidate.entry(at: path)
                    removeAddedFiles.append(
                        RestoreStep(
                            action: .removeAdded,
                            relativePath: path,
                            isDirectory: false,
                            expectedCurrentDigest: candidateEntry?.digest ?? "",
                            targetDigest: "",
                            executable: false
                        )
                    )
                }
            case .removed:
                if change.isDirectory {
                    recreateMissingDirectories.append(
                        RestoreStep(
                            action: .recreateMissing,
                            relativePath: path,
                            isDirectory: true,
                            expectedCurrentDigest: "",
                            targetDigest: "",
                            executable: false
                        )
                    )
                } else {
                    let baselineEntry = baseline.entry(at: path)
                    recreateMissingFiles.append(
                        RestoreStep(
                            action: .recreateMissing,
                            relativePath: path,
                            isDirectory: false,
                            expectedCurrentDigest: "",
                            targetDigest: baselineEntry?.digest ?? "",
                            executable: baselineEntry?.executable ?? false,
                            mode: baselineEntry?.mode
                        )
                    )
                }
            case .modified:
                // The diff only reports modified files, so both entries are guaranteed to exist.
                guard let baselineEntry = baseline.entry(at: path),
                      let candidateEntry = candidate.entry(at: path)
                else { continue }
                if baselineEntry.digest == candidateEntry.digest {
                    setExecutableSteps.append(
                        RestoreStep(
                            action: .setExecutable,
                            relativePath: path,
                            isDirectory: false,
                            expectedCurrentDigest: baselineEntry.digest,
                            targetDigest: "",
                            executable: baselineEntry.executable,
                            mode: baselineEntry.mode
                        )
                    )
                } else {
                    restoreModifiedFiles.append(
                        RestoreStep(
                            action: .restoreModified,
                            relativePath: path,
                            isDirectory: false,
                            expectedCurrentDigest: candidateEntry.digest,
                            targetDigest: baselineEntry.digest,
                            executable: baselineEntry.executable,
                            mode: baselineEntry.mode
                        )
                    )
                }
            }
        }

        let steps = sortedByDepth(removeAddedFiles, deepestFirst: true)
            + sortedByDepth(removeAddedDirectories, deepestFirst: true)
            + restoreModifiedFiles
            + sortedByDepth(recreateMissingDirectories, deepestFirst: false)
            + recreateMissingFiles
            + setExecutableSteps

        return RestorePlan(
            changeID: changeID,
            baselineDigest: baseline.digest,
            candidateDigest: candidate.digest,
            steps: steps
        )
    }

    /// Depth is the number of "/" separators in the relative path.
    private static func depth(of path: String) -> Int {
        path.reduce(into: 0) { count, character in
            if character == "/" { count += 1 }
        }
    }

    private static func sortedByDepth(_ steps: [RestoreStep], deepestFirst: Bool) -> [RestoreStep] {
        steps.sorted { lhs, rhs in
            let lhsDepth = depth(of: lhs.relativePath)
            let rhsDepth = depth(of: rhs.relativePath)
            if lhsDepth != rhsDepth {
                return deepestFirst ? lhsDepth > rhsDepth : lhsDepth < rhsDepth
            }
            return lhs.relativePath.utf8.lexicographicallyPrecedes(rhs.relativePath.utf8)
        }
    }
}
