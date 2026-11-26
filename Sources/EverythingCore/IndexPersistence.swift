import Foundation

/// Ultra-fast binary persistence for `CompactFileArena` (`.evidx` format).
/// Serializes and deserializes hundreds of thousands of records in milliseconds using contiguous memory blocks.
public enum IndexPersistence {
    private static let magicBytes: [UInt8] = Array("EVIDX001".utf8) // 8 bytes
    private static let formatVersion: UInt32 = 1

    public struct CacheMetadata {
        public let configFingerprint: UInt64
        public let lastUpdatedEpoch: Int64
        public let lastEventId: UInt64
        public let recordCount: Int
    }

    private struct BinaryHeader {
        var magic: (UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8)
        var version: UInt32
        var reserved: UInt32
        var configFingerprint: UInt64
        var recordCount: UInt64
        var dirCount: UInt64
        var nameBytesCount: UInt64
        var totalFiles: UInt64
        var totalDirectories: UInt64
        var totalBytes: Int64
        var lastUpdatedEpoch: Int64
        var lastEventId: UInt64
    }

    public static func save(
        arena: CompactFileArena,
        configFingerprint: UInt64,
        to url: URL = IndexConfiguration.defaultIndexCacheURL
    ) throws {
        // Compact before saving if there are tombstones
        let target = arena.deletedCount > 0 ? FileIndexer.compactArena(arena) : arena

        let dir = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        // Encode directory table: [parentDirIndex: Int32, pathLen: UInt32, utf8Bytes...]
        var dirBlob = Data()
        dirBlob.reserveCapacity(target.directories.count * 48)
        for node in target.directories {
            var pIdx = node.parentDirIndex.littleEndian
            let utf8 = Array(node.fullPath.utf8)
            var len = UInt32(utf8.count).littleEndian
            withUnsafeBytes(of: &pIdx) { dirBlob.append(contentsOf: $0) }
            withUnsafeBytes(of: &len) { dirBlob.append(contentsOf: $0) }
            dirBlob.append(contentsOf: utf8)
        }

        var header = BinaryHeader(
            magic: (magicBytes[0], magicBytes[1], magicBytes[2], magicBytes[3],
                    magicBytes[4], magicBytes[5], magicBytes[6], magicBytes[7]),
            version: formatVersion.littleEndian,
            reserved: 0,
            configFingerprint: configFingerprint.littleEndian,
            recordCount: UInt64(target.records.count).littleEndian,
            dirCount: UInt64(target.directories.count).littleEndian,
            nameBytesCount: UInt64(target.nameBytes.count).littleEndian,
            totalFiles: UInt64(target.stats.totalFiles).littleEndian,
            totalDirectories: UInt64(target.stats.totalDirectories).littleEndian,
            totalBytes: target.stats.totalBytes.littleEndian,
            lastUpdatedEpoch: Int64(target.stats.lastUpdated.timeIntervalSince1970).littleEndian,
            lastEventId: target.stats.lastEventId.littleEndian
        )

        let recordsByteSize = target.records.count * MemoryLayout<FileRecord>.stride
        let totalCapacity = MemoryLayout<BinaryHeader>.size + dirBlob.count + recordsByteSize + target.nameBytes.count
        var outData = Data()
        outData.reserveCapacity(totalCapacity)

        withUnsafeBytes(of: &header) { outData.append(contentsOf: $0) }
        outData.append(dirBlob)

        target.records.withUnsafeBytes { rawBuf in
            if let base = rawBuf.baseAddress, rawBuf.count > 0 {
                outData.append(base.assumingMemoryBound(to: UInt8.self), count: rawBuf.count)
            }
        }

        target.nameBytes.withUnsafeBufferPointer { buf in
            if let base = buf.baseAddress, buf.count > 0 {
                outData.append(base, count: buf.count)
            }
        }

        try outData.write(to: url, options: .atomic)
    }

    public static func load(
        from url: URL = IndexConfiguration.defaultIndexCacheURL,
        expectedFingerprint: UInt64? = nil
    ) -> CompactFileArena? {
        let startTime = CFAbsoluteTimeGetCurrent()
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe) else {
            return nil
        }

        let headerSize = MemoryLayout<BinaryHeader>.size
        guard data.count >= headerSize else { return nil }

