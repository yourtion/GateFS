import Foundation
import Synchronization
import Testing
import GateFSContracts
import GateFSCore
import GateFSLocal
@testable import GateFSEngine

private struct ArchivedFile: Sendable, Hashable {
    let path: String
    let data: Data
}

private final class ArchiveLog {
    private let entries = Mutex<[ArchivedFile]>([])

    func makeArchive() -> (String, Data) throws -> Void {
        { [self] path, data in
            entries.withLock { $0.append(ArchivedFile(path: path, data: data)) }
        }
    }

    func snapshot() -> [ArchivedFile] {
        entries.withLock { $0 }
    }
}

private func writeTree(_ files: [(String, String, Bool)], into dir: TempDir) throws {
    for (path, text, exec) in files {
        let parts = path.split(separator: "/").map(String.init)
        var prefix = ""
        for part in parts.dropLast() {
            prefix = prefix.isEmpty ? part : prefix + "/" + part
            if !FileManager.default.fileExists(atPath: dir.path(prefix)) {
                try dir.mkdir(prefix)
            }
        }
        try dir.write(path, text, mode: exec ? 0o755 : 0o644)
    }
}

/// Writes the candidate tree into `dir`, scans both trees, and builds a plan from the resulting manifests.
private func makePlan(
    dir: TempDir,
    baselineFiles: [(String, String, Bool)],
    candidateFiles: [(String, String, Bool)]
) throws -> (
    plan: RestorePlan,
    content: (String) throws -> Data?,
    candidateDigest: String
) {
    let baselineDir = try TempDir()
    defer { baselineDir.remove() }
    try writeTree(baselineFiles, into: baselineDir)
    try writeTree(candidateFiles, into: dir)

    let baselineManifest = try Scanner().scanDirectory(root: baselineDir.path)
    let candidateManifest = try Scanner().scanDirectory(root: dir.path)
    let plan = RestorePlanner.makePlan(
        changeID: UUID(),
        baseline: baselineManifest,
        candidate: candidateManifest
    )

    var contents: [String: Data] = [:]
    for (_, text, _) in baselineFiles {
        let data = Data(text.utf8)
        contents[Digesting.sha256Hex(data)] = data
    }
    let contentSnapshot = contents
    return (plan, { digest in contentSnapshot[digest] }, candidateManifest.digest)
}

private func readText(_ dir: TempDir, _ relativePath: String) throws -> String {
    let data = try Data(contentsOf: dir.url.appending(path: relativePath))
    return String(decoding: data, as: UTF8.self)
}

private func mode(_ dir: TempDir, _ relativePath: String) throws -> UInt16 {
    try PathInspector.attributes(atPath: dir.path(relativePath)).mode
}

private func exists(_ dir: TempDir, _ relativePath: String) -> Bool {
    FileManager.default.fileExists(atPath: dir.path(relativePath))
}

private func expectNoTempFiles(in dir: TempDir) throws {
    let names = try PathInspector.childNames(atPath: dir.path)
    #expect(!names.contains { $0.hasPrefix(".gatefs-restore.") })
}

@Test func apply_removesAddedFile() throws {
    let dir = try TempDir()
    defer { dir.remove() }
    let setup = try makePlan(
        dir: dir,
        baselineFiles: [],
        candidateFiles: [("n.txt", "new", false)]
    )
    let log = ArchiveLog()

    try RestoreExecutor().apply(
        setup.plan,
        unitRoot: dir.path,
        currentDigest: setup.candidateDigest,
        content: setup.content,
        archive: log.makeArchive()
    )

    #expect(!exists(dir, "n.txt"))
    #expect(log.snapshot() == [ArchivedFile(path: "n.txt", data: Data("new".utf8))])
    try expectNoTempFiles(in: dir)
}

@Test func apply_removesAddedNestedDirectories() throws {
    let dir = try TempDir()
    defer { dir.remove() }
    let setup = try makePlan(
        dir: dir,
        baselineFiles: [],
        candidateFiles: [("a/b/c.txt", "c", false)]
    )

    try RestoreExecutor().apply(
        setup.plan,
        unitRoot: dir.path,
        currentDigest: setup.candidateDigest,
        content: setup.content,
        archive: { _, _ in }
    )

    #expect(!exists(dir, "a"))
    #expect(try PathInspector.childNames(atPath: dir.path).isEmpty)
}

