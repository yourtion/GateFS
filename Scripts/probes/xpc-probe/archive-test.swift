import Foundation

let listener = NSXPCListener.anonymous()
listener.resume()
let endpoint = listener.endpoint

do {
    let data = try NSKeyedArchiver.archivedData(withRootObject: endpoint, requiringSecureCoding: false)
    print("insecure securecoding=false OK count=\(data.count)")
} catch {
    print("insecure securecoding=false FAIL: \(error)")
}

let legacy = NSKeyedArchiver.archivedData(withRootObject: endpoint)
print("legacy deprecated API count=\(legacy.count)")
