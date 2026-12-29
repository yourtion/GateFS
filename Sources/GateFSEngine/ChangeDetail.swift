import Foundation
import GateFSContracts

/// File-level view of one change, for the diff command and the UI.
public struct ChangeDetail: Codable, Sendable, Hashable {
    public let summary: ChangeSummary
    public let changes: [FileChange]
    /// Absolute path of the unit on disk.
    public let unitPath: String

    public init(summary: ChangeSummary, changes: [FileChange], unitPath: String) {
        self.summary = summary
        self.changes = changes
        self.unitPath = unitPath
    }
}