@Test func apply_keepsAddedDirectoryWithUnknownFile() throws {
    let dir = try TempDir()
    defer { dir.remove() }
    try dir.mkdir("a")
    try dir.mkdir("a/b")
    try dir.write("a/b/c.txt", "c")
    try dir.write("a/b/zz.txt", "zz")

    let plan = RestorePlan(
        changeID: UUID(),
        baselineDigest: "baseline",
        candidateDigest: "candidate",
        steps: [
            RestoreStep(
                action: .removeAdded,
                relativePath: "a/b/c.txt",
                isDirectory: false,
                expectedCurrentDigest: Digesting.sha256Hex(Data("c".utf8)),
                targetDigest: "",
                executable: false
            ),
            RestoreStep(
                action: .removeAdded,
                relativePath: "a/b",
                isDirectory: true,
                expectedCurrentDigest: "",
                targetDigest: "",
                executable: false
            ),
            RestoreStep(
                action: .removeAdded,
                relativePath: "a",
                isDirectory: true,
                expectedCurrentDigest: "",
                targetDigest: "",
                executable: false
            ),
        ]
    )
    let log = ArchiveLog()

    let error = thrownGateFSError {
        try RestoreExecutor().apply(
            plan,
            unitRoot: dir.path,
            currentDigest: plan.candidateDigest,
            content: { _ in nil },
            archive: log.makeArchive()
        )
    }

    guard let error, case .ioFailure(let message) = error else {
        Issue.record("expected ioFailure, got \(String(describing: error))")
        return
    }
    #expect(message.contains("unknown or changed content in added directory: a/b"))
    #expect(exists(dir, "a/b/zz.txt"))
    #expect(!exists(dir, "a/b/c.txt"))
    #expect(try readText(dir, "a/b/zz.txt") == "zz")
    #expect(log.snapshot().map(\.path) == ["a/b/c.txt"])
}

@Test func apply_restoresModifiedFileWithExecutableBit() throws {
    let dir = try TempDir()
    defer { dir.remove() }
    let setup = try makePlan(
        dir: dir,
        baselineFiles: [("s.sh", "v1", true)],
        candidateFiles: [("s.sh", "v2", false)]
    )
    let log = ArchiveLog()

    try RestoreExecutor().apply(
        setup.plan,
        unitRoot: dir.path,
        currentDigest: setup.candidateDigest,
        content: setup.content,
        archive: log.makeArchive()
    )

    #expect(try readText(dir, "s.sh") == "v1")
    #expect(try mode(dir, "s.sh") & 0o111 != 0)
    #expect(try mode(dir, "s.sh") & 0o777 == 0o755)
    #expect(log.snapshot() == [ArchivedFile(path: "s.sh", data: Data("v2".utf8))])
    try expectNoTempFiles(in: dir)
}

@Test func apply_recreatesMissingFileExclusively() throws {
    let dir = try TempDir()
    defer { dir.remove() }
    let setup = try makePlan(
        dir: dir,
        baselineFiles: [("f.txt", "hello", false)],
        candidateFiles: []
    )

    try RestoreExecutor().apply(
        setup.plan,
        unitRoot: dir.path,
        currentDigest: setup.candidateDigest,
        content: setup.content,
        archive: { _, _ in }
    )

    #expect(exists(dir, "f.txt"))
    #expect(try readText(dir, "f.txt") == "hello")
    #expect(try mode(dir, "f.txt") & 0o777 == 0o644)
}

@Test func apply_recreatesNestedDirectoriesThenFiles() throws {
    let dir = try TempDir()
    defer { dir.remove() }
    let setup = try makePlan(
        dir: dir,
        baselineFiles: [("a/b/f.txt", "deep", false)],
        candidateFiles: []
    )

    try RestoreExecutor().apply(
        setup.plan,
        unitRoot: dir.path,
        currentDigest: setup.candidateDigest,
        content: setup.content,
        archive: { _, _ in }
    )

    #expect(exists(dir, "a"))
    #expect(exists(dir, "a/b"))
    #expect(exists(dir, "a/b/f.txt"))
    #expect(try readText(dir, "a/b/f.txt") == "deep")
    #expect(try mode(dir, "a/b/f.txt") & 0o777 == 0o644)
}

@Test func apply_flipsExecutableBitOnly() throws {
    let dir = try TempDir()
    defer { dir.remove() }
    let setup = try makePlan(
        dir: dir,
        baselineFiles: [("t.sh", "same", true)],
        candidateFiles: [("t.sh", "same", false)]
    )
    let log = ArchiveLog()

    try RestoreExecutor().apply(
        setup.plan,
        unitRoot: dir.path,
        currentDigest: setup.candidateDigest,
        content: setup.content,
        archive: log.makeArchive()
    )

    #expect(try readText(dir, "t.sh") == "same")
    #expect(try mode(dir, "t.sh") & 0o777 == 0o755)
    #expect(log.snapshot().isEmpty)
    try expectNoTempFiles(in: dir)
}

