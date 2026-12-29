import Foundation
import CryptoKit
import Testing
@testable import GateFSContracts

private func fileEntry(_ path: String, _ content: String, exec: Bool = false) -> ManifestEntry {
    let bytes = Data(content.utf8)
    let digest = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
    return ManifestEntry(relativePath: path, kind: .file, executable: exec, size: bytes.count, digest: digest)
}

private func sha256Hex(_ data: Data) -> String {
    SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
}

@Test func entriesAreSortedAndDigestIsOrderIndependent() {
    let a = fileEntry("a.md", "a")
    let b = fileEntry("b.md", "b")
    let first = Manifest(entries: [b, a])
    let second = Manifest(entries: [a, b])

    #expect(first.entries.map(\.relativePath) == ["a.md", "b.md"])
    #expect(first.digest == second.digest)
    #expect(first == second)
}

@Test func canonicalDataMatchesExpectedBytes() {
    let dir = ManifestEntry(relativePath: "sub", kind: .directory)
    let file = ManifestEntry(relativePath: "sub/x", kind: .file, executable: true, size: 3, digest: "abc")
    let data = Manifest.canonicalData(entries: [file, dir])

    let expected = "sub\u{0}directory\u{0}0\u{0}0\u{0}\nsub/x\u{0}file\u{0}1\u{0}3\u{0}abc\n"
    #expect(String(decoding: data, as: UTF8.self) == expected)
}

@Test func entryAtRelativePathHitsAndMisses() {
    let a = fileEntry("a.md", "a")
    let manifest = Manifest(entries: [a])

    #expect(manifest.entry(at: "a.md") == a)
    #expect(manifest.entry(at: "missing.md") == nil)
}

@Test func emptyManifestDigestMatchesEmptyCanonicalData() {
    let empty = Manifest.empty

    #expect(empty.entries.isEmpty)
    #expect(empty.digest == sha256Hex(Data()))
    #expect(Manifest(entries: []).digest == empty.digest)
}

@Test func mode_isMetadataExcludedFromDigestAndEquality() {
    let plain = ManifestEntry(relativePath: "a", kind: .file, executable: false, size: 1, digest: "d")
    let restricted = ManifestEntry(relativePath: "a", kind: .file, executable: false, size: 1, digest: "d", mode: 0o600)
    #expect(plain.mode == nil)
    #expect(restricted.mode == 0o600)
    #expect(plain == restricted)
    #expect(Manifest(entries: [plain]).digest == Manifest(entries: [restricted]).digest)
}

@Test func mode_decodesNilForLegacyJSON_andRoundTrips() throws {
    let restricted = ManifestEntry(relativePath: "a", kind: .file, executable: false, size: 1, digest: "d", mode: 0o600)
    let legacy = Data(#"[{"relativePath":"a","kind":"file","executable":false,"size":1,"digest":"d"}]"#.utf8)
    let decoded = try JSONDecoder().decode([ManifestEntry].self, from: legacy)
    #expect(decoded.first?.mode == nil)
    let encoded = try JSONEncoder().encode([restricted])
    #expect(String(decoding: encoded, as: UTF8.self).contains(#""mode":384"#))
    #expect(try JSONDecoder().decode([ManifestEntry].self, from: encoded).first?.mode == 0o600)
}
