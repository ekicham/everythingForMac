import Foundation
import CoreServices
import CFastScanner

/// Ultra-fast multi-threaded filesystem indexer powered by `CFastScanner` (`getattrlistbulk`)
public final class FileIndexer {
    private struct RawScannedItem {
        let nameBytes: [UInt8]
        let objType: UInt8
        let flags: UInt8
        let size: Int64
        let modTime: Int64
        let fileId: UInt64
        let devId: Int32
    }

    private struct DirScanResult {
        let dirPath: String
        let items: [RawScannedItem]
        let childDirsToVisit: [(path: String, devId: Int32, fileId: UInt64)]
    }

    private struct DevInode: Hashable {
        let dev: Int32
        let ino: UInt64
    }

    public final class CancellationToken: @unchecked Sendable {
        private let lock = NSLock()
        private var _cancelled = false

        public init() {}

        public var isCancelled: Bool {
            lock.lock()
            defer { lock.unlock() }
            return _cancelled
        }

        public func cancel() {
            lock.lock()
            _cancelled = true
            lock.unlock()
        }
    }

    public init() {}

    /// Performs a full parallel scan of all `configuration.rootPaths` and builds a `CompactFileArena`.
    public func buildIndex(
        configuration: IndexConfiguration,
        cancellation: CancellationToken? = nil,
        progress: ((Int) -> Void)? = nil
    ) -> CompactFileArena {
        let startTime = CFAbsoluteTimeGetCurrent()
        let latestEventId = FSEventsGetCurrentEventId()

        let excludedNames = Set(configuration.excludedDirNames)
        let excludedPaths = Set(configuration.excludedPaths.map { CompactFileArena.normalizePath($0) })
        let skipFirmlinks = configuration.rootPaths.contains { CompactFileArena.normalizePath($0) == "/" }
        let indexPackages = configuration.indexInsidePackages

        var visitedDirs = Set<DevInode>()
        let stateLock = NSLock()

        // Deduplicate & normalize root paths (if a root is inside another root, skip redundant subtree)
        let sortedRoots = configuration.rootPaths
            .map { CompactFileArena.normalizePath($0) }
            .filter { !excludedPaths.contains($0) }
            .sorted { $0.count < $1.count }

        var initialDirs: [String] = []
        for r in sortedRoots {
            let coveredByExisting = initialDirs.contains { existing in
                if existing == "/" { return true }
                return r == existing || r.hasPrefix(existing + "/")
            }
            if !coveredByExisting {
                var st = cfs_entry_t()
                if cfs_stat_path(r, &st) == 0 {
                    visitedDirs.insert(DevInode(dev: st.dev_id, ino: st.file_id))
                    initialDirs.append(r)
                }
            }
        }

        var pendingDirs: [String] = initialDirs
        var activeWorkers = 0
        var collectedResults: [DirScanResult] = []
        collectedResults.reserveCapacity(8192)
        var scannedItemCount = 0
        var lastProgressTime = startTime

        let workerCount = max(4, min(12, ProcessInfo.processInfo.activeProcessorCount))
        let semaphore = DispatchSemaphore(value: 0)
        let workerGroup = DispatchGroup()
        let queue = DispatchQueue(label: "com.everythingmac.indexer.workers", qos: .userInitiated, attributes: .concurrent)

        for _ in 0..<workerCount {
            workerGroup.enter()
            queue.async {
                var localBatchResults: [DirScanResult] = []
                localBatchResults.reserveCapacity(64)

                while true {
                    if cancellation?.isCancelled == true {
                        break
                    }

                    var nextDir: String?
                    stateLock.lock()
                    if !pendingDirs.isEmpty {
                        nextDir = pendingDirs.removeLast()
                        activeWorkers += 1
                    } else if activeWorkers == 0 {
                        stateLock.unlock()
                        break
                    } else {
                        stateLock.unlock()
                        _ = semaphore.wait(timeout: .now() + .milliseconds(2))
                        continue
                    }
                    stateLock.unlock()

                    guard let dirPath = nextDir else { continue }

                    let scanRes = Self.scanSingleDirectory(
                        dirPath: dirPath,
                        excludedNames: excludedNames,
                        excludedPaths: excludedPaths,
                        skipFirmlinks: skipFirmlinks,
                        indexPackages: indexPackages
                    )

                    stateLock.lock()
                    activeWorkers -= 1
                    var newlyEnqueued = 0
                    for child in scanRes.childDirsToVisit {
                        let key = DevInode(dev: child.devId, ino: child.fileId)
                        if child.fileId == 0 || visitedDirs.insert(key).inserted {
                            pendingDirs.append(child.path)
                            newlyEnqueued += 1
                        }
                    }
                    scannedItemCount += scanRes.items.count
                    localBatchResults.append(scanRes)
                    if localBatchResults.count >= 32 || pendingDirs.isEmpty {
                        collectedResults.append(contentsOf: localBatchResults)
                        localBatchResults.removeAll(keepingCapacity: true)
                    }

                    let now = CFAbsoluteTimeGetCurrent()
                    var reportCount: Int?
                    if now - lastProgressTime >= 0.1 {
                        lastProgressTime = now
                        reportCount = scannedItemCount
                    }
                    let shouldWake = newlyEnqueued > 0 || (pendingDirs.isEmpty && activeWorkers == 0)
                    stateLock.unlock()

                    if shouldWake {
                        let wakeCount = min(workerCount, max(1, newlyEnqueued))
                        for _ in 0..<wakeCount {
                            semaphore.signal()
                        }
                    }
                    if let c = reportCount {
                        progress?(c)
                    }
                }

                if !localBatchResults.isEmpty {
                    stateLock.lock()
                    collectedResults.append(contentsOf: localBatchResults)
                    stateLock.unlock()
                }
                for _ in 0..<workerCount {
                    semaphore.signal()
                }
                workerGroup.leave()
            }
        }

        workerGroup.wait()

        // Assemble CompactFileArena on a single pass with pre-sized buffers (zero contention!)
        var totalNameBytes = 0
        var totalRecords = initialDirs.count
        for res in collectedResults {
            totalRecords += res.items.count
            for item in res.items {
                totalNameBytes += item.nameBytes.count
            }
        }

        let arena = CompactFileArena()
        arena.records.reserveCapacity(totalRecords)
        arena.nameBytes.reserveCapacity(totalNameBytes + 1024)
        arena.lowerNameBytes.reserveCapacity(totalNameBytes + 1024)
        arena.directories.reserveCapacity(max(64, collectedResults.count + 16))

        var fileCount = 0
        var dirCount = 0
        var totalSizeBytes: Int64 = 0

        // Also add root directories themselves as searchable folder items (unless "/")
        for rootPath in initialDirs where rootPath != "/" {
            let parentPath = (rootPath as NSString).deletingLastPathComponent
            let parentIdx = arena.internDirectory(parentPath.isEmpty ? "/" : parentPath)
            _ = arena.internDirectory(rootPath)
            let rootName = (rootPath as NSString).lastPathComponent
            var st = cfs_entry_t()
            let modTime: Int64 = (cfs_stat_path(rootPath, &st) == 0) ? st.mod_time : 0
            let utf8 = Array(rootName.utf8)
            utf8.withUnsafeBufferPointer { buf in
                _ = arena.appendEntry(
                    nameUTF8: buf,
                    parentDirIndex: parentIdx,
                    isDirectory: true,
                    isSymlink: false,
                    isHidden: rootName.hasPrefix("."),
                    size: 0,
                    modTime: modTime
                )
            }
            dirCount += 1
        }

        for res in collectedResults {
            let dirIdx = arena.internDirectory(res.dirPath)
            for item in res.items {
                let isDir = (item.objType == UInt8(CFS_OBJ_DIRECTORY.rawValue))
                let isSym = (item.objType == UInt8(CFS_OBJ_SYMLINK.rawValue))
                let isHid = (item.flags & UInt8(CFS_FLAG_HIDDEN)) != 0

                item.nameBytes.withUnsafeBufferPointer { buf in
                    _ = arena.appendEntry(
                        nameUTF8: buf,
                        parentDirIndex: dirIdx,
                        isDirectory: isDir,
                        isSymlink: isSym,
                        isHidden: isHid,
                        size: item.size,
                        modTime: item.modTime
                    )
                }

                if isDir {
                    dirCount += 1
                } else {
                    fileCount += 1
                    totalSizeBytes += item.size
                }
            }
        }

        let elapsedMs = (CFAbsoluteTimeGetCurrent() - startTime) * 1000.0
        arena.stats = IndexStats(
            totalFiles: fileCount,
            totalDirectories: dirCount,
            totalBytes: totalSizeBytes,
            lastUpdated: Date(),
            scanDurationMs: elapsedMs,
            lastEventId: UInt64(latestEventId)
        )

        progress?(arena.activeCount)
        return arena
    }

