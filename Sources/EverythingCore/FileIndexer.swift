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
        let excludedPaths = configuration.effectiveExcludedPaths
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

        var arena = CompactFileArena()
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

    /// Fast UTF-8 byte path prefix check (`path == prefix` or `path` is inside `prefix + "/"`),
    /// bypassing Swift's slow Unicode NFC/NFD grapheme canonicalizer.
    @inline(__always)
    private static func isSameOrSubpathUTF8(_ pathUTF8: [UInt8], prefixUTF8: [UInt8]) -> Bool {
        if prefixUTF8 == [0x2F] { // "/"
            return !pathUTF8.isEmpty && pathUTF8[0] == 0x2F
        }
        let plen = prefixUTF8.count
        if pathUTF8.count < plen { return false }
        if pathUTF8.count > plen && pathUTF8[plen] != 0x2F { return false }
        return pathUTF8.withUnsafeBufferPointer { pBuf in
            prefixUTF8.withUnsafeBufferPointer { preBuf in
                memcmp(pBuf.baseAddress!, preBuf.baseAddress!, plen) == 0
            }
        }
    }

    /// Incrementally updates `changedDirPaths` on a Copy-On-Write value copy of `currentArena`.
    /// Never mutates buffers referenced by concurrent search or UI snapshots.
    public func applyIncrementalUpdate(
        changedDirPaths: [String],
        latestEventId: UInt64,
        to currentArena: CompactFileArena,
        configuration: IndexConfiguration
    ) -> CompactFileArena {
        var didMutate = false
        return applyIncrementalUpdate(
            changedDirPaths: changedDirPaths,
            latestEventId: latestEventId,
            to: currentArena,
            configuration: configuration,
            didMutate: &didMutate
        )
    }

    public func applyIncrementalUpdate(
        changedDirPaths: [String],
        latestEventId: UInt64,
        to currentArena: CompactFileArena,
        configuration: IndexConfiguration,
        didMutate: inout Bool
    ) -> CompactFileArena {
        didMutate = false
        guard !changedDirPaths.isEmpty else { return currentArena }

        var nextArena = currentArena
        let excludedNames = Set(configuration.excludedDirNames)
        let excludedPathsSet = configuration.effectiveExcludedPaths
        let excludedPathsUTF8 = excludedPathsSet.map { Array($0.utf8) }
        let rootsUTF8 = configuration.rootPaths.map { Array(CompactFileArena.normalizePath($0).utf8) }

        // Filter to directories within configured roots and not inside excluded paths
        var targetDirs = Set<String>()
        for rawPath in changedDirPaths {
            let norm = CompactFileArena.normalizePath(rawPath)
            let normUTF8 = Array(norm.utf8)

            let isExcluded = excludedPathsUTF8.contains { exPrefix in
                Self.isSameOrSubpathUTF8(normUTF8, prefixUTF8: exPrefix)
            }
            if isExcluded { continue }

            // Check if any ancestor component matches excludedDirNames
            let components = norm.split(separator: "/").map(String.init)
            if components.contains(where: { excludedNames.contains($0) }) {
                continue
            }

            let inScope = rootsUTF8.contains { rootUTF8 in
                Self.isSameOrSubpathUTF8(normUTF8, prefixUTF8: rootUTF8)
            }
            if inScope {
                targetDirs.insert(norm)
            }
        }

        if targetDirs.isEmpty {
            nextArena.stats.lastEventId = max(nextArena.stats.lastEventId, latestEventId)
            return nextArena
        }

        didMutate = true

        // Detect if any target directory no longer exists on disk (recursively invalidate subtree)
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

        // Determine affected directory indices in nextArena
        var directRefreshDirIndices = Set<Int32>()
        for dir in existingDirsToRescan {
            let idx = nextArena.internDirectory(dir)
            directRefreshDirIndices.insert(idx)
        }

        var subtreeRemovedDirIndices = Set<Int32>()
        var removedDirTargetsByParent: [Int32: [[UInt8]]] = [:]
        if !removedDirPrefixes.isEmpty {
            let removedPrefixesUTF8 = removedDirPrefixes.map { Array($0.utf8) }
            for i in 0..<nextArena.directories.count {
                let dpathUTF8 = Array(nextArena.directories[i].fullPath.utf8)
                for prefixUTF8 in removedPrefixesUTF8 {
                    if Self.isSameOrSubpathUTF8(dpathUTF8, prefixUTF8: prefixUTF8) {
                        subtreeRemovedDirIndices.insert(Int32(i))
                        break
                    }
                }
            }
            for remPath in removedDirPrefixes {
                let parentRaw = (remPath as NSString).deletingLastPathComponent
                let parentNorm = CompactFileArena.normalizePath(parentRaw.isEmpty ? "/" : parentRaw)
                if let pIdx = nextArena.dirPathToIndex[parentNorm] {
                    let baseUTF8 = Array((remPath as NSString).lastPathComponent.utf8)
                    removedDirTargetsByParent[pIdx, default: []].append(baseUTF8)
                }
            }
        }

        let invalidatedParentIndices = directRefreshDirIndices.union(subtreeRemovedDirIndices)

        // Tombstone old records in invalidated directories & removed directory records themselves (zero String allocations!)
        var removedFiles = 0
        var removedDirs = 0
        var removedBytes: Int64 = 0

        for i in 0..<nextArena.records.count {
            let rec = nextArena.records[i]
            if rec.isDeleted { continue }

            var shouldDelete = invalidatedParentIndices.contains(rec.parentIndex)
            if !shouldDelete && rec.isDirectory, let candidateNames = removedDirTargetsByParent[rec.parentIndex] {
                let start = Int(rec.nameOffset)
                let len = Int(rec.nameLength)
                if start >= 0 && start + len <= nextArena.nameBytes.count {
                    shouldDelete = nextArena.nameBytes.withUnsafeBufferPointer { nb in
                        let recNamePtr = nb.baseAddress!.advanced(by: start)
                        return candidateNames.contains { cand in
                            cand.count == len && cand.withUnsafeBufferPointer { cBuf in
                                memcmp(recNamePtr, cBuf.baseAddress!, len) == 0
                            }
                        }
                    }
                }
            }

            if shouldDelete {
                nextArena.records[i].flags |= EntryFlags.isDeleted.rawValue
                nextArena.deletedCount += 1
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
        let rootsContainSlash = configuration.rootPaths.contains { CompactFileArena.normalizePath($0) == "/" }

        while let dir = queue.popLast() {
            if !scannedInTurn.insert(dir).inserted { continue }
            let parentIdx = nextArena.internDirectory(dir)
            let scanRes = Self.scanSingleDirectory(
                dirPath: dir,
                excludedNames: excludedNames,
                excludedPaths: excludedPathsSet,
                skipFirmlinks: rootsContainSlash,
                indexPackages: configuration.indexInsidePackages
            )

            for item in scanRes.items {
                let isDir = (item.objType == UInt8(CFS_OBJ_DIRECTORY.rawValue))
                let isSym = (item.objType == UInt8(CFS_OBJ_SYMLINK.rawValue))
                let isHid = (item.flags & UInt8(CFS_FLAG_HIDDEN)) != 0

                item.nameBytes.withUnsafeBufferPointer { buf in
                    _ = nextArena.appendEntry(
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
                if nextArena.dirPathToIndex[child.path] == nil {
                    queue.append(child.path)
                }
            }
        }

        nextArena.stats.totalFiles = max(0, nextArena.stats.totalFiles - removedFiles + addedFiles)
        nextArena.stats.totalDirectories = max(0, nextArena.stats.totalDirectories - removedDirs + addedDirs)
        nextArena.stats.totalBytes = max(0, nextArena.stats.totalBytes - removedBytes + addedBytes)
        nextArena.stats.lastUpdated = Date()
        nextArena.stats.lastEventId = max(nextArena.stats.lastEventId, latestEventId)

        // Compact arena eagerly if tombstones exceed 5,000 or 10% of records
        if nextArena.deletedCount > 5_000 || (nextArena.deletedCount > 512 && nextArena.deletedCount * 10 > nextArena.records.count) {
            return Self.compactArena(nextArena)
        }
        return nextArena
    }

    public static func compactArena(_ source: CompactFileArena) -> CompactFileArena {
        var fresh = CompactFileArena(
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
