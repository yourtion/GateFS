import Foundation

@objc protocol ProbeService {
    func ping(_ value: String, reply: @escaping (String) -> Void)
}

func emit(_ message: String) {
    FileHandle.standardOutput.write(Data("\(message)\n".utf8))
}

func handleError(_ error: Error) {
    let nsError = error as NSError
    emit("ERROR: domain=\(nsError.domain) code=\(nsError.code) desc=\(nsError.localizedDescription)")
    exit(1)
}

func handleReply(_ reply: String) {
    emit("REPLY: \(reply)")
    exit(0)
}

let connection = NSXPCConnection(serviceName: "com.example.probe.service")
connection.remoteObjectInterface = NSXPCInterface(with: ProbeService.self)
let proxy = connection.remoteObjectProxyWithErrorHandler(handleError)
guard let service = proxy as? ProbeService else {
    emit("ERROR: proxy cast failed")
    exit(2)
}
connection.resume()
service.ping("spoof", reply: handleReply)
withExtendedLifetime((connection, service)) {
    dispatchMain()
}
