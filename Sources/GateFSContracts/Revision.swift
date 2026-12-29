import Foundation

/// The version of a pending change that a user decision must match.
public struct Revision: Codable, Sendable, Hashable {
    public let changeID: UUID
    public let generation: UInt64
    public let manifestDigest: String

    public init(changeID: UUID, generation: UInt64, manifestDigest: String) {
        self.changeID = changeID
        self.generation = generation
        self.manifestDigest = manifestDigest
    }
}

/// The user's decision on a pending change.
public enum Decision: String, Codable, Sendable { case accept, revert }
