import Foundation

/// One line of a line-level text diff.
public struct TextDiffLine: Codable, Sendable, Hashable {
    public enum Kind: String, Codable, Sendable { case context, added, removed }

    public let kind: Kind
    /// Already passed through Redaction.
    public let text: String
    /// 1-based; nil for added lines.
    public let oldLineNumber: Int?
    /// 1-based; nil for removed lines.
    public let newLineNumber: Int?

    public init(kind: Kind, text: String, oldLineNumber: Int?, newLineNumber: Int?) {
        self.kind = kind
        self.text = text
        self.oldLineNumber = oldLineNumber
        self.newLineNumber = newLineNumber
    }
}

/// Line-level diff of two texts plus redaction of likely secrets.
public struct TextDiff: Codable, Sendable, Hashable {
    public let lines: [TextDiffLine]

    public var added: Int {
        lines.filter { $0.kind == .added }.count
    }

    public var removed: Int {
        lines.filter { $0.kind == .removed }.count
    }

    public init(lines: [TextDiffLine]) {
        self.lines = lines
    }

    /// Line diff by longest common subsequence. Inputs are split on "\n" keeping line content without the terminator;
    /// a trailing newline simply means no extra empty last line. Beyond 2000 lines on either side the diff degrades to
    /// "everything removed, everything added" so the UI never blocks on a huge file.
    /// Comparisons use raw lines; every emitted line passes through `Redaction.redact`.
    public static func make(old: String, new: String) -> TextDiff {
        let oldLines = splitLines(old)
        let newLines = splitLines(new)
        let oldCount = oldLines.count
        let newCount = newLines.count

        if oldCount > 2000 || newCount > 2000 {
            var lines: [TextDiffLine] = []
            lines.reserveCapacity(oldCount + newCount)
            for (index, text) in oldLines.enumerated() {
                lines.append(
                    TextDiffLine(kind: .removed, text: Redaction.redact(text), oldLineNumber: index + 1, newLineNumber: nil)
                )
            }
            for (index, text) in newLines.enumerated() {
                lines.append(
                    TextDiffLine(kind: .added, text: Redaction.redact(text), oldLineNumber: nil, newLineNumber: index + 1)
                )
            }
            return TextDiff(lines: lines)
        }

        // Suffix LCS table: dp[i][j] = LCS length of oldLines[i...] and newLines[j...].
        var dp = Array(repeating: Array(repeating: 0, count: newCount + 1), count: oldCount + 1)
        if oldCount > 0 && newCount > 0 {
            for i in stride(from: oldCount - 1, through: 0, by: -1) {
                for j in stride(from: newCount - 1, through: 0, by: -1) {
                    if oldLines[i] == newLines[j] {
                        dp[i][j] = dp[i + 1][j + 1] + 1
                    } else {
                        dp[i][j] = max(dp[i + 1][j], dp[i][j + 1])
                    }
                }
            }
        }

        var lines: [TextDiffLine] = []
        var i = 0
        var j = 0
        while i < oldCount && j < newCount {
            if oldLines[i] == newLines[j] {
                lines.append(
                    TextDiffLine(kind: .context, text: Redaction.redact(oldLines[i]), oldLineNumber: i + 1, newLineNumber: j + 1)
                )
                i += 1
                j += 1
            } else if dp[i + 1][j] >= dp[i][j + 1] {
                // Ties prefer removal first so a changed line reads as removed then added.
                lines.append(
                    TextDiffLine(kind: .removed, text: Redaction.redact(oldLines[i]), oldLineNumber: i + 1, newLineNumber: nil)
                )
                i += 1
            } else {
                lines.append(
                    TextDiffLine(kind: .added, text: Redaction.redact(newLines[j]), oldLineNumber: nil, newLineNumber: j + 1)
                )
                j += 1
            }
        }
        while i < oldCount {
            lines.append(
                TextDiffLine(kind: .removed, text: Redaction.redact(oldLines[i]), oldLineNumber: i + 1, newLineNumber: nil)
            )
            i += 1
        }
        while j < newCount {
            lines.append(
                TextDiffLine(kind: .added, text: Redaction.redact(newLines[j]), oldLineNumber: nil, newLineNumber: j + 1)
            )
            j += 1
        }
        return TextDiff(lines: lines)
    }

