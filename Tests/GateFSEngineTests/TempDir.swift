import Darwin
import Foundation
import Testing
import GateFSContracts
@testable import GateFSLocal

/// Scratch directory for one test; create with `try TempDir()` and clean up with `defer { dir.remove() }`.
struct TempDir: Sendable {
    let url: URL

    init() throws {
        let base = FileManager.default.temporaryDirectory
            .appending(path: "gatefs-local-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        // Resolve /var -> /private/var so paths handed to Preflight contain no symlink components.
        // URL.resolvingSymlinksInPath() keeps the /var spelling on macOS, so use realpath(3) instead.
        guard let resolved = PathInspector.realPath(base.path) else {
            throw GateFSError.ioFailure("realpath failed for \(base.path)")
        }
        self.url = URL(fileURLWithPath: resolved)
    }

    var path: String { url.path }

    func path(_ rel: String) -> String {
        url.appending(path: rel).path
    }

    func mkdir(_ rel: String) throws {
        let target = path(rel)
        guard target.withCString({ Darwin.mkdir($0, 0o755) }) == 0 else {
            throw Self.posixFailure("mkdir", target)
        }
    }

    func write(_ rel: String, _ text: String, mode: UInt16 = 0o644) throws {
        let target = path(rel)
        let bytes = Array(text.utf8)
        let fd = target.withCString { open($0, O_WRONLY | O_CREAT | O_TRUNC | O_NOFOLLOW, mode_t(mode)) }
        guard fd >= 0 else {
            throw Self.posixFailure("open", target)
        }
        defer { _ = close(fd) }
        // Force the requested mode regardless of the process umask.
        guard fchmod(fd, mode_t(mode)) == 0 else {
            throw Self.posixFailure("fchmod", target)
        }
        guard !bytes.isEmpty else { return }
        let written = bytes.withUnsafeBytes { raw -> Int in
            guard let base = raw.baseAddress else { return 0 }
            return Darwin.write(fd, base, raw.count)
        }
        guard written == bytes.count else {
            throw Self.posixFailure("write", target)
        }
    }

    func chmod(_ rel: String, _ mode: UInt16) throws {
        let target = path(rel)
        guard target.withCString({ Darwin.chmod($0, mode_t(mode)) }) == 0 else {
            throw Self.posixFailure("chmod", target)
        }
    }

    func symlink(_ rel: String, to target: String) throws {
        try FileManager.default.createSymbolicLink(atPath: path(rel), withDestinationPath: target)
    }

    func hardLink(_ existing: String, as newRel: String) throws {
        let source = path(existing)
        let destination = path(newRel)
        let result = source.withCString { sourcePointer in
            destination.withCString { destinationPointer in
                link(sourcePointer, destinationPointer)
            }
        }
        guard result == 0 else {
            throw Self.posixFailure("link", destination)
        }
    }

    func mkfifo(_ rel: String) throws {
        let target = path(rel)
        guard target.withCString({ Darwin.mkfifo($0, 0o644) }) == 0 else {
            throw Self.posixFailure("mkfifo", target)
        }
    }

    func remove() {
        try? FileManager.default.removeItem(at: url)
    }

    private static func posixFailure(_ operation: String, _ target: String) -> GateFSError {
        .ioFailure("\(operation) failed for \(target): \(String(cString: strerror(errno)))")
    }
}

/// Captures a thrown `GateFSError` (recording an issue for any other outcome).
func thrownGateFSError(_ body: () throws -> Void) -> GateFSError? {
    do {
        try body()
        Issue.record("expected GateFSError to be thrown")
        return nil
    } catch let error as GateFSError {
        return error
    } catch {
        Issue.record("expected GateFSError, got \(error)")
        return nil
    }
}