@Test func apply_staleCurrentDigestThrowsBusy() throws {
    let dir = try TempDir()
    defer { dir.remove() }
    let setup = try makePlan(
        dir: dir,
        baselineFiles: [],
        candidateFiles: [("n.txt", "new", false)]
    )

    let error = thrownGateFSError {
        try RestoreExecutor().apply(
            setup.plan,
            unitRoot: dir.path,
            currentDigest: "stale-digest",
            content: setup.content,
            archive: { _, _ in }
        )
    }

    guard let error, case .busy(let message) = error else {
        Issue.record("expected busy, got \(String(describing: error))")
        return
    }
    #expect(message == "unit changed since the plan was made")
    #expect(exists(dir, "n.txt"))
    #expect(try readText(dir, "n.txt") == "new")
}

@Test func apply_modifiedFileChangedSincePlanThrowsBusy() throws {
    let dir = try TempDir()
    defer { dir.remove() }
    let setup = try makePlan(
        dir: dir,
        baselineFiles: [("f.txt", "v1", false)],
        candidateFiles: [("f.txt", "v2", false)]
    )
    try dir.write("f.txt", "v3")

    let error = thrownGateFSError {
        try RestoreExecutor().apply(
            setup.plan,
            unitRoot: dir.path,
            currentDigest: setup.candidateDigest,
            content: setup.content,
            archive: { _, _ in }
        )
    }

    guard let error, case .busy(let message) = error else {
        Issue.record("expected busy, got \(String(describing: error))")
        return
    }
    #expect(message == "file changed since the plan: f.txt")
    #expect(try readText(dir, "f.txt") == "v3")
    try expectNoTempFiles(in: dir)
}

@Test func apply_missingBaselineContentThrowsStorageFailure() throws {
    let dir = try TempDir()
    defer { dir.remove() }
    let setup = try makePlan(
        dir: dir,
        baselineFiles: [("f.txt", "v1", false)],
        candidateFiles: [("f.txt", "v2", false)]
    )
    let step = try #require(setup.plan.steps.first)
    let missingContent: (String) throws -> Data? = { _ in nil }
    let log = ArchiveLog()

    let error = thrownGateFSError {
        try RestoreExecutor().apply(
            setup.plan,
            unitRoot: dir.path,
            currentDigest: setup.candidateDigest,
            content: missingContent,
            archive: log.makeArchive()
        )
    }

    guard let error, case .storageFailure(let message) = error else {
        Issue.record("expected storageFailure, got \(String(describing: error))")
        return
    }
    #expect(message == "baseline object missing: \(step.targetDigest)")
    #expect(try readText(dir, "f.txt") == "v2")
    try expectNoTempFiles(in: dir)
}

@Test func apply_reportsProgressBeforeAndAfterEachStep() throws {
    let dir = try TempDir()
    defer { dir.remove() }
    let setup = try makePlan(
        dir: dir,
        baselineFiles: [],
        candidateFiles: [("a/b/c.txt", "c", false)]
    )
    #expect(setup.plan.steps.count == 3)

    let progress = Mutex<[RestoreProgress]>([])
    let executor = RestoreExecutor(onProgress: { update in
        progress.withLock { $0.append(update) }
    })

    try executor.apply(
        setup.plan,
        unitRoot: dir.path,
        currentDigest: setup.candidateDigest,
        content: setup.content,
        archive: { _, _ in }
    )

    let updates = progress.withLock { $0 }
    #expect(updates.count == 6)
    #expect(updates.map(\.completed) == [false, true, false, true, false, true])
    #expect(updates.map(\.stepIndex) == [0, 0, 1, 1, 2, 2])
    #expect(updates.allSatisfy { $0.stepCount == 3 })
    #expect(updates.filter { !$0.completed }.map(\.step) == setup.plan.steps)
}

@Test func apply_fileUnitUsesParentAsRoot() throws {
    let baselineDir = try TempDir()
    defer { baselineDir.remove() }
    let dir = try TempDir()
    defer { dir.remove() }
    try baselineDir.write("cfg.json", "v1")
    try dir.write("cfg.json", "v2")

    let baselineManifest = try Scanner().scanFile(baselineDir.path("cfg.json"))
    let candidateManifest = try Scanner().scanFile(dir.path("cfg.json"))
    let plan = RestorePlanner.makePlan(
        changeID: UUID(),
        baseline: baselineManifest,
        candidate: candidateManifest
    )
    #expect(plan.steps.map(\.relativePath) == ["cfg.json"])

    let baselineData = Data("v1".utf8)
    let contents = [Digesting.sha256Hex(baselineData): baselineData]
    let content: (String) throws -> Data? = { contents[$0] }
    let log = ArchiveLog()

    try RestoreExecutor().apply(
        plan,
        unitRoot: dir.path,
        currentDigest: candidateManifest.digest,
        content: content,
        archive: log.makeArchive()
    )

    #expect(try readText(dir, "cfg.json") == "v1")
    #expect(log.snapshot() == [ArchivedFile(path: "cfg.json", data: Data("v2".utf8))])
    try expectNoTempFiles(in: dir)
}

