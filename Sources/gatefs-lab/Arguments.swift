import Foundation

/// A command-line usage error (exit 2, printed with a short usage hint).
struct UsageError: Error {
    let message: String
}

/// Minimal hand-written parser: positional values, "--key value" options and boolean switches.
struct Arguments {
    let positional: [String]
    /// Option values keyed by the flag name including the leading "--".
    let options: [String: String]
    /// Switches that take no value, such as "--json".
    let flags: Set<String>

    init(_ raw: [String], flagNames: Set<String>) throws {
        var positional: [String] = []
        var options: [String: String] = [:]
        var flags: Set<String> = []
        var index = 0
        while index < raw.count {
            let token = raw[index]
            if token.hasPrefix("--") && token.count > 2 {
                if flagNames.contains(token) {
                    flags.insert(token)
                    index += 1
                    continue
                }
                // A "--key" that is not a known switch must be followed by a value.
                guard index + 1 < raw.count, !raw[index + 1].hasPrefix("--") else {
                    throw UsageError(message: "missing value for \(token)")
                }
                options[token] = raw[index + 1]
                index += 2
            } else {
                positional.append(token)
                index += 1
            }
        }
        self.positional = positional
        self.options = options
        self.flags = flags
    }

    func string(_ key: String) -> String? {
        options[key]
    }

    func int(_ key: String) throws -> Int? {
        guard let raw = options[key] else { return nil }
        guard let value = Int(raw) else {
            throw UsageError(message: "expected an integer for \(key), got '\(raw)'")
        }
        return value
    }

    func bool(_ key: String) -> Bool {
        flags.contains(key)
    }
}
