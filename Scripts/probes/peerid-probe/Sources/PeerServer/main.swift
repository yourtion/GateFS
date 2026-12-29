import Foundation
import Darwin
import Security

let socketPath = "/tmp/gatefs-probe/peerid/ipc.sock"
let clientBinaryPath = "/tmp/gatefs-probe/peerid/.build/debug/PeerClient"

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("PeerServer: \(message)\n".utf8))
    exit(1)
}

func emitJSON(_ object: [String: Any]) {
    if JSONSerialization.isValidJSONObject(object),
       let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) {
        print(String(decoding: data, as: UTF8.self))
    } else {
        print("{\"error\":\"failed to serialize output\"}")
    }
    fflush(stdout)
}

func hexString(_ data: Data) -> String {
    data.map { String(format: "%02x", $0) }.joined()
}

struct PidResult {
    let pid: pid_t
    let error: Int32
}

func peerPid(_ fd: Int32) -> PidResult {
    var pid: pid_t = 0
    var length = socklen_t(MemoryLayout<pid_t>.size)
    // Peer credentials on Darwin use the SOL_LOCAL level (0), not SOL_SOCKET.
    let rc = getsockopt(fd, SOL_LOCAL, LOCAL_PEERPID, &pid, &length)
    if rc == 0 {
        return PidResult(pid: pid, error: 0)
    }
    return PidResult(pid: 0, error: errno)
}

struct TokenResult {
    let token: audit_token_t?
    let length: Int32
    let error: Int32
}

func peerToken(_ fd: Int32) -> TokenResult {
    var token = audit_token_t()
    var length = socklen_t(MemoryLayout<audit_token_t>.size)
    let rc = getsockopt(fd, SOL_LOCAL, LOCAL_PEERTOKEN, &token, &length)
    if rc == 0 {
        return TokenResult(token: token, length: Int32(length), error: 0)
    }
    return TokenResult(token: nil, length: Int32(length), error: errno)
}

func tokenWords(_ token: audit_token_t) -> [UInt32] {
    var copy = token
    return withUnsafeBytes(of: &copy) { raw in
        Array(raw.bindMemory(to: UInt32.self))
    }
}

func auditTokenData(_ token: audit_token_t) -> Data {
    var copy = token
    return withUnsafeBytes(of: &copy) { Data($0) }
}

func signingInfo(staticCode: SecStaticCode) -> [String: Any] {
    var infoRef: CFDictionary?
    let status = SecCodeCopySigningInformation(
        staticCode,
        SecCSFlags(rawValue: kSecCSSigningInformation),
        &infoRef
    )
    guard status == errSecSuccess, let info = infoRef as? [String: Any] else {
        return ["error": Int(status)]
    }

    var result: [String: Any] = ["error": 0]
    if let identifier = info[kSecCodeInfoIdentifier as String] as? String {
        result["identifier"] = identifier
    }
    if let team = info[kSecCodeInfoTeamIdentifier as String] as? String {
        result["team"] = team
    }
    if let flags = info[kSecCodeInfoFlags as String] as? NSNumber {
        result["flags"] = flags.uint32Value
    }

    // The public SDK exposes no kSecCodeInfoCDHash symbol. The cdhash is
    // kSecCodeInfoUnique (and kSecCodeInfoCdHashes, ordered by digest algorithm).
    var cdhashData: Data?
    for key in ["CDHash", "cdhash", kSecCodeInfoUnique as String] {
        if let data = info[key] as? Data {
            cdhashData = data
            break
        }
    }
    if cdhashData == nil,
       let hashes = info[kSecCodeInfoCdHashes as String] as? [Data],
       let first = hashes.first {
        cdhashData = first
    }
    if let cdhashData {
        result["cdhash"] = hexString(cdhashData)
    }
    return result
}

func codeInfo(from code: SecCode) -> [String: Any] {
    var staticCode: SecStaticCode?
    let status = SecCodeCopyStaticCode(code, [], &staticCode)
    guard status == errSecSuccess, let staticCode else {
        return ["error": Int(status)]
    }
    return signingInfo(staticCode: staticCode)
}

func codeInfoByPid(_ pid: pid_t) -> [String: Any] {
    var code: SecCode?
    let attributes: [String: Any] = [
        kSecGuestAttributePid as String: NSNumber(value: pid),
    ]
    let status = SecCodeCopyGuestWithAttributes(nil, attributes as CFDictionary, [], &code)
    guard status == errSecSuccess, let code else {
        return ["error": Int(status)]
    }
    return codeInfo(from: code)
}

func codeInfoByAudit(_ token: audit_token_t) -> [String: Any] {
    var code: SecCode?
    let tokenData = auditTokenData(token)
    let attributes: [String: Any] = [
        kSecGuestAttributeAudit as String: tokenData as NSData,
    ]
    let status = SecCodeCopyGuestWithAttributes(nil, attributes as CFDictionary, [], &code)
    guard status == errSecSuccess, let code else {
        return ["error": Int(status)]
    }
    return codeInfo(from: code)
}

func selfComputedInfo(path: String) -> [String: Any] {
    // SecCodeCreateWithPath does not exist in the public macOS SDK; use the
    // static-code entry point, which yields the same signing information.
    var staticCode: SecStaticCode?
    let status = SecStaticCodeCreateWithPath(URL(fileURLWithPath: path) as CFURL, [], &staticCode)
    guard status == errSecSuccess, let staticCode else {
        return ["error": Int(status)]
    }
    return signingInfo(staticCode: staticCode)
}

func parseDelay(_ arguments: [String]) -> Double {
    var delay = 0.0
    var index = 1
    while index < arguments.count {
        if arguments[index] == "--delay", index + 1 < arguments.count,
           let value = Double(arguments[index + 1]) {
            delay = value
            index += 2
        } else {
            index += 1
        }
    }
    return delay
}

