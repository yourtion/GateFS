import Darwin
import Foundation

// C2: writable mmap created before locking, then write through the mapping after locking.
let path = "cfg.json"
let fd = open(path, O_RDWR)
guard fd >= 0 else {
    print("open O_RDWR: FAILED errno=\(errno) (\(String(cString: strerror(errno))))")
    exit(1)
}
print("open O_RDWR: success")

guard let raw = mmap(nil, 4096, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0), raw != MAP_FAILED else {
    print("mmap: FAILED errno=\(errno) (\(String(cString: strerror(errno))))")
    exit(1)
}
print("mmap: success")

let rcLock = chflags(path, UInt32(UF_IMMUTABLE))
print("chflags(UF_IMMUTABLE): rc=\(rcLock) errno=\(errno)")

errno = 0
let p = raw.assumingMemoryBound(to: UInt8.self)
p[0] = UInt8(ascii: "X")
let rcMsync = msync(raw, 4096, MS_SYNC)
let msyncErrno = errno
print("write via mapping + msync: rc=\(rcMsync) errno=\(msyncErrno) (\(String(cString: strerror(msyncErrno))))")

let rcUnlock = chflags(path, 0)
print("chflags(0): rc=\(rcUnlock)")

munmap(raw, 4096)
close(fd)
