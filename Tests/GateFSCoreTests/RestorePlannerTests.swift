import Foundation
import CryptoKit
import Testing
@testable import GateFSCore
@testable import GateFSContracts

private func fileEntry(_ path: String, _ content: String, exec: Bool = false) -> ManifestEntry {
    let bytes = Data(content.utf8)
    let digest = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
    return ManifestEntry(relativePath: path, kind: .file, executable: exec, size: bytes.count, digest: digest)
}

private func dirEntry(_ path: String) -> ManifestEntry {
    ManifestEntry(relativePath: path, kind: .directory)
}

private func digest(_ content: String) -> String {
    let bytes = Data(content.utf8)
    return SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
}

@Test func emptyDiff_yieldsNoSteps() {
    let entries = [fileEntry("a.txt", "a")]
    let baseline = Manifest(entries: entries)
    let candidate = Manifest(entries: entries)
    let changeID = UUID()

    let plan = RestorePlanner.makePlan(changeID: changeID, baseline: baseline, candidate: candidate)

    #expect(plan.changeID == changeID)
    #expect(plan.steps.isEmpty)
}

@Test func addedFile_yieldsRemoveAddedFile() {
    let baseline = Manifest.empty
    let candidate = Manifest(entries: [fileEntry("b.txt", "b")])

    let plan = RestorePlanner.makePlan(changeID: UUID(), baseline: baseline, candidate: candidate)

    #expect(plan.steps == [
        RestoreStep(
            action: .removeAdded,
            relativePath: "b.txt",
            isDirectory: false,
            expectedCurrentDigest: digest("b"),
            targetDigest: "",
            executable: false
        ),
    ])
}

@Test func addedNestedDirs_removeFilesThenDeepestDirsFirst() {
    let baseline = Manifest.empty
    let candidate = Manifest(entries: [
        dirEntry("a"),
        dirEntry("a/b"),
        fileEntry("a/b/c.txt", "c"),
    ])

    let plan = RestorePlanner.makePlan(changeID: UUID(), baseline: baseline, candidate: candidate)

    #expect(plan.steps.map(\.action) == [.removeAdded, .removeAdded, .removeAdded])
    #expect(plan.steps.map(\.relativePath) == ["a/b/c.txt", "a/b", "a"])
    #expect(plan.steps[0].isDirectory == false)
    #expect(plan.steps[0].expectedCurrentDigest == digest("c"))
    #expect(plan.steps[1].isDirectory == true)
    #expect(plan.steps[1].expectedCurrentDigest == "")
    #expect(plan.steps[1].targetDigest == "")
    #expect(plan.steps[2].isDirectory == true)
    #expect(plan.steps[2].expectedCurrentDigest == "")
}

@Test func modifiedFile_yieldsRestoreModified() {
    let baseline = Manifest(entries: [fileEntry("f.txt", "v1", exec: true)])
    let candidate = Manifest(entries: [fileEntry("f.txt", "v2", exec: false)])

    let plan = RestorePlanner.makePlan(changeID: UUID(), baseline: baseline, candidate: candidate)

    #expect(plan.steps == [
        RestoreStep(
            action: .restoreModified,
            relativePath: "f.txt",
            isDirectory: false,
            expectedCurrentDigest: digest("v2"),
            targetDigest: digest("v1"),
            executable: true
        ),
    ])
}

@Test func removedNestedDirs_recreateShallowestFirst() {
    let baseline = Manifest(entries: [
        dirEntry("a"),
        dirEntry("a/b"),
        fileEntry("a/b/f.txt", "f", exec: true),
    ])
    let candidate = Manifest.empty

    let plan = RestorePlanner.makePlan(changeID: UUID(), baseline: baseline, candidate: candidate)

    #expect(plan.steps.map(\.relativePath) == ["a", "a/b", "a/b/f.txt"])
    #expect(plan.steps.map(\.action) == [.recreateMissing, .recreateMissing, .recreateMissing])
    #expect(plan.steps[0].isDirectory == true)
    #expect(plan.steps[0].targetDigest == "")
    #expect(plan.steps[0].executable == false)
    #expect(plan.steps[1].isDirectory == true)
    #expect(plan.steps[2].isDirectory == false)
    #expect(plan.steps[2].expectedCurrentDigest == "")
    #expect(plan.steps[2].targetDigest == digest("f"))
    #expect(plan.steps[2].executable == true)
}

