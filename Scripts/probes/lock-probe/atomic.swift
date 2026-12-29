import Foundation

do {
    try "swift".write(toFile: "cfg.json", atomically: true, encoding: .utf8)
    print("atomic write: success")
} catch {
    print("atomic write: FAILED: \(error.localizedDescription)")
    print("  domain=\((error as NSError).domain) code=\((error as NSError).code)")
    print("  underlying=\(String(describing: (error as NSError).userInfo[NSUnderlyingErrorKey]))")
}
