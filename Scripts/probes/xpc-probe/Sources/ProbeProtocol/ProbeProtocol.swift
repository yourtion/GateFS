import Foundation

/// XPC interface shared by the probe server and client.
@objc public protocol ProbeService {
    func ping(_ value: String, reply: @escaping (String) -> Void)
}
