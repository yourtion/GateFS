import Testing
import GateFSCore

@Test func identical_allContext() {
    let diff = TextDiff.make(old: "a\nb\nc\n", new: "a\nb\nc\n")
    #expect(diff.added == 0)
    #expect(diff.removed == 0)
    #expect(diff.lines.count == 3)
    #expect(diff.lines.allSatisfy { $0.kind == .context })
    #expect(diff.lines.map(\.text) == ["a", "b", "c"])
    #expect(diff.lines.map(\.oldLineNumber) == [1, 2, 3])
    #expect(diff.lines.map(\.newLineNumber) == [1, 2, 3])
}

@Test func oneLineAdded() {
    let diff = TextDiff.make(old: "a\nc\n", new: "a\nb\nc\n")
    #expect(diff.added == 1)
    #expect(diff.removed == 0)
    #expect(diff.lines.map(\.kind) == [.context, .added, .context])
    #expect(diff.lines.map(\.text) == ["a", "b", "c"])
    let added = diff.lines[1]
    #expect(added.oldLineNumber == nil)
    #expect(added.newLineNumber == 2)
    #expect(diff.lines[2].oldLineNumber == 2)
    #expect(diff.lines[2].newLineNumber == 3)
}

@Test func oneLineRemoved() {
    let diff = TextDiff.make(old: "a\nb\nc\n", new: "a\nc\n")
    #expect(diff.added == 0)
    #expect(diff.removed == 1)
    #expect(diff.lines.map(\.kind) == [.context, .removed, .context])
    #expect(diff.lines.map(\.text) == ["a", "b", "c"])
    let removed = diff.lines[1]
    #expect(removed.oldLineNumber == 2)
    #expect(removed.newLineNumber == nil)
    #expect(diff.lines[2].oldLineNumber == 3)
    #expect(diff.lines[2].newLineNumber == 2)
}

@Test func oneLineChanged_removedThenAdded() {
    let diff = TextDiff.make(old: "a\nb\nc\n", new: "a\nB\nc\n")
    #expect(diff.added == 1)
    #expect(diff.removed == 1)
    #expect(diff.lines.map(\.kind) == [.context, .removed, .added, .context])
    #expect(diff.lines.map(\.text) == ["a", "b", "B", "c"])
    #expect(diff.lines[1].oldLineNumber == 2)
    #expect(diff.lines[1].newLineNumber == nil)
    #expect(diff.lines[2].oldLineNumber == nil)
    #expect(diff.lines[2].newLineNumber == 2)
}

@Test func multiLine_blockMoveProducesContext() {
    let old = "l1\nl2\nl3\nl4\n"
    let new = "l1\nl2\nx1\nx2\nx3\nl3\nl4\n"
    let diff = TextDiff.make(old: old, new: new)
    #expect(diff.lines.map(\.kind) == [
        .context, .context, .added, .added, .added, .context, .context,
    ])
    #expect(diff.lines.map(\.text) == ["l1", "l2", "x1", "x2", "x3", "l3", "l4"])
    #expect(diff.added == 3)
    #expect(diff.removed == 0)
}

@Test func lineNumbers_areOneBasedAndCorrect() {
    let old = "one\ntwo\nthree\nfour\nfive\n"
    let new = "one\nTWO\nthree\nfour\nFIVE\n"
    let diff = TextDiff.make(old: old, new: new)
    let expected: [(TextDiffLine.Kind, String, Int?, Int?)] = [
        (.context, "one", 1, 1),
        (.removed, "two", 2, nil),
        (.added, "TWO", nil, 2),
        (.context, "three", 3, 3),
        (.context, "four", 4, 4),
        (.removed, "five", 5, nil),
        (.added, "FIVE", nil, 5),
    ]
    #expect(diff.lines.count == expected.count)
    for (index, item) in expected.enumerated() {
        let line = diff.lines[index]
        #expect(line.kind == item.0)
        #expect(line.text == item.1)
        #expect(line.oldLineNumber == item.2)
        #expect(line.newLineNumber == item.3)
    }
}

@Test func trailingNewline_noPhantomEmptyLine() {
    let withNewline = TextDiff.make(old: "a\nb\n", new: "a\nb")
    #expect(withNewline.lines.count == 2)
    #expect(withNewline.added == 0)
    #expect(withNewline.removed == 0)
    #expect(withNewline.lines.map(\.text) == ["a", "b"])

    let withoutNewline = TextDiff.make(old: "a\nb", new: "a\nb\n")
    #expect(withoutNewline.lines.count == 2)
    #expect(withoutNewline.lines.allSatisfy { $0.kind == .context })

    let empty = TextDiff.make(old: "", new: "")
    #expect(empty.lines.isEmpty)
    let added = TextDiff.make(old: "", new: "x\n")
    #expect(added.lines.map(\.text) == ["x"])
    #expect(added.added == 1)
}

