import Darwin
import Foundation

// C1: open a write handle before locking the file, then write through the held handle.
guard let h = FileHandle(forWritingAtPath: "cfg.json") else {
    print("open for writing: FAILED")
    exit(1)
}
print("open for writing: success")

let rc = chflags("cfg.json", UInt32(UF_IMMUTABLE))
print("chflags(UF_IMMUTABLE): rc=\(rc) errno=\(errno) (\(String(cString: strerror(errno))))")

do {
    try h.write(contentsOf: "late\n".data(using: .utf8)!)
    print("write via held handle: success")
} catch {
    let ns = error as NSError
    print("write via held handle: FAILED: \(error.localizedDescription) (domain=\(ns.domain) code=\(ns.code))")
}

let rc2 = chflags("cfg.json", 0)
print("chflags(0): rc=\(rc2) errno=\(errno)")

try? h.close()
