import Foundation

/// The protection policy chosen for a rule.
public enum Policy: Codable, Sendable, Hashable {
    case block
    case monitor
    case manual
    case autoRevert(seconds: Int)
}

extension Policy {
    /// The value used in CLI JSON `mode` fields: "block", "monitor", "manual", "auto-revert".
    public var modeString: String {
        switch self {
        case .block:
            "block"
        case .monitor:
            "monitor"
        case .manual:
            "manual"
        case .autoRevert:
            "auto-revert"
        }
    }

    /// Seconds for `.autoRevert`, nil otherwise.
    public var revertDelay: Int? {
        guard case .autoRevert(let seconds) = self else { return nil }
        return seconds
    }
}
