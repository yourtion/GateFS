import Foundation
import Darwin
import GateFSContracts
import GateFSIPC

/// Persisted metadata for one lab session, keyed by token under ~/.cache/gatefs-lab/.
struct SessionMetadata: Codable, Sendable {
    /// 12 lowercase hex characters.
    let token: String
    /// Absolute, realpath-resolved session directory.
    let sessionDirectory: String
    let pid: Int32
    /// "manual" | "real"
    let clock: String
    let keep: Bool
    let createdAt: Date
}

/// Reads and writes session metadata files.
enum SessionStore {
    /// ~/.cache/gatefs-lab/, created with 0700 on first use.
    static var root: URL {
        let url = FileManager.default.homeDirectoryForCurrentUser.appending(path: ".cache/gatefs-lab")
        if !FileManager.default.fileExists(atPath: url.path) {
            try? FileManager.default.createDirectory(
                at: url,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            _ = chmod(url.path, 0o700)
        }
        return url
    }

    static func metadataURL(_ token: String) -> URL {
        root.appending(path: "\(token).json")
    }

    /// Loads metadata for `token`; missing or unreadable metadata is an unavailable session.
    static func load(_ token: String) throws -> SessionMetadata {
        let url = metadataURL(token)
        guard let data = try? Data(contentsOf: url),
              let metadata = try? JSONCodec.decoder.decode(SessionMetadata.self, from: data)
        else {
            throw GateFSError.serviceUnavailable("unknown session: \(token)")
        }
        return metadata
    }

    /// Atomically writes metadata: a 0600 temp file renamed over the target.
    static func save(_ metadata: SessionMetadata) throws {
        let url = metadataURL(metadata.token)
        let tmp = URL(fileURLWithPath: url.path + ".tmp")
        do {
            let data = try JSONCodec.encoder.encode(metadata)
            try data.write(to: tmp, options: [])
        } catch {
            throw GateFSError.storageFailure("failed to save session metadata: \(error)")
        }
        _ = chmod(tmp.path, 0o600)
        if rename(tmp.path, url.path) != 0 {
            let message = String(cString: strerror(errno))
            try? FileManager.default.removeItem(at: tmp)
            throw GateFSError.storageFailure("failed to save session metadata: \(message)")
        }
    }

    static func delete(_ token: String) {
        try? FileManager.default.removeItem(at: metadataURL(token))
    }

    /// All readable metadata files, oldest first; unreadable entries are skipped.
    static func list() -> [SessionMetadata] {
        let directory = root
        guard let entries = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) else {
            return []
        }
        var result: [SessionMetadata] = []
        for entry in entries where entry.pathExtension == "json" {
            guard let data = try? Data(contentsOf: entry),
                  let metadata = try? JSONCodec.decoder.decode(SessionMetadata.self, from: data)
            else { continue }
            result.append(metadata)
        }
        return result.sorted { $0.createdAt < $1.createdAt }
    }

    /// Removes sessions whose daemon process is gone or whose socket does not answer; returns the count removed.
    static func purgeDead() -> Int {
        var removed = 0
        for metadata in list() {
            if isSessionAlive(metadata) { continue }
            try? SessionLayout.remove(metadata.sessionDirectory, token: metadata.token)
            delete(metadata.token)
            removed += 1
        }
        return removed
    }

    private static func isSessionAlive(_ metadata: SessionMetadata) -> Bool {
        let pid = metadata.pid
        if pid <= 0 { return false }
        if kill(pid, 0) != 0 && errno == ESRCH { return false }
        // kill(pid, 0) succeeded or returned EPERM: the process exists. Confirm the socket answers.
        guard let response = try? UnixSocketClient.send(
            IPCRequest(command: "root", arguments: []),
            to: SessionLayout.socket(metadata.sessionDirectory),
            timeout: 1
        ) else {
            return false
        }
        return response.ok
    }
}

/// Paths and ownership rules for a lab session directory under /tmp.
enum SessionLayout {
    static let markerName = ".gatefs-lab-session"

    /// 12 lowercase hex characters derived from a UUID.
    static func makeToken() -> String {
        String(UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased().prefix(12))
    }

    /// Creates /tmp/gatefs-lab-<token>, its root/ subdirectory and the ownership marker; returns the realpath.
    static func make(token: String) throws -> String {
        let directory = "/tmp/gatefs-lab-\(token)"
        guard !FileManager.default.fileExists(atPath: directory) else {
            throw GateFSError.ioFailure("session directory already exists: \(directory)")
        }
        do {
            try FileManager.default.createDirectory(
                atPath: directory,
                withIntermediateDirectories: false,
                attributes: [.posixPermissions: 0o700]
            )
        } catch {
            throw GateFSError.ioFailure("failed to create session directory: \(error)")
        }
        _ = chmod(directory, 0o700)

        let rootDirectory = root(directory)
        do {
            try FileManager.default.createDirectory(
                atPath: rootDirectory,
                withIntermediateDirectories: false,
                attributes: [.posixPermissions: 0o700]
            )
        } catch {
            try? FileManager.default.removeItem(atPath: directory)
            throw GateFSError.ioFailure("failed to create lab root: \(error)")
        }
        _ = chmod(rootDirectory, 0o700)

        let markerPath = directory + "/" + markerName
        do {
            try Data(token.utf8).write(to: URL(fileURLWithPath: markerPath), options: [])
        } catch {
            try? FileManager.default.removeItem(atPath: directory)
            throw GateFSError.ioFailure("failed to write session marker: \(error)")
        }
        _ = chmod(markerPath, 0o600)
        return realPath(directory) ?? directory
    }

    static func root(_ dir: String) -> String {
        dir + "/root"
    }

    /// The engine state directory; created by the engine, only the path is computed here.
    static func state(_ dir: String) -> String {
        dir + "/state"
    }

    static func socket(_ dir: String) -> String {
        dir + "/ipc.sock"
    }

    static func log(_ dir: String) -> String {
        dir + "/daemon.log"
    }

    /// Resolves symlinks via realpath(3); returns nil when the path does not exist.
    private static func realPath(_ path: String) -> String? {
        guard let resolved = realpath(path, nil) else { return nil }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    /// Recursively removes `dir` only when its realpath is a /tmp/gatefs-lab-* directory owned by `token`.
    static func remove(_ dir: String, token: String) throws {
        let canonical = realPath(dir) ?? dir
        guard canonical.hasPrefix("/private/tmp/gatefs-lab-") || canonical.hasPrefix("/tmp/gatefs-lab-") else {
            throw GateFSError.unsupported("refusing to remove unrecognized directory")
        }
        let markerPath = canonical + "/" + markerName
        guard let markerData = try? Data(contentsOf: URL(fileURLWithPath: markerPath)),
              let markerText = String(data: markerData, encoding: .utf8),
              markerText.trimmingCharacters(in: .whitespacesAndNewlines) == token
        else {
            throw GateFSError.unsupported("refusing to remove unrecognized directory")
        }
        do {
            try FileManager.default.removeItem(atPath: canonical)
        } catch {
            throw GateFSError.ioFailure("failed to remove session directory: \(error)")
        }
    }
}
