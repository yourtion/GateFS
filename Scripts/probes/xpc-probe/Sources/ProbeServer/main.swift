import Foundation
import Security
import ProbeProtocol

func emit(_ message: String) {
    let line = "[server pid=\(getpid())] \(message)\n"
    FileHandle.standardError.write(Data(line.utf8))
    // XPC services launched by launchd have no accessible stderr, so also append to a known log file.
    let serviceName = ProcessInfo.processInfo.environment["XPC_SERVICE_NAME"]
    if (serviceName != nil && serviceName != "0") || Bundle.main.bundleURL.pathExtension == "xpc" {
        let logPath = "/tmp/gatefs-probe/xpc/probe.log"
        if let handle = FileHandle(forWritingAtPath: logPath) {
            handle.seekToEndOfFile()
            handle.write(Data(line.utf8))
            try? handle.close()
        } else {
            FileManager.default.createFile(atPath: logPath, contents: Data(line.utf8), attributes: [.posixPermissions: 0o600])
        }
    }
}

func say(_ message: String) {
    FileHandle.standardOutput.write(Data("\(message)\n".utf8))
}

/// Queries the Security framework for the code identity of a peer process.
/// The public NSXPCConnection API on this OS has no auditToken or code signing properties,
/// so we use processIdentifier + SecCodeCopyGuestWithAttributes instead.
func describePeer(pid: pid_t) -> String {
    var code: SecCode?
    let attributes = [kSecGuestAttributePid as String: NSNumber(value: pid)] as CFDictionary
    let copyStatus = SecCodeCopyGuestWithAttributes(nil, attributes, SecCSFlags(rawValue: 0), &code)
    guard copyStatus == errSecSuccess, let code else {
        return "SecCodeCopyGuestWithAttributes status=\(copyStatus)"
    }
    var staticCodeRef: SecStaticCode?
    let staticStatus = SecCodeCopyStaticCode(code, SecCSFlags(rawValue: 0), &staticCodeRef)
    guard staticStatus == errSecSuccess, let staticCode = staticCodeRef else {
        return "SecCodeCopyStaticCode status=\(staticStatus)"
    }
    var infoRef: CFDictionary?
    let infoStatus = SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &infoRef)
    guard infoStatus == errSecSuccess, let info = infoRef as? [String: Any] else {
        return "SecCodeCopySigningInformation status=\(infoStatus)"
    }
    let identifier = info[kSecCodeInfoIdentifier as String] ?? "nil"
    let unique = (info[kSecCodeInfoUnique as String] as? Data).map { $0.map { String(format: "%02x", $0) }.joined() } ?? "nil"
    let flags = info[kSecCodeInfoFlags as String] ?? "nil"
    let team = info[kSecCodeInfoTeamIdentifier as String] ?? "nil"
    return "identifier=\(identifier) cdhash=\(unique) flags=\(flags) team=\(team)"
}

final class ProbeServiceImpl: NSObject, ProbeService {
    func ping(_ value: String, reply: @escaping (String) -> Void) {
        emit("ping received value=\(value)")
        reply("pong:\(value)")
    }
}

final class ListenerDelegate: NSObject, NSXPCListenerDelegate {
    private let requirement: String?
    private let requirementFile: String?
    private let service = ProbeServiceImpl()

    init(requirement: String?, requirementFile: String? = nil) {
        self.requirement = requirement
        self.requirementFile = requirementFile
    }