let delaySeconds = parseDelay(CommandLine.arguments)

let serverFD = socket(AF_UNIX, SOCK_STREAM, 0)
guard serverFD >= 0 else {
    fail("socket failed: errno \(errno)")
}

socketPath.withCString { _ = unlink($0) }

var addr = sockaddr_un()
addr.sun_family = sa_family_t(AF_UNIX)
let sunPathSize = MemoryLayout.size(ofValue: addr.sun_path)
let pathBytes = Array(socketPath.utf8)
guard pathBytes.count < sunPathSize else {
    fail("socket path too long")
}
withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
    ptr.withMemoryRebound(to: CChar.self, capacity: sunPathSize) { dst in
        for (index, byte) in pathBytes.enumerated() {
            dst[index] = CChar(bitPattern: byte)
        }
        dst[pathBytes.count] = 0
    }
}

let bindResult = withUnsafePointer(to: &addr) { ptr in
    ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
        bind(serverFD, sa, socklen_t(MemoryLayout<sockaddr_un>.size))
    }
}
guard bindResult == 0 else {
    fail("bind failed: errno \(errno)")
}

guard chmod(socketPath, 0o600) == 0 else {
    fail("chmod failed: errno \(errno)")
}

guard listen(serverFD, 8) == 0 else {
    fail("listen failed: errno \(errno)")
}

for connectionIndex in 1...3 {
    let clientFD = accept(serverFD, nil, nil)
    guard clientFD >= 0 else {
        fail("accept failed: errno \(errno)")
    }

    // Capture peer credentials right at accept time, before any delay.
    let pidAtAccept = peerPid(clientFD)
    let tokenAtAccept = peerToken(clientFD)

    var byte: UInt8 = 0
    let bytesRead = read(clientFD, &byte, 1)

    if connectionIndex < 3 {
        if delaySeconds > 0 {
            usleep(UInt32(delaySeconds * 1_000_000))
        }
        let words = tokenAtAccept.token.map(tokenWords) ?? []
        var record: [String: Any] = [
            "connection": connectionIndex,
            "pid": Int(pidAtAccept.pid),
            "pidError": Int(pidAtAccept.error),
            "auditToken": words,
            "auditTokenError": Int(tokenAtAccept.error),
            "auditTokenLength": Int(tokenAtAccept.length),
            "bytesRead": Int(bytesRead),
            "byPid": codeInfoByPid(pidAtAccept.pid),
            "selfComputed": selfComputedInfo(path: clientBinaryPath),
        ]
        if let token = tokenAtAccept.token {
            record["byAudit"] = codeInfoByAudit(token)
        } else {
            record["byAudit"] = ["error": Int(tokenAtAccept.error)]
        }
        emitJSON(record)
        close(clientFD)
        continue
    }

    // Connection 3 (Q5): client writes one byte and exits immediately.
    var q5Record: [String: Any] = [
        "connection": connectionIndex,
        "pid": Int(pidAtAccept.pid),
        "pidError": Int(pidAtAccept.error),
        "auditToken": tokenAtAccept.token.map(tokenWords) ?? [],
        "auditTokenError": Int(tokenAtAccept.error),
        "bytesRead": Int(bytesRead),
        "selfComputed": selfComputedInfo(path: clientBinaryPath),
    ]

    var q5: [String: Any] = [
        "pidAtAccept": Int(pidAtAccept.pid),
        "pidAtAcceptError": Int(pidAtAccept.error),
        "auditTokenAtAccept": tokenAtAccept.token.map(tokenWords) ?? [],
        "auditTokenAtAcceptError": Int(tokenAtAccept.error),
        "pidAliveAtAccept": pidAtAccept.error == 0 && kill(pidAtAccept.pid, 0) == 0,
        "bytesRead": Int(bytesRead),
        "sleepSeconds": max(1.0, delaySeconds),
    ]

    if let token = tokenAtAccept.token {
        q5["byPidImmediate"] = codeInfoByPid(pidAtAccept.pid)
        q5["byAuditImmediate"] = codeInfoByAudit(token)
    } else {
        let err: [String: Any] = ["error": Int(tokenAtAccept.error)]
        q5["byPidImmediate"] = codeInfoByPid(pidAtAccept.pid)
        q5["byAuditImmediate"] = err
    }

    let sleepSeconds = max(1.0, delaySeconds)
    usleep(UInt32(sleepSeconds * 1_000_000))

    let pidAfter = peerPid(clientFD)
    let tokenAfter = peerToken(clientFD)
    q5["pidAliveAfter1s"] = pidAtAccept.error == 0 && kill(pidAtAccept.pid, 0) == 0
    q5["pidAfter1s"] = Int(pidAfter.pid)
    q5["pidAfter1sError"] = Int(pidAfter.error)
    q5["auditTokenAfter1s"] = tokenAfter.token.map(tokenWords) ?? []
    q5["auditTokenAfter1sError"] = Int(tokenAfter.error)
    q5["byPidAfter1s"] = codeInfoByPid(pidAtAccept.pid)
    if let token = tokenAtAccept.token {
        q5["byAuditAfter1s"] = codeInfoByAudit(token)
        q5Record["byPid"] = q5["byPidAfter1s"]
        q5Record["byAudit"] = q5["byAuditAfter1s"]
    } else {
        let err: [String: Any] = ["error": Int(tokenAtAccept.error)]
        q5["byAuditAfter1s"] = err
        q5Record["byPid"] = q5["byPidAfter1s"]
        q5Record["byAudit"] = err
    }
    q5Record["q5"] = q5
    emitJSON(q5Record)
    close(clientFD)
}

close(serverFD)
socketPath.withCString { _ = unlink($0) }
exit(0)