    /// Splits on "\n" keeping any "\r" at line ends; a single trailing newline adds no empty last line.
    /// Scalar-level split so "\r\n" stays one pair and "a\r" is not merged with the next line by grapheme clustering.
    private static func splitLines(_ text: String) -> [String] {
        guard !text.isEmpty else { return [] }
        var parts = text.unicodeScalars
            .split(separator: "\n" as Unicode.Scalar, omittingEmptySubsequences: false)
            .map { String($0) }
        if text.unicodeScalars.last == "\n" as Unicode.Scalar, parts.last == "" {
            parts.removeLast()
        }
        return parts
    }
}

/// Masks the value of a likely secret on a single line of text.
public enum Redaction {
    private static let mask = "••••••••"

    private static let substringKeywords = [
        "token", "secret", "password", "passwd", "api_key", "apikey",
        "authorization", "auth", "credential", "private",
    ]

    /// Masks the value of a likely secret on one line. Matches `key`, `KEY`, `Key` styles whose name contains
    /// token / secret / password / passwd / api_key / apikey / authorization / auth / credential / private / key
    /// (whole word for "key", substring otherwise, case-insensitive) in either JSON/TOML form `name : "value"` / `name = "value"` / `name = value`
    /// or shell form `export NAME=value`. The value becomes "••••••••". Lines without a match are returned unchanged.
    public static func redact(_ line: String) -> String {
        guard let regex = try? NSRegularExpression(
            pattern: #"^(\s*(?:export\s+)?["']?)([A-Za-z0-9_.\-]+)(["']?\s*[:=]\s*)(.*)$"#
        ) else {
            return line
        }
        let ns = line as NSString
        let fullRange = NSRange(location: 0, length: ns.length)
        guard let match = regex.firstMatch(in: line, options: [], range: fullRange),
              match.numberOfRanges >= 5
        else {
            return line
        }
        let name = ns.substring(with: match.range(at: 2))
        guard isSecretName(name) else { return line }
        let valueRange = match.range(at: 4)
        let value = ns.substring(with: valueRange)
        guard let masked = maskValue(value) else { return line }
        return ns.replacingCharacters(in: valueRange, with: masked)
    }

    private static func isSecretName(_ name: String) -> Bool {
        let lower = name.lowercased()
        if substringKeywords.contains(where: { lower.contains($0) }) {
            return true
        }
        return containsWholeWord(lower, word: "key")
    }

    private static func containsWholeWord(_ text: String, word: String) -> Bool {
        let chars = Array(text)
        let needle = Array(word)
        guard chars.count >= needle.count else { return false }
        for start in 0...(chars.count - needle.count) {
            guard Array(chars[start..<(start + needle.count)]) == needle else { continue }
            let beforeOK = start == 0 || !isWordChar(chars[start - 1])
            let afterIndex = start + needle.count
            let afterOK = afterIndex == chars.count || !isWordChar(chars[afterIndex])
            if beforeOK && afterOK { return true }
        }
        return false
    }

    private static func isWordChar(_ character: Character) -> Bool {
        character.isLetter || character.isNumber
    }

    /// Replaces the value portion, keeping surrounding quotes, separators and trailing punctuation intact.
    private static func maskValue(_ value: String) -> String? {
        guard let first = value.first else { return nil }
        if first == "\"" || first == "'" {
            var index = value.index(after: value.startIndex)
            while index < value.endIndex {
                let character = value[index]
                if character == "\\" {
                    index = value.index(after: index)
                    if index == value.endIndex { break }
                    index = value.index(after: index)
                    continue
                }
                if character == first {
                    let innerStart = value.index(after: value.startIndex)
                    guard innerStart < index else { return nil }
                    return String(first) + mask + String(value[index...])
                }
                index = value.index(after: index)
            }
            // Unterminated quote: mask everything after the opening quote.
            return String(first) + mask
        }
        // Bare value: mask the non-whitespace content, keep trailing whitespace.
        guard let lastNonSpace = value.lastIndex(where: { !$0.isWhitespace }) else { return nil }
        let trailing = value[value.index(after: lastNonSpace)...]
        return mask + trailing
    }
}