@Test func crlf_preserved() {
    let diff = TextDiff.make(old: "a\r\nb\r\n", new: "a\r\nB\r\n")
    #expect(diff.lines.count == 3)
    #expect(diff.lines[0].kind == .context)
    #expect(diff.lines[0].text == "a\r")
    #expect(diff.lines[1].kind == .removed)
    #expect(diff.lines[1].text == "b\r")
    #expect(diff.lines[1].oldLineNumber == 2)
    #expect(diff.lines[2].kind == .added)
    #expect(diff.lines[2].text == "B\r")
    #expect(diff.lines[2].newLineNumber == 2)
    #expect(diff.lines.allSatisfy { $0.text.hasSuffix("\r") })
}

@Test func degradesBeyond2000Lines() {
    let oldLines = (0..<2001).map { "old\($0)" }
    let newLines = (0..<2001).map { "new\($0)" }
    let diff = TextDiff.make(old: oldLines.joined(separator: "\n"), new: newLines.joined(separator: "\n"))
    #expect(diff.removed == 2001)
    #expect(diff.added == 2001)
    #expect(diff.lines.count == 4002)
    #expect(diff.lines.prefix(2001).allSatisfy { $0.kind == .removed })
    #expect(diff.lines.suffix(2001).allSatisfy { $0.kind == .added })
    #expect(diff.lines.allSatisfy { $0.kind != .context })
    #expect(diff.lines.first?.oldLineNumber == 1)
    #expect(diff.lines.first?.text == "old0")
    #expect(diff.lines[2001].newLineNumber == 1)
    #expect(diff.lines.last?.newLineNumber == 2001)
}

@Test func redact_jsonSecret() {
    #expect(Redaction.redact(#""api_key": "sk-123""#) == #""api_key": "••••••••""#)
    #expect(Redaction.redact(#"  "Authorization": "Bearer abc", "save": "yes""#) == #"  "Authorization": "••••••••", "save": "yes""#)
}

@Test func redact_shellExport() {
    #expect(Redaction.redact("export GITHUB_TOKEN=ghp_x") == "export GITHUB_TOKEN=••••••••")
    #expect(Redaction.redact("export API_KEY='abc123'") == "export API_KEY='••••••••'")
}

@Test func redact_tomlAndBare() {
    #expect(Redaction.redact("password = hunter2") == "password = ••••••••")
    #expect(Redaction.redact("Authorization: Bearer abc") == "Authorization: ••••••••")
    #expect(Redaction.redact("private_key = \"c2VjcmV0\"") == "private_key = \"••••••••\"")
}

@Test func redact_leavesOrdinaryLines() {
    // "key" only counts as a whole word: exact key names are masked...
    #expect(Redaction.redact(#""key": "x""#) == #""key": "••••••••""#)
    #expect(Redaction.redact("Key: value") == "Key: ••••••••")
    // ...but compound words and unrelated fields are left untouched.
    #expect(Redaction.redact(#""name": "demo""#) == #""name": "demo""#)
    #expect(Redaction.redact(#""keyboard": "x""#) == #""keyboard": "x""#)
    #expect(Redaction.redact("monkey = 1") == "monkey = 1")
    #expect(Redaction.redact(#"color = "red""#) == #"color = "red""#)
    #expect(Redaction.redact("title = \"key\"") == "title = \"key\"")
}

@Test func make_comparesRawLinesThenRedactsOutput() {
    let old = "api_key = \"sk-legit-111\"\nname = \"x\"\n"
    let new = "api_key = \"sk-attacker-222\"\nname = \"x\"\n"
    let diff = TextDiff.make(old: old, new: new)
    #expect(diff.removed == 1)
    #expect(diff.added == 1)
    let removed = diff.lines.first { $0.kind == .removed }
    #expect(removed?.text == "api_key = \"••••••••\"")
    #expect(removed?.oldLineNumber == 1)
    let added = diff.lines.first { $0.kind == .added }
    #expect(added?.text == "api_key = \"••••••••\"")
    #expect(added?.newLineNumber == 1)
    let context = diff.lines.first { $0.kind == .context }
    #expect(context?.text == "name = \"x\"")
}