    // MARK: - Incremental Directory Update (FSEvents)

    /// Incrementally updates `changedDirPaths` inside an existing `CompactFileArena`.
    /// Marks stale entries in affected directories as deleted and appends fresh entries.
    /// Automatically compacts the arena if tombstones exceed 15% of capacity.
    public func applyIncrementalUpdate(
        changedDirPaths: [String],
        latestEventId: UInt64,
        to currentArena: CompactFileArena,
        configuration: IndexConfiguration
    ) -> CompactFileArena {
        guard !changedDirPaths.isEmpty else { return currentArena }

        let excludedNames = Set(configuration.excludedDirNames)
        let excludedPaths = Set(configuration.excludedPaths.map { CompactFileArena.normalizePath($0) })
        let roots = configuration.rootPaths.map { CompactFileArena.normalizePath($0) }

        // Filter to directories within configured roots and not excluded
        var targetDirs = Set<String>()
        for rawPath in changedDirPaths {
            let norm = CompactFileArena.normalizePath(rawPath)
            if excludedPaths.contains(norm) { continue }
            let baseName = (norm as NSString).lastPathComponent
            if excludedNames.contains(baseName) { continue }
            let inScope = roots.contains { root in
                if root == "/" { return true }
                return norm == root || norm.hasPrefix(root + "/")
            }
            if inScope {
                targetDirs.insert(norm)
            }
        }
        if targetDirs.isEmpty {
            currentArena.stats.lastEventId = max(currentArena.stats.lastEventId, latestEventId)
            return currentArena
        }

        // Also detect if any target directory no longer exists on disk (recursively invalidate subtree)
        var removedDirPrefixes: [String] = []
        var existingDirsToRescan: [String] = []
        for dir in targetDirs {
            var st = cfs_entry_t()
            if cfs_stat_path(dir, &st) == 0 && st.obj_type == UInt8(CFS_OBJ_DIRECTORY.rawValue) {
                existingDirsToRescan.append(dir)
            } else {
                removedDirPrefixes.append(dir)
            }
        }

        // Determine affected directory indices in currentArena
        var directRefreshDirIndices = Set<Int32>()
        for dir in existingDirsToRescan {
            let idx = currentArena.internDirectory(dir)
            directRefreshDirIndices.insert(idx)
        }

        var subtreeRemovedDirIndices = Set<Int32>()
        if !removedDirPrefixes.isEmpty {
            for i in 0..<currentArena.directories.count {
                let dpath = currentArena.directories[i].fullPath
                for prefix in removedDirPrefixes {
                    if dpath == prefix || dpath.hasPrefix(prefix + "/") {
                        subtreeRemovedDirIndices.insert(Int32(i))
                        break
                    }
                }
            }
        }

        let invalidatedParentIndices = directRefreshDirIndices.union(subtreeRemovedDirIndices)

        // Tombstone old records in invalidated directories & removed directory records themselves
        var removedFiles = 0
        var removedDirs = 0
        var removedBytes: Int64 = 0

        for i in 0..<currentArena.records.count {
            let rec = currentArena.records[i]
            if rec.isDeleted { continue }

            var shouldDelete = invalidatedParentIndices.contains(rec.parentIndex)
            if !shouldDelete && rec.isDirectory && !removedDirPrefixes.isEmpty {
                let parentPath = currentArena.directoryPath(for: rec)
                let itemName = currentArena.name(for: rec)
                let fullPath = (parentPath == "/") ? "/\(itemName)" : "\(parentPath)/\(itemName)"
                if removedDirPrefixes.contains(fullPath) {
                    shouldDelete = true
                }
            }

            if shouldDelete {
                currentArena.records[i].flags |= EntryFlags.isDeleted.rawValue
                currentArena.deletedCount += 1
                if rec.isDirectory {
                    removedDirs += 1
                } else {
                    removedFiles += 1
                    removedBytes += rec.size
                }
            }
        }

        // Rescan existing affected directories (plus any newly created child subdirectories not yet known!)
        var addedFiles = 0
        var addedDirs = 0
        var addedBytes: Int64 = 0
        var queue = existingDirsToRescan
        var scannedInTurn = Set<String>()

        while let dir = queue.popLast() {
            if !scannedInTurn.insert(dir).inserted { continue }
            let parentIdx = currentArena.internDirectory(dir)
            let scanRes = Self.scanSingleDirectory(
                dirPath: dir,
                excludedNames: excludedNames,
                excludedPaths: excludedPaths,
                skipFirmlinks: roots.contains("/"),
                indexPackages: configuration.indexInsidePackages
            )

            for item in scanRes.items {
                let isDir = (item.objType == UInt8(CFS_OBJ_DIRECTORY.rawValue))
                let isSym = (item.objType == UInt8(CFS_OBJ_SYMLINK.rawValue))
                let isHid = (item.flags & UInt8(CFS_FLAG_HIDDEN)) != 0

                item.nameBytes.withUnsafeBufferPointer { buf in
                    _ = currentArena.appendEntry(
                        nameUTF8: buf,
                        parentDirIndex: parentIdx,
                        isDirectory: isDir,
                        isSymlink: isSym,
                        isHidden: isHid,
                        size: item.size,
                        modTime: item.modTime
                    )
                }

                if isDir {
                    addedDirs += 1
                } else {
                    addedFiles += 1
                    addedBytes += item.size
                }
            }

            // If a brand-new child subdirectory appeared that wasn't previously in dirPathToIndex, scan it too!
            for child in scanRes.childDirsToVisit {
                if currentArena.dirPathToIndex[child.path] == nil {
                    queue.append(child.path)
                }
            }
        }

        currentArena.stats.totalFiles = max(0, currentArena.stats.totalFiles - removedFiles + addedFiles)
        currentArena.stats.totalDirectories = max(0, currentArena.stats.totalDirectories - removedDirs + addedDirs)
        currentArena.stats.totalBytes = max(0, currentArena.stats.totalBytes - removedBytes + addedBytes)
        currentArena.stats.lastUpdated = Date()
        currentArena.stats.lastEventId = max(currentArena.stats.lastEventId, latestEventId)

        // Compact arena if tombstones exceed 15% and > 10,000 deleted records
        if currentArena.deletedCount > 10_000 && currentArena.deletedCount * 100 > currentArena.records.count * 15 {
            return Self.compactArena(currentArena)
        }
        return currentArena
    }