    private func currentRequirement() -> String? {
        guard let requirementFile else {
            return requirement
        }
        let value = (try? String(contentsOfFile: requirementFile, encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard let value, !value.isEmpty, value != "none" else {
            return nil
        }
        return value
    }

    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection newConnection: NSXPCConnection) -> Bool {
        let pid = newConnection.processIdentifier
        let requirement = currentRequirement()
        emit("shouldAcceptNewConnection pid=\(pid) euid=\(newConnection.effectiveUserIdentifier) egid=\(newConnection.effectiveGroupIdentifier) asid=\(newConnection.auditSessionIdentifier) requirement=\(requirement ?? "none")")

        let hasAuditToken = newConnection.responds(to: NSSelectorFromString("auditToken"))
        let hasIdentifier = newConnection.responds(to: NSSelectorFromString("codeSigningIdentifier"))
        let hasPeerSigned = newConnection.responds(to: NSSelectorFromString("isPeerCodeSigned"))
        emit("runtime selects auditToken=\(hasAuditToken) codeSigningIdentifier=\(hasIdentifier) isPeerCodeSigned=\(hasPeerSigned)")

        emit("peer before resume: \(describePeer(pid: pid))")

        if let requirement {
            emit("calling setCodeSigningRequirement(\(requirement))")
            newConnection.setCodeSigningRequirement(requirement)
            emit("setCodeSigningRequirement returned")
        }

        newConnection.exportedInterface = NSXPCInterface(with: ProbeService.self)
        newConnection.exportedObject = service
        newConnection.invalidationHandler = {
            emit("connection invalidated pid=\(pid)")
        }
        newConnection.interruptionHandler = {
            emit("connection interrupted pid=\(pid)")
        }
        newConnection.resume()
        emit("resumed connection pid=\(pid); after resume: \(describePeer(pid: pid))")
        return true
    }
}

func fail(_ message: String) -> Never {
    emit("FATAL: \(message)")
    exit(1)
}

let environment = ProcessInfo.processInfo.environment
let xpcServiceName = environment["XPC_SERVICE_NAME"]
let serviceMode = (xpcServiceName != nil && xpcServiceName != "0") || Bundle.main.bundleURL.pathExtension == "xpc"
let serviceRequirementFile = "/tmp/gatefs-probe/xpc/probe-requirement"
let requirement = serviceMode
    ? nil
    : environment["PROBE_REQ"].flatMap { $0 == "none" ? nil : $0 }

let fileManager = FileManager.default
let applicationSupport = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
let stateDirectory = applicationSupport.appending(path: "gatefs-xpc-probe")

do {
    try fileManager.createDirectory(at: stateDirectory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    try fileManager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: stateDirectory.path)
} catch {
    fail("cannot prepare state directory \(stateDirectory.path): \(error)")
}

var endpointPath = stateDirectory.appending(path: "endpoint").path
if let index = CommandLine.arguments.firstIndex(of: "--endpoint"), index + 1 < CommandLine.arguments.count {
    endpointPath = CommandLine.arguments[index + 1]
}

let stopPath = environment["PROBE_STOP"] ?? stateDirectory.appending(path: "PROBE_STOP").path

if serviceMode {
    let serviceListener = NSXPCListener.service()
    let serviceDelegate = ListenerDelegate(requirement: nil, requirementFile: serviceRequirementFile)
    serviceListener.delegate = serviceDelegate
    emit("serviceMode bundle=\(Bundle.main.bundleIdentifier ?? "nil") path=\(Bundle.main.bundlePath) XPC_SERVICE_NAME=\(environment["XPC_SERVICE_NAME"] ?? "nil") requirementFile=\(serviceRequirementFile)")
    say("READY")
    withExtendedLifetime(serviceDelegate) {
        serviceListener.resume()
    }
    exit(0)
}

let listener = NSXPCListener.anonymous()
let delegate = ListenerDelegate(requirement: requirement)
listener.delegate = delegate
listener.resume()

let endpoint = listener.endpoint
let archived: Data
do {
    archived = try NSKeyedArchiver.archivedData(withRootObject: endpoint, requiringSecureCoding: true)
} catch {
    fail("cannot archive endpoint: \(error)")
}

do {
    if fileManager.fileExists(atPath: endpointPath) {
        try fileManager.removeItem(atPath: endpointPath)
    }
    let created = fileManager.createFile(atPath: endpointPath, contents: archived, attributes: [.posixPermissions: 0o600])
    if !created {
        fail("createFile returned false for \(endpointPath)")
    }
    try fileManager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: endpointPath)
} catch {
    fail("cannot write endpoint file \(endpointPath): \(error)")
}

let stateAttrs = (try? fileManager.attributesOfItem(atPath: stateDirectory.path))?[.posixPermissions] as? Int ?? -1
let endpointAttrs = (try? fileManager.attributesOfItem(atPath: endpointPath))?[.posixPermissions] as? Int ?? -1
emit("stateDir=\(stateDirectory.path) mode=\(String(stateAttrs, radix: 8))")
emit("endpointFile=\(endpointPath) mode=\(String(endpointAttrs, radix: 8))")

signal(SIGTERM, SIG_IGN)
signal(SIGINT, SIG_IGN)
let signalSource = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
signalSource.setEventHandler {
    emit("received SIGTERM")
    exit(0)
}
signalSource.resume()

let interruptSource = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
interruptSource.setEventHandler {
    emit("received SIGINT")
    exit(0)
}
interruptSource.resume()

let stopTimer = DispatchSource.makeTimerSource(queue: .main)
stopTimer.schedule(deadline: .now() + .milliseconds(100), repeating: .milliseconds(100))
stopTimer.setEventHandler {
    if fileManager.fileExists(atPath: stopPath) {
        emit("stop file detected at \(stopPath)")
        exit(0)
    }
}
stopTimer.resume()

emit("listener ready requirement=\(requirement ?? "none") stopPath=\(stopPath)")
say("READY")

withExtendedLifetime((listener, delegate, signalSource, interruptSource, stopTimer)) {
    dispatchMain()
}