@Test func executableOnlyChange_yieldsSetExecutable() {
    let baseline = Manifest(entries: [fileEntry("run.sh", "echo hi", exec: false)])
    let candidate = Manifest(entries: [fileEntry("run.sh", "echo hi", exec: true)])

    let plan = RestorePlanner.makePlan(changeID: UUID(), baseline: baseline, candidate: candidate)

    #expect(plan.steps == [
        RestoreStep(
            action: .setExecutable,
            relativePath: "run.sh",
            isDirectory: false,
            expectedCurrentDigest: digest("echo hi"),
            targetDigest: "",
            executable: false
        ),
    ])
}

@Test func mixed_followsActionOrder() {
    let baseline = Manifest(entries: [
        fileEntry("f.txt", "old"),
        fileEntry("run.sh", "echo", exec: false),
        dirEntry("gone"),
        fileEntry("gone/g.txt", "g"),
    ])
    let candidate = Manifest(entries: [
        fileEntry("f.txt", "new"),
        fileEntry("run.sh", "echo", exec: true),
        fileEntry("n.txt", "n"),
        dirEntry("newdir"),
    ])

    let plan = RestorePlanner.makePlan(changeID: UUID(), baseline: baseline, candidate: candidate)

    #expect(plan.steps.map(\.action) == [
        .removeAdded,
        .removeAdded,
        .restoreModified,
        .recreateMissing,
        .recreateMissing,
        .setExecutable,
    ])
    #expect(plan.steps.map(\.relativePath) == [
        "n.txt",
        "newdir",
        "f.txt",
        "gone",
        "gone/g.txt",
        "run.sh",
    ])
}

@Test func fileReplacedByDirectory_yieldsRemoveThenRecreate() {
    let baseline = Manifest(entries: [fileEntry("x", "file")])
    let candidate = Manifest(entries: [dirEntry("x")])

    let plan = RestorePlanner.makePlan(changeID: UUID(), baseline: baseline, candidate: candidate)

    #expect(plan.steps == [
        RestoreStep(
            action: .removeAdded,
            relativePath: "x",
            isDirectory: true,
            expectedCurrentDigest: "",
            targetDigest: "",
            executable: false
        ),
        RestoreStep(
            action: .recreateMissing,
            relativePath: "x",
            isDirectory: false,
            expectedCurrentDigest: "",
            targetDigest: digest("file"),
            executable: false
        ),
    ])
}

@Test func planDigestsMatchInputs() {
    let baseline = Manifest(entries: [fileEntry("a.txt", "a")])
    let candidate = Manifest(entries: [fileEntry("a.txt", "b")])

    let plan = RestorePlanner.makePlan(changeID: UUID(), baseline: baseline, candidate: candidate)

    #expect(plan.baselineDigest == baseline.digest)
    #expect(plan.candidateDigest == candidate.digest)
}

@Test func restoreStepsCarryBaselineMode() {
    let baseline = Manifest(entries: [ManifestEntry(relativePath: "a.txt", kind: .file, executable: false, size: 1, digest: "b", mode: 0o600)])
    let modified = Manifest(entries: [ManifestEntry(relativePath: "a.txt", kind: .file, executable: false, size: 1, digest: "c")])
    let plan = RestorePlanner.makePlan(changeID: UUID(), baseline: baseline, candidate: modified)
    #expect(plan.steps.map(\.action) == [.restoreModified])
    #expect(plan.steps.first?.mode == 0o600)
    let recreated = RestorePlanner.makePlan(changeID: UUID(), baseline: baseline, candidate: Manifest(entries: []))
    #expect(recreated.steps.map(\.action) == [.recreateMissing])
    #expect(recreated.steps.first?.mode == 0o600)
}