    public static func compactArena(_ source: CompactFileArena) -> CompactFileArena {
        let fresh = CompactFileArena(
            directories: source.directories,
            dirPathToIndex: source.dirPathToIndex,
            stats: source.stats
        )
        let activeCap = source.activeCount
        fresh.records.reserveCapacity(activeCap)
        fresh.nameBytes.reserveCapacity(source.nameBytes.count)
        fresh.lowerNameBytes.reserveCapacity(source.lowerNameBytes.count)

        source.nameBytes.withUnsafeBufferPointer { srcNames in
            source.lowerNameBytes.withUnsafeBufferPointer { srcLower in
                for rec in source.records where !rec.isDeleted {
                    let newOffset = UInt32(fresh.nameBytes.count)
                    let start = Int(rec.nameOffset)
                    let end = start + Int(rec.nameLength)
                    if start >= 0 && end <= srcNames.count {
                        fresh.nameBytes.append(contentsOf: srcNames[start..<end])
                        fresh.lowerNameBytes.append(contentsOf: srcLower[start..<end])
                    }
                    var copy = rec
                    copy.nameOffset = newOffset
                    fresh.records.append(copy)
                }
            }
        }
        return fresh
    }

    // MARK: - C Callback Bridge

    private final class ScanCallbackBox {
        var items: [RawScannedItem] = []
        var childDirs: [(path: String, devId: Int32, fileId: UInt64)] = []
        let dirPath: String
        let excludedNames: Set<String>
        let excludedPaths: Set<String>
        let skipFirmlinks: Bool
        let indexPackages: Bool