@Test func apply_leavesNoTempFiles() throws {
    let dir = try TempDir()
    defer { dir.remove() }
    let setup = try makePlan(
        dir: dir,
        baselineFiles: [("f.txt", "v1", false), ("g.txt", "g1", true)],
        candidateFiles: [("f.txt", "v2", false), ("g.txt", "g2", false)]
    )

    try RestoreExecutor().apply(
        setup.plan,
        unitRoot: dir.path,
        currentDigest: setup.candidateDigest,
        content: setup.content,
        archive: { _, _ in }
    )

    #expect(try readText(dir, "f.txt") == "v1")
    #expect(try readText(dir, "g.txt") == "g1")
    try expectNoTempFiles(in: dir)
}

@Test func apply_restoresRecordedMode_insteadOfWideningTo644() throws {
    let dir = try TempDir()
    defer { dir.remove() }
    let baselineDir = try TempDir()
    defer { baselineDir.remove() }
    try baselineDir.write("cfg.toml", "token = \"a\"", mode: 0o600)
    try dir.write("cfg.toml", "token = \"b\"", mode: 0o600)
    let baseline = try Scanner().scanDirectory(root: baselineDir.path)
    let candidate = try Scanner().scanDirectory(root: dir.path)
    let plan = RestorePlanner.makePlan(changeID: UUID(), baseline: baseline, candidate: candidate)
    #expect(plan.steps.first?.mode == 0o600)
    let baselineData = Data("token = \"a\"".utf8)
    try RestoreExecutor().apply(
        plan,
        unitRoot: dir.path,
        currentDigest: candidate.digest,
        content: { $0 == Digesting.sha256Hex(baselineData) ? baselineData : nil },
        archive: { _, _ in }
    )
    #expect(try readText(dir, "cfg.toml") == "token = \"a\"")
    #expect(try mode(dir, "cfg.toml") & 0o777 == 0o600)
}

@Test func apply_recreatesMissingFileWithRecordedMode() throws {
    let dir = try TempDir()
    defer { dir.remove() }
    let baselineDir = try TempDir()
    defer { baselineDir.remove() }
    try baselineDir.write("secret", "s", mode: 0o600)
    let baseline = try Scanner().scanDirectory(root: baselineDir.path)
    let candidate = try Scanner().scanDirectory(root: dir.path)
    let plan = RestorePlanner.makePlan(changeID: UUID(), baseline: baseline, candidate: candidate)
    #expect(plan.steps.map(\.action) == [.recreateMissing])
    let data = Data("s".utf8)
    try RestoreExecutor().apply(
        plan,
        unitRoot: dir.path,
        currentDigest: candidate.digest,
        content: { _ in data },
        archive: { _, _ in }
    )
    #expect(try mode(dir, "secret") & 0o777 == 0o600)
}

@Test func apply_legacyStepWithoutMode_inheritsCurrentModeAndDefaultsTo600() throws {
    let dir = try TempDir()
    defer { dir.remove() }
    try dir.write("cfg.toml", "b", mode: 0o600)
    let baselineBytes = Data("a".utf8)
    // A manifest from before mode recording: real digests, mode nil.
    let baseline = Manifest(entries: [
        ManifestEntry(relativePath: "cfg.toml", kind: .file, executable: false, size: 1, digest: Digesting.sha256Hex(baselineBytes))
    ])
    let candidate = Manifest(entries: [
        ManifestEntry(relativePath: "cfg.toml", kind: .file, executable: false, size: 1, digest: Digesting.sha256Hex(Data("b".utf8)))
    ])
    let replace = RestorePlanner.makePlan(changeID: UUID(), baseline: baseline, candidate: candidate)
    #expect(replace.steps.first?.mode == nil)
    try RestoreExecutor().apply(
        replace,
        unitRoot: dir.path,
        currentDigest: candidate.digest,
        content: { _ in baselineBytes },
        archive: { _, _ in }
    )
    // No recorded mode: the replaced file's own 0600 is kept.
    #expect(try mode(dir, "cfg.toml") & 0o777 == 0o600)

    try FileManager.default.removeItem(atPath: dir.path("cfg.toml"))
    let recreate = RestorePlanner.makePlan(changeID: UUID(), baseline: baseline, candidate: Manifest(entries: []))
    try RestoreExecutor().apply(
        recreate,
        unitRoot: dir.path,
        currentDigest: Manifest.empty.digest,
        content: { _ in baselineBytes },
        archive: { _, _ in }
    )
    // No recorded mode and nothing to inherit: 0600 rather than 0644.
    #expect(try mode(dir, "cfg.toml") & 0o777 == 0o600)
}
