import Foundation
import CryptoKit
import Testing
@testable import GateFSContracts

private func fileEntry(_ path: String, _ content: String, exec: Bool = false) -> ManifestEntry {
    let bytes = Data(content.utf8)
    let digest = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
    return ManifestEntry(relativePath: path, kind: .file, executable: exec, size: bytes.count, digest: digest)
}

private func dirEntry(_ path: String) -> ManifestEntry {
    ManifestEntry(relativePath: path, kind: .directory)
}

@Test func addedFileCountsAsAdded() {
    let baseline = Manifest(entries: [fileEntry("a.md", "a")])
    let candidate = Manifest(entries: [fileEntry("a.md", "a"), fileEntry("b.md", "b")])
    let diff = ManifestDiff.compare(baseline: baseline, candidate: candidate)

    #expect(diff.added == 1)
    #expect(diff.modified == 0)
    #expect(diff.removed == 0)
    #expect(diff.changes == [
        FileChange(relativePath: "b.md", kind: .added, executableChanged: false, isDirectory: false),
    ])
}

@Test func modifiedContentCountsAsModified() {
    let baseline = Manifest(entries: [fileEntry("a.md", "a")])
    let candidate = Manifest(entries: [fileEntry("a.md", "changed")])
    let diff = ManifestDiff.compare(baseline: baseline, candidate: candidate)

    #expect(diff.added == 0)
    #expect(diff.modified == 1)
    #expect(diff.removed == 0)
    #expect(diff.changes == [
        FileChange(relativePath: "a.md", kind: .modified, executableChanged: false, isDirectory: false),
    ])
}

@Test func executableBitFlipOnlyMarksModifiedWithExecutableChanged() {
    let baseline = Manifest(entries: [fileEntry("run.sh", "echo hi", exec: false)])
    let candidate = Manifest(entries: [fileEntry("run.sh", "echo hi", exec: true)])
    let diff = ManifestDiff.compare(baseline: baseline, candidate: candidate)

    #expect(diff.modified == 1)
    #expect(diff.changes == [
        FileChange(relativePath: "run.sh", kind: .modified, executableChanged: true, isDirectory: false),
    ])
}

@Test func removedFileCountsAsRemoved() {
    let baseline = Manifest(entries: [fileEntry("a.md", "a"), fileEntry("b.md", "b")])
    let candidate = Manifest(entries: [fileEntry("a.md", "a")])
    let diff = ManifestDiff.compare(baseline: baseline, candidate: candidate)

    #expect(diff.added == 0)
    #expect(diff.modified == 0)
    #expect(diff.removed == 1)
    #expect(diff.changes == [
        FileChange(relativePath: "b.md", kind: .removed, executableChanged: false, isDirectory: false),
    ])
}

@Test func addedDirectoryWithOneFileCountsOnlyTheFile() {
    let baseline = Manifest(entries: [])
    let candidate = Manifest(entries: [dirEntry("sub"), fileEntry("sub/a.md", "a")])
    let diff = ManifestDiff.compare(baseline: baseline, candidate: candidate)

    #expect(diff.added == 1)
    #expect(diff.modified == 0)
    #expect(diff.removed == 0)
    #expect(diff.changes == [
        FileChange(relativePath: "sub", kind: .added, executableChanged: false, isDirectory: true),
        FileChange(relativePath: "sub/a.md", kind: .added, executableChanged: false, isDirectory: false),
    ])
}

@Test func removedEmptyDirectoryDoesNotCount() {
    let baseline = Manifest(entries: [dirEntry("empty")])
    let candidate = Manifest(entries: [])
    let diff = ManifestDiff.compare(baseline: baseline, candidate: candidate)

    #expect(diff.added == 0)
    #expect(diff.removed == 0)
    #expect(diff.changes == [
        FileChange(relativePath: "empty", kind: .removed, executableChanged: false, isDirectory: true),
    ])
}

@Test func fileReplacedByDirectoryIsRemovalPlusAddition() {
    let baseline = Manifest(entries: [fileEntry("target", "x")])
    let candidate = Manifest(entries: [dirEntry("target")])
    let diff = ManifestDiff.compare(baseline: baseline, candidate: candidate)

    #expect(diff.removed == 1)
    #expect(diff.added == 0)
    #expect(diff.modified == 0)
    #expect(diff.changes == [
        FileChange(relativePath: "target", kind: .removed, executableChanged: false, isDirectory: false),
        FileChange(relativePath: "target", kind: .added, executableChanged: false, isDirectory: true),
    ])
}

@Test func identicalManifestsProduceEmptyDiff() {
    let manifest = Manifest(entries: [dirEntry("sub"), fileEntry("sub/a.md", "a", exec: true)])
    let diff = ManifestDiff.compare(baseline: manifest, candidate: manifest)

    #expect(diff.isEmpty)
    #expect(diff.changes.isEmpty)
    #expect(diff.added == 0)
    #expect(diff.modified == 0)
    #expect(diff.removed == 0)
}
