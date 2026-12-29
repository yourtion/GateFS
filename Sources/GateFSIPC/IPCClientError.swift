import Foundation

/// Client-side failure categories for `UnixSocketClient.send`.
public enum IPCClientError: Error, Sendable, Equatable {
    /// connect failed: no socket file / nothing listening.
    case notRunning
    /// The server closed the connection before sending any byte: the peer was not admitted.
    case unauthorized
    /// No complete response within the timeout.
    case timedOut
    /// Response framing was invalid.
    case malformed
}
