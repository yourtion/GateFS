import Foundation

/// The shape of a protected target path.
public enum TargetKind: String, Codable, Sendable, Hashable {
    case skillsRoot = "skills"
    case directory
    case file
}
