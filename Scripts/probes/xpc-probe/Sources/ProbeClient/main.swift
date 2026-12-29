import Foundation
import ProbeProtocol

func emit(_ message: String) {
    FileHandle.standardOutput.write(Data("\(message)\n".utf8))
}

func fail(_ message: String, code: Int32) -> Never {
    emit("ERROR: \(message)")
    exit(code)
}

// XPC invokes these callbacks on its own queue, so they are file-scope
// nonisolated functions rather than top-level (main-actor) closures.
func handleInvalidation() {
    emit("INVALIDATED")
}

func handleInterruption() {
    emit("INTERRUPTED")
}

func handleError(_ error: Error) {
    let nsError = error as NSError
    emit("ERROR: domain=\(nsError.domain) code=\(nsError.code) desc=\(nsError.localizedDescription) userInfo=\(nsError.userInfo)")
    exit(1)
}

func handleReply(_ reply: String) {
    emit("REPLY: \(reply)")
    exit(0)
}

func handleTimeout() {
    emit("ERROR: timeout waiting for reply")
    exit(3)
}

let arguments = CommandLine.arguments
let connection: NSXPCConnection
if let serviceIndex = arguments.firstIndex(of: "--service"), serviceIndex + 1 < arguments.count {
    let serviceName = arguments[serviceIndex + 1]
    emit("CLIENT: pid=\(getpid()) service=\(serviceName)")
    connection = NSXPCConnection(serviceName: serviceName)
} else {
    guard let endpointIndex = arguments.firstIndex(of: "--endpoint"), endpointIndex + 1 < arguments.count else {
        fail("usage: ProbeClient --endpoint <path> | --service <name>", code: 64)
    }
    let endpointPath = arguments[endpointIndex + 1]

    let data: Data
    do {
        data = try Data(contentsOf: URL(fileURLWithPath: endpointPath))
    } catch {
        fail("read endpoint \(endpointPath): \(error)", code: 1)
    }

    let endpoint: NSXPCListenerEndpoint
    do {
        guard let unarchived = try NSKeyedUnarchiver.unarchivedObject(ofClass: NSXPCListenerEndpoint.self, from: data) else {
            fail("unarchive endpoint returned nil", code: 1)
        }
        endpoint = unarchived
    } catch {
        fail("unarchive endpoint: \(error)", code: 1)
    }

    emit("CLIENT: pid=\(getpid()) endpoint=\(endpointPath)")
    connection = NSXPCConnection(listenerEndpoint: endpoint)
}
connection.remoteObjectInterface = NSXPCInterface(with: ProbeService.self)
connection.invalidationHandler = handleInvalidation
connection.interruptionHandler = handleInterruption

let proxy = connection.remoteObjectProxyWithErrorHandler(handleError)

guard let service = proxy as? ProbeService else {
    fail("remote proxy cast to ProbeService failed", code: 2)
}

let watchdog = DispatchSource.makeTimerSource(queue: .global())
watchdog.schedule(deadline: .now() + .seconds(5))
watchdog.setEventHandler(handler: handleTimeout)
watchdog.resume()

connection.resume()
service.ping("hi", reply: handleReply)

withExtendedLifetime((connection, service, watchdog)) {
    dispatchMain()
}
