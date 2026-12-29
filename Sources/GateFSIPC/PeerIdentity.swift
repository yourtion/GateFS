import Foundation
import Darwin
import Security

/// The peer's audit token, captured from the accepted socket. 32 bytes.
public struct PeerToken: Sendable, Hashable {
    public let bytes: [UInt8]

    public init(bytes: [UInt8]) {
        self.bytes = bytes
    }

    /// Reads LOCAL_PEERTOKEN from `clientFD`. Returns nil when the socket option fails.
    ///
    /// Peer credentials on Darwin use the SOL_LOCAL level (0), not SOL_SOCKET (see the
    /// peer-identity probe report, Docs/probes/peerid-probe-macos-27.3.md).
    public static func capture(clientFD: Int32) -> PeerToken? {
        var token = audit_token_t()
        var length = socklen_t(MemoryLayout<audit_token_t>.size)
        let result = getsockopt(clientFD, SOL_LOCAL, LOCAL_PEERTOKEN, &token, &length)
        guard result == 0, length == socklen_t(MemoryLayout<audit_token_t>.size) else {
            return nil
        }
        let captured = withUnsafeBytes(of: token) { Array($0) }
        return PeerToken(bytes: captured)
    }

    /// val[5] of the audit token.
    public var pid: Int32 {
        guard bytes.count == MemoryLayout<audit_token_t>.size else { return 0 }
        var token = audit_token_t()
        withUnsafeMutableBytes(of: &token) { destination in
            bytes.withUnsafeBytes { source in
                destination.copyBytes(from: source)
            }
        }
        return Int32(bitPattern: token.val.5)
    }
}

/// Code-signing identity of one process or binary.
public struct PeerSignature: Sendable, Hashable {
    public let identifier: String?
    /// 40 lowercase hex chars from kSecCodeInfoUnique.
    public let cdHash: String
    public let teamIdentifier: String?

    public init(identifier: String?, cdHash: String, teamIdentifier: String?) {
        self.identifier = identifier
        self.cdHash = cdHash
        self.teamIdentifier = teamIdentifier
    }
}

/// Resolves code-signing identities of running peers and on-disk binaries.
public enum PeerIdentity {
    /// Resolves the *running* peer from its audit token. Must be called while the connection is alive.
    /// Returns nil on any failure (peer gone, lookup error, not signed).
    public static func signature(of token: PeerToken) -> PeerSignature? {
        let data = Data(token.bytes)
        var code: SecCode?
        let attributes = [kSecGuestAttributeAudit as String: data as NSData] as CFDictionary
        let codeStatus = SecCodeCopyGuestWithAttributes(nil, attributes, SecCSFlags(), &code)
        guard codeStatus == errSecSuccess, let code else { return nil }

        var staticCode: SecStaticCode?
        let staticStatus = SecCodeCopyStaticCode(code, SecCSFlags(), &staticCode)
        guard staticStatus == errSecSuccess, let staticCode else { return nil }
        return signature(ofStaticCode: staticCode)
    }

    /// cdhash of a signed binary on disk; nil if unsigned or unreadable.
    ///
    /// The public SDK has no SecCodeCreateWithPath; SecStaticCodeCreateWithPath yields the same
    /// signing information (see the probe report).
    public static func cdHash(ofBinaryAt path: String) -> String? {
        var staticCode: SecStaticCode?
        let status = SecStaticCodeCreateWithPath(URL(fileURLWithPath: path) as CFURL, SecCSFlags(), &staticCode)
        guard status == errSecSuccess, let staticCode else { return nil }
        return signature(ofStaticCode: staticCode)?.cdHash
    }

    private static func signature(ofStaticCode staticCode: SecStaticCode) -> PeerSignature? {
        var infoRef: CFDictionary?
        let status = SecCodeCopySigningInformation(
            staticCode,
            SecCSFlags(rawValue: kSecCSSigningInformation),
            &infoRef
        )
        guard status == errSecSuccess, let info = infoRef as? [String: Any] else { return nil }

        // The public SDK exposes no kSecCodeInfoCDHash symbol; kSecCodeInfoUnique is the 20-byte
        // hash, with kSecCodeInfoCdHashes (ordered by digest algorithm) as the fallback.
        var cdHashData = info[kSecCodeInfoUnique as String] as? Data
        if cdHashData == nil, let hashes = info[kSecCodeInfoCdHashes as String] as? [Data] {
            cdHashData = hashes.first
        }
        guard let cdHashData else { return nil }
        let hex = cdHashData.map { String(format: "%02x", $0) }.joined()
        let identifier = info[kSecCodeInfoIdentifier as String] as? String
        let teamIdentifier = info[kSecCodeInfoTeamIdentifier as String] as? String
        return PeerSignature(identifier: identifier, cdHash: hex, teamIdentifier: teamIdentifier)
    }
}
