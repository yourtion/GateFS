import Foundation
import Darwin
import GateFSIPC

/// The signed `gatefs` binary admitted to talk to the headless app, located next to the app.
struct TrustedCLI: Sendable {
    let path: String
    let cdHash: String

    /// Returns nil when no signed gatefs binary can be found next to the app.
    static func locate() -> TrustedCLI? {
        for candidate in candidatePaths() {
            guard FileManager.default.fileExists(atPath: candidate) else { continue }
            guard let cdHash = PeerIdentity.cdHash(ofBinaryAt: candidate) else { continue }
            return TrustedCLI(path: candidate, cdHash: cdHash)
        }
        return nil
    }

    private static func candidatePaths() -> [String] {
        var candidates: [String] = []
        let bundleURL = Bundle.main.bundleURL
        candidates.append(bundleURL.appendingPathComponent("Contents/MacOS/gatefs").path)
        candidates.append(bundleURL.appendingPathComponent("Contents/Helpers/gatefs").path)

        let argv0 = CommandLine.arguments.first ?? ""
        var directory = (argv0 as NSString).deletingLastPathComponent
        if directory.isEmpty {
            directory = FileManager.default.currentDirectoryPath
        } else if !directory.hasPrefix("/") {
            directory = FileManager.default.currentDirectoryPath + "/" + directory
        }
        candidates.append(directory + "/gatefs")
        return candidates
    }
}
