import Foundation
import GateFSContracts

/// One immediate child of a rule root, as seen by the unit planner.
public struct ChildEntry: Sendable, Hashable {
    /// File name within the rule root, no slashes.
    public let name: String
    public let isDirectory: Bool

    public init(name: String, isDirectory: Bool) {
        self.name = name
        self.isDirectory = isDirectory
    }
}

/// Splits a rule into independently tracked units.
public enum UnitPlanner {
    /// Units for a rule given the immediate children of its root.
    /// - `.file` and `.directory`: exactly one unit, `""`, regardless of `children` (pass `[]`).
    /// - `.skillsRoot`: every child directory becomes a unit named by its name; every loose child file becomes a unit of its own with the same name. Result sorted by name.
    public static func units(for kind: TargetKind, children: [ChildEntry]) -> [String] {
        switch kind {
        case .file, .directory:
            return [""]
        case .skillsRoot:
            return children
                .map(\.name)
                .sorted { $0.utf8.lexicographicallyPrecedes($1.utf8) }
        }
    }
}
