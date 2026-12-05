import Foundation
import CoreServices

/// Real-time filesystem change monitor powered by macOS `FSEventStream`
/// (macOS counterpart to Voidtools Everything's NTFS USN Journal watcher).
public final class FSEventsMonitor {
    public typealias ChangeHandler = (_ dirtyDirectories: [String], _ requiresFullRescan: Bool, _ latestEventId: UInt64) -> Void

    private var streamRef: FSEventStreamRef?
    private let queue = DispatchQueue(label: "com.everythingmac.fsevents", qos: .utility)
    private let onChanges: ChangeHandler

    private var pendingDirectories = Set<String>()
    private var pendingRequiresFullRescan = false
    private var latestEventId: UInt64 = 0
    private var debounceWorkItem: DispatchWorkItem?
    private let debounceInterval: TimeInterval

    public init(debounceInterval: TimeInterval = 0.3, onChanges: @escaping ChangeHandler) {
        self.debounceInterval = debounceInterval
        self.onChanges = onChanges
    }

    deinit {
        stop()
    }

    public func start(paths: [String], sinceEventId: UInt64 = 0) {
        stop()
        let validPaths = paths.filter { FileManager.default.fileExists(atPath: $0) }
        guard !validPaths.isEmpty else { return }

        var context = FSEventStreamContext(
            version: 0,
            info: Unmanaged.passUnretained(self).toOpaque(),
            retain: nil,
            release: nil,
            copyDescription: nil
        )

        let since: FSEventStreamEventId = (sinceEventId > 0)
            ? FSEventStreamEventId(sinceEventId)
            : FSEventStreamEventId(kFSEventStreamEventIdSinceNow)

        let flags = FSEventStreamCreateFlags(
            kFSEventStreamCreateFlagFileEvents |
            kFSEventStreamCreateFlagNoDefer |
            kFSEventStreamCreateFlagWatchRoot |
            kFSEventStreamCreateFlagIgnoreSelf
        )

        let callback: FSEventStreamCallback = { (
            _,
            clientCallBackInfo,
            numEvents,
            eventPaths,
            eventFlags,
            eventIds
        ) in
            guard let info = clientCallBackInfo else { return }
            let monitor = Unmanaged<FSEventsMonitor>.fromOpaque(info).takeUnretainedValue()
            let cPaths = eventPaths.assumingMemoryBound(to: UnsafePointer<CChar>.self)

            var dirs = [String]()
            dirs.reserveCapacity(numEvents)
            var mustFullRescan = false
            var maxEventId: UInt64 = 0

            for i in 0..<numEvents {
                let path = String(cString: cPaths[i])
                let fl = eventFlags[i]
                let eid = UInt64(eventIds[i])
                if eid > maxEventId { maxEventId = eid }

                if (fl & FSEventStreamEventFlags(kFSEventStreamEventFlagRootChanged)) != 0 ||
                   (fl & FSEventStreamEventFlags(kFSEventStreamEventFlagKernelDropped)) != 0 ||
                   (fl & FSEventStreamEventFlags(kFSEventStreamEventFlagUserDropped)) != 0 {
                    mustFullRescan = true
                }

                // Determine the directory to refresh
                let isDirEvent = (fl & FSEventStreamEventFlags(kFSEventStreamEventFlagItemIsDir)) != 0
                let isSubdirScan = (fl & FSEventStreamEventFlags(kFSEventStreamEventFlagMustScanSubDirs)) != 0

                if isSubdirScan {
                    dirs.append(CompactFileArena.normalizePath(path))
                } else if isDirEvent {
                    let norm = CompactFileArena.normalizePath(path)
                    dirs.append(norm)
                    let parent = (norm as NSString).deletingLastPathComponent
                    if !parent.isEmpty {
                        dirs.append(CompactFileArena.normalizePath(parent))
                    }
                } else {
                    let parent = (path as NSString).deletingLastPathComponent
                    dirs.append(CompactFileArena.normalizePath(parent.isEmpty ? "/" : parent))
                }
            }

            monitor.enqueueEvents(directories: dirs, fullRescan: mustFullRescan, eventId: maxEventId)
        }

        guard let stream = FSEventStreamCreate(
            kCFAllocatorDefault,
            callback,
            &context,
            validPaths as CFArray,
            since,
            0.2,
            flags
        ) else {
            return
        }

        self.streamRef = stream
        FSEventStreamSetDispatchQueue(stream, queue)
        FSEventStreamStart(stream)
    }

    public func stop() {
        debounceWorkItem?.cancel()
        debounceWorkItem = nil
        if let stream = streamRef {
            FSEventStreamStop(stream)
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
            streamRef = nil
        }
    }

    private func enqueueEvents(directories: [String], fullRescan: Bool, eventId: UInt64) {
        for d in directories {
            pendingDirectories.insert(d)
        }
        if fullRescan {
            pendingRequiresFullRescan = true
        }
        if eventId > latestEventId {
            latestEventId = eventId
        }

        debounceWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self = self else { return }
            let batch = Array(self.pendingDirectories)
            let rescan = self.pendingRequiresFullRescan
            let eid = self.latestEventId
            self.pendingDirectories.removeAll(keepingCapacity: true)
            self.pendingRequiresFullRescan = false
            if !batch.isEmpty || rescan {
                self.onChanges(batch, rescan, eid)
            }
        }
        debounceWorkItem = work
        queue.asyncAfter(deadline: .now() + debounceInterval, execute: work)
    }
}
