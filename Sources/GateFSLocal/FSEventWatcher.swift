import CoreServices
import Foundation
import Synchronization
import GateFSContracts

/// One notification from FSEvents. Treat it as a prompt to re-check, never as a complete list of what changed.
public struct FSEventSignal: Sendable, Hashable {
    public let eventID: UInt64
    /// Paths as FSEvents reported them (usually directories; with file events, individual files).
    public let paths: [String]
    public let flags: UInt32

    public init(eventID: UInt64, paths: [String], flags: UInt32) {
        self.eventID = eventID
        self.paths = paths
        self.flags = flags
    }

    /// MustScanSubDirs / UserDropped / KernelDropped: events were coalesced or lost.
    public var requiresFullRescan: Bool {
        let mask = FSEventStreamEventFlags(
            kFSEventStreamEventFlagMustScanSubDirs
                | kFSEventStreamEventFlagUserDropped
                | kFSEventStreamEventFlagKernelDropped
        )
        return flags & mask != 0
    }

    public var rootChanged: Bool {
        flags & FSEventStreamEventFlags(kFSEventStreamEventFlagRootChanged) != 0
    }
}

/// Owns one FSEventStream. Sendable: the stream ref lives behind a Mutex.
public final class FSEventWatcher: Sendable {
    /// Callback context; retained by the stream via `Unmanaged.passRetained` until `cancel()` releases it.
    fileprivate final class Box: Sendable {
        let continuation: AsyncStream<FSEventSignal>.Continuation
        let lastEventID = Mutex<UInt64>(0)

        init(continuation: AsyncStream<FSEventSignal>.Continuation) {
            self.continuation = continuation
        }
    }

    // The pointers are stored as bit patterns so State stays Sendable without unchecked escapes from the
    // concurrency checker; all access happens while the Mutex is held.
    private struct State: Sendable {
        var streamBits: UInt?
        var box: Box?
        var contextBits: UInt?
        /// Must stay alive until `FSEventStreamInvalidate` has run.
        var queue: DispatchQueue?
    }

    private let state = Mutex(State())

    fileprivate init() {}

    /// Starts watching immediately. `since` lets a restarted process replay what it missed.
    /// The stream yields one signal per callback and finishes when `cancel()` is called or the watcher is deallocated.
    public static func watch(
        paths: [String],
        latency: TimeInterval = 0.05,
        since: FSEventStreamEventId = FSEventStreamEventId(kFSEventStreamEventIdSinceNow)
    ) throws -> (signals: AsyncStream<FSEventSignal>, watcher: FSEventWatcher) {
        guard !paths.isEmpty else {
            throw GateFSError.invalidArgument("no paths to watch")
        }

        let (signals, continuation) = AsyncStream.makeStream(of: FSEventSignal.self)
        let box = Box(continuation: continuation)
        // The stream context owns one retain of the box; cancel() releases it exactly once.
        let contextPointer = Unmanaged.passRetained(box).toOpaque()
        var context = FSEventStreamContext(
            version: 0,
            info: contextPointer,
            retain: nil,
            release: nil,
            copyDescription: nil
        )
        let createFlags = FSEventStreamCreateFlags(
            kFSEventStreamCreateFlagFileEvents
                | kFSEventStreamCreateFlagWatchRoot
                | kFSEventStreamCreateFlagNoDefer
                | kFSEventStreamCreateFlagUseCFTypes
        )
        guard let stream = FSEventStreamCreate(
            kCFAllocatorDefault,
            fseventsCallback,
            &context,
            paths as CFArray,
            since,
            latency,
            createFlags
        ) else {
            Unmanaged<Box>.fromOpaque(contextPointer).release()
            continuation.finish()
            throw GateFSError.ioFailure("FSEventStreamCreate failed")
        }

        let queue = DispatchQueue(label: "com.gatefs.fseventwatcher")
        let watcher = FSEventWatcher()
        watcher.install(stream: stream, box: box, contextPointer: contextPointer, queue: queue)
        FSEventStreamSetDispatchQueue(stream, queue)
        guard FSEventStreamStart(stream) else {
            watcher.cancel()
            throw GateFSError.ioFailure("FSEventStreamStart failed")
        }
        return (signals, watcher)
    }

    /// Latest event id seen, for persisting a resume point.
    public var lastEventID: UInt64 {
        state.withLock { current in
            guard let box = current.box else { return 0 }
            return box.lastEventID.withLock { $0 }
        }
    }

    public func cancel() {
        let resources = state.withLock { current -> (UInt, UInt, DispatchQueue?)? in
            guard let streamBits = current.streamBits, let contextBits = current.contextBits else {
                return nil
            }
            current.streamBits = nil
            current.box = nil
            current.contextBits = nil
            let queue = current.queue
            current.queue = nil
            return (streamBits, contextBits, queue)
        }
        guard let (streamBits, contextBits, queue) = resources,
              let stream = OpaquePointer(bitPattern: streamBits),
              let contextPointer = UnsafeMutableRawPointer(bitPattern: contextBits)
        else { return }

        FSEventStreamStop(stream)
        FSEventStreamInvalidate(stream)
        FSEventStreamRelease(stream)
        // takeRetainedValue consumes the retain made by `Unmanaged.passRetained` during `watch`. A
        // callback that is running or already queued on the stream's queue still holds an unretained
        // reference to the box, so finish the stream and drop the box on that queue, after them.
        let box = Unmanaged<Box>.fromOpaque(contextPointer).takeRetainedValue()
        if let queue {
            queue.async {
                box.continuation.finish()
                _ = box
            }
        } else {
            box.continuation.finish()
        }
    }

    deinit {
        cancel()
    }

    private func install(
        stream: FSEventStreamRef,
        box: Box,
        contextPointer: UnsafeMutableRawPointer,
        queue: DispatchQueue
    ) {
        let streamBits = UInt(bitPattern: stream)
        let contextBits = UInt(bitPattern: contextPointer)
        state.withLock { current in
            current.streamBits = streamBits
            current.box = box
            current.contextBits = contextBits
            current.queue = queue
        }
    }
}

/// C callback: cannot capture context, so everything comes from the retained `Box`.
nonisolated private let fseventsCallback: FSEventStreamCallback = { _, info, numEvents, eventPaths, eventFlags, eventIDs in
    guard let info else { return }
    let box = Unmanaged<FSEventWatcher.Box>.fromOpaque(info).takeUnretainedValue()
    // With kFSEventStreamCreateFlagUseCFTypes, eventPaths is a CFArray of CFString paths.
    let paths = unsafeBitCast(eventPaths, to: NSArray.self) as? [String] ?? []
    for index in 0..<numEvents {
        let eventID = UInt64(eventIDs[index])
        box.lastEventID.withLock { $0 = eventID }
        let path = index < paths.count ? paths[index] : ""
        let signal = FSEventSignal(eventID: eventID, paths: [path], flags: eventFlags[index])
        _ = box.continuation.yield(signal)
    }
}