        var header = BinaryHeader(
            magic: (0, 0, 0, 0, 0, 0, 0, 0),
            version: 0,
            reserved: 0,
            configFingerprint: 0,
            recordCount: 0,
            dirCount: 0,
            nameBytesCount: 0,
            totalFiles: 0,
            totalDirectories: 0,
            totalBytes: 0,
            lastUpdatedEpoch: 0,
            lastEventId: 0
        )
        _ = withUnsafeMutableBytes(of: &header) { dst in
            data.copyBytes(to: dst, from: 0..<headerSize)
        }

        let magicArr = [header.magic.0, header.magic.1, header.magic.2, header.magic.3,
                        header.magic.4, header.magic.5, header.magic.6, header.magic.7]
        guard magicArr == magicBytes,
              UInt32(littleEndian: header.version) == formatVersion else {
            return nil
        }

        let fingerprint = UInt64(littleEndian: header.configFingerprint)
        if let expected = expectedFingerprint, expected != fingerprint {
            return nil
        }

        let dirCount = Int(UInt64(littleEndian: header.dirCount))
        let recordCount = Int(UInt64(littleEndian: header.recordCount))
        let nameBytesCount = Int(UInt64(littleEndian: header.nameBytesCount))

        return data.withUnsafeBytes { rawBuf -> CompactFileArena? in
            guard let base = rawBuf.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return nil }
            var cursor = headerSize
            let totalLen = rawBuf.count

            var directories = ContiguousArray<DirectoryNode>()
            directories.reserveCapacity(dirCount)
            var dirMap = [String: Int32](minimumCapacity: dirCount)

            for i in 0..<dirCount {
                guard cursor + 8 <= totalLen else { return nil }
                var pIdxLE: Int32 = 0
                var pathLenLE: UInt32 = 0
                memcpy(&pIdxLE, base.advanced(by: cursor), 4)
                memcpy(&pathLenLE, base.advanced(by: cursor + 4), 4)
                cursor += 8

                let pIdx = Int32(littleEndian: pIdxLE)
                let pathLen = Int(UInt32(littleEndian: pathLenLE))
                guard pathLen >= 0, cursor + pathLen <= totalLen else { return nil }

                let strBuf = UnsafeBufferPointer(start: base.advanced(by: cursor), count: pathLen)
                let fullPath = String(decoding: strBuf, as: UTF8.self)
                cursor += pathLen

                directories.append(DirectoryNode(fullPath: fullPath, parentDirIndex: pIdx))
                dirMap[fullPath] = Int32(i)
            }

            let recordsByteLen = recordCount * MemoryLayout<FileRecord>.stride
            guard cursor + recordsByteLen + nameBytesCount <= totalLen else { return nil }

            var records = ContiguousArray<FileRecord>(
                repeating: FileRecord(
                    nameOffset: 0, nameLength: 0, extOffset: 0xFFFF,
                    flags: 0, category: 0, parentIndex: -1, size: 0, modTime: 0
                ),
                count: recordCount
            )
            if recordsByteLen > 0 {
                records.withUnsafeMutableBytes { dst in
                    if let dstBase = dst.baseAddress {
                        memcpy(dstBase, base.advanced(by: cursor), recordsByteLen)
                    }
                }
            }
            cursor += recordsByteLen

            var nameBytes = ContiguousArray<UInt8>(repeating: 0, count: nameBytesCount)
            if nameBytesCount > 0 {
                nameBytes.withUnsafeMutableBufferPointer { dst in
                    if let dstBase = dst.baseAddress {
                        memcpy(dstBase, base.advanced(by: cursor), nameBytesCount)
                    }
                }
            }

            let lowerNameBytes = CompactFileArena.buildLowerNameBytes(from: nameBytes)
            let loadMs = (CFAbsoluteTimeGetCurrent() - startTime) * 1000.0
            let stats = IndexStats(
                totalFiles: Int(UInt64(littleEndian: header.totalFiles)),
                totalDirectories: Int(UInt64(littleEndian: header.totalDirectories)),
                totalBytes: Int64(littleEndian: header.totalBytes),
                lastUpdated: Date(timeIntervalSince1970: TimeInterval(Int64(littleEndian: header.lastUpdatedEpoch))),
                scanDurationMs: loadMs,
                lastEventId: UInt64(littleEndian: header.lastEventId)
            )

            return CompactFileArena(
                records: records,
                nameBytes: nameBytes,
                lowerNameBytes: lowerNameBytes,
                directories: directories,
                dirPathToIndex: dirMap,
                deletedCount: 0,
                stats: stats
            )
        }
    }
}