        init(
            dirPath: String,
            excludedNames: Set<String>,
            excludedPaths: Set<String>,
            skipFirmlinks: Bool,
            indexPackages: Bool
        ) {
            self.dirPath = dirPath
            self.excludedNames = excludedNames
            self.excludedPaths = excludedPaths
            self.skipFirmlinks = skipFirmlinks
            self.indexPackages = indexPackages
            self.items.reserveCapacity(32)
        }
    }

    private static func scanSingleDirectory(
        dirPath: String,
        excludedNames: Set<String>,
        excludedPaths: Set<String>,
        skipFirmlinks: Bool,
        indexPackages: Bool
    ) -> DirScanResult {
        let box = ScanCallbackBox(
            dirPath: dirPath,
            excludedNames: excludedNames,
            excludedPaths: excludedPaths,
            skipFirmlinks: skipFirmlinks,
            indexPackages: indexPackages
        )

        let rawCtx = Unmanaged.passUnretained(box).toOpaque()

        let cb: cfs_entry_callback_t = { entryPtr, ctxPtr in
            guard let entryPtr = entryPtr, let ctxPtr = ctxPtr else { return true }
            let box = Unmanaged<ScanCallbackBox>.fromOpaque(ctxPtr).takeUnretainedValue()
            let entry = entryPtr.pointee

            guard let nameC = entry.name, entry.name_len > 0 else { return true }
            let nameBuf = UnsafeBufferPointer(
                start: UnsafeRawPointer(nameC).assumingMemoryBound(to: UInt8.self),
                count: Int(entry.name_len)
            )
            let nameStr = String(decoding: nameBuf, as: UTF8.self)

            if box.excludedNames.contains(nameStr) {
                return true
            }

            let isDir = (entry.obj_type == UInt8(CFS_OBJ_DIRECTORY.rawValue))
            let isFirmlink = (entry.flags & UInt8(CFS_FLAG_FIRMLINK)) != 0

            if isDir {
                let childPath = (box.dirPath == "/") ? "/\(nameStr)" : "\(box.dirPath)/\(nameStr)"
                if box.excludedPaths.contains(childPath) {
                    return true
                }
                if box.skipFirmlinks && isFirmlink {
                    return true
                }

                // Check if macOS bundle/package (.app, .framework, etc.)
                var shouldDescend = true
                if !box.indexPackages, let dotIdx = nameStr.lastIndex(of: "."), dotIdx > nameStr.startIndex {
                    let ext = nameStr[nameStr.index(after: dotIdx)...].lowercased()
                    if FileCategory.macPackageExts.contains(ext) {
                        shouldDescend = false
                    }
                }

                if shouldDescend {
                    box.childDirs.append((path: childPath, devId: entry.dev_id, fileId: entry.file_id))
                }
            }

            box.items.append(RawScannedItem(
                nameBytes: Array(nameBuf),
                objType: entry.obj_type,
                flags: entry.flags,
                size: entry.size,
                modTime: entry.mod_time,
                fileId: entry.file_id,
                devId: entry.dev_id
            ))
            return true
        }

        _ = dirPath.withCString { cPath in
            cfs_scan_directory(cPath, cb, rawCtx)
        }

        return DirScanResult(
            dirPath: dirPath,
            items: box.items,
            childDirsToVisit: box.childDirs
        )
    }
}
