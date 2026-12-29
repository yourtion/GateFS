import Foundation
import Darwin

let socketPath = "/tmp/gatefs-probe/peerid/ipc.sock"
let exitImmediately = CommandLine.arguments.contains("--exit-immediately")

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("PeerClient: \(message)\n".utf8))
    exit(1)
}

let fd = socket(AF_UNIX, SOCK_STREAM, 0)
guard fd >= 0 else {
    fail("socket failed: errno \(errno)")
}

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

let connectResult = withUnsafePointer(to: &addr) { ptr in
    ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
        connect(fd, sa, socklen_t(MemoryLayout<sockaddr_un>.size))
    }
}
guard connectResult == 0 else {
    fail("connect failed: errno \(errno)")
}

let written = "x".withCString { write(fd, $0, 1) }
print("client pid=\(getpid())")
fflush(stdout)

guard written == 1 else {
    fail("write failed: errno \(errno)")
}

if exitImmediately {
    // Give the byte a chance to leave the socket buffer, then exit without reading.
    exit(0)
}

// Wait for the server to close the connection so it can inspect our identity while alive.
var buffer = [UInt8](repeating: 0, count: 16)
while true {
    let n = buffer.withUnsafeMutableBytes { read(fd, $0.baseAddress, 16) }
    if n <= 0 { break }
}
close(fd)
exit(0)
