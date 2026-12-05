import Foundation
import CFastScanner

public enum EverythingCoreInfo {
    public static let version = "1.0.1"
    public static let appName = "EverythingMac"
}

/// High-level file category matching Voidtools Everything filters
public enum FileCategory: UInt8, CaseIterable, Codable, Sendable {
    case all        = 0
    case folder     = 1
    case document   = 2
    case picture    = 3
    case audio      = 4
    case video      = 5
    case code       = 6
    case compressed = 7
    case executable = 8
    case other      = 9

    public var displayName: String {
        switch self {
        case .all:        return "全部"
        case .folder:     return "文件夹"
        case .document:   return "文档"
        case .picture:    return "图片"
        case .audio:      return "音频"
        case .video:      return "视频"
        case .code:       return "代码"
        case .compressed: return "压缩包"
        case .executable: return "应用/可执行"
        case .other:      return "其他"
        }
    }

    public var englishKeyword: String {
        switch self {
        case .all:        return "all"
        case .folder:     return "folder"
        case .document:   return "doc"
        case .picture:    return "pic"
        case .audio:      return "audio"
        case .video:      return "video"
        case .code:       return "code"
        case .compressed: return "zip"
        case .executable: return "exe"
        case .other:      return "other"
        }
    }

    private static let pictureExts: Set<String> = [
        "jpg", "jpeg", "png", "gif", "webp", "heic", "heif", "bmp", "tiff", "tif",
        "svg", "ico", "icns", "raw", "cr2", "nef", "arw", "dng", "psd", "ai", "sketch"
    ]
    private static let audioExts: Set<String> = [
        "mp3", "m4a", "aac", "flac", "wav", "ogg", "opus", "wma", "aiff", "alac", "ape", "mid", "midi"
    ]
    private static let videoExts: Set<String> = [
        "mp4", "mkv", "mov", "avi", "wmv", "flv", "webm", "m4v", "mpeg", "mpg", "ts", "3gp", "rmvb"
    ]
    private static let documentExts: Set<String> = [
        "pdf", "doc", "docx", "xls", "xlsx", "ppt", "pptx", "txt", "md", "markdown",
        "rtf", "pages", "numbers", "key", "csv", "epub", "mobi", "odt", "ods", "odp", "tex"
    ]
    private static let codeExts: Set<String> = [
        "swift", "c", "h", "cpp", "hpp", "cc", "m", "mm", "rs", "go", "py", "js", "ts",
        "jsx", "tsx", "java", "kt", "kts", "scala", "rb", "php", "cs", "html", "htm",
        "css", "scss", "less", "vue", "svelte", "json", "yaml", "yml", "toml", "xml",
        "sql", "sh", "zsh", "bash", "fish", "lua", "r", "dart", "zig", "proto", "graphql"
    ]
    private static let compressedExts: Set<String> = [
        "zip", "rar", "7z", "tar", "gz", "tgz", "bz2", "xz", "zst", "lz4", "dmg", "iso", "pkg", "cab"
    ]
    private static let executableExts: Set<String> = [
        "app", "command", "bin", "run", "exe", "msi", "apk", "ipa", "dylib", "so", "wasm"
    ]
    public static let macPackageExts: Set<String> = [
        "app", "framework", "bundle", "plugin", "xcodeproj", "xcworkspace",
        "playground", "photoslibrary", "xcodeproj", "qlgenerator", "prefpane", "saver"
    ]

    public static func classify(lowercaseExtension ext: String, isDirectory: Bool, isPackage: Bool) -> FileCategory {
        if isPackage {
            if ext == "app" || ext == "prefpane" {
                return .executable
            }
            return .folder
        }
        if isDirectory {
            return .folder
        }
        if ext.isEmpty {
            return .other
        }
        if documentExts.contains(ext)   { return .document }
        if codeExts.contains(ext)       { return .code }
        if pictureExts.contains(ext)    { return .picture }
        if videoExts.contains(ext)      { return .video }
        if audioExts.contains(ext)      { return .audio }
        if compressedExts.contains(ext) { return .compressed }
        if executableExts.contains(ext) { return .executable }
        return .other
    }
}

/// Bitmask flags stored in FileRecord.flags
public struct EntryFlags: OptionSet, Sendable {
    public let rawValue: UInt8
    public init(rawValue: UInt8) { self.rawValue = rawValue }

    public static let isDirectory = EntryFlags(rawValue: 1 << 0)
    public static let isSymlink   = EntryFlags(rawValue: 1 << 1)
    public static let isHidden    = EntryFlags(rawValue: 1 << 2)
    public static let isPackage   = EntryFlags(rawValue: 1 << 3)
    public static let isDeleted   = EntryFlags(rawValue: 1 << 7)
}

/// Fixed 32-byte value record representing a single file or directory in the arena.
/// Zero heap pointers or ARC overhead; allows scanning 1,000,000 items in a few milliseconds.
public struct FileRecord: Sendable {
    public var nameOffset: UInt32
    public var nameLength: UInt16
    public var extOffset: UInt16     // Offset after '.' within name, or 0xFFFF if none
    public var flags: UInt8
    public var category: UInt8
    public var reserved: UInt16
    public var parentIndex: Int32    // Index into CompactFileArena.directories
    public var size: Int64
    public var modTime: Int64

    @inline(__always)
    public init(
        nameOffset: UInt32,
        nameLength: UInt16,
        extOffset: UInt16,
        flags: UInt8,
        category: UInt8,
        parentIndex: Int32,
        size: Int64,
        modTime: Int64
    ) {
        self.nameOffset = nameOffset
        self.nameLength = nameLength
        self.extOffset = extOffset
        self.flags = flags
        self.category = category
        self.reserved = 0
        self.parentIndex = parentIndex
        self.size = size
        self.modTime = modTime
    }

    @inline(__always)
    public var entryFlags: EntryFlags {
        EntryFlags(rawValue: flags)
    }

    @inline(__always)
    public var fileCategory: FileCategory {
        FileCategory(rawValue: category) ?? .other
    }

    @inline(__always)
    public var isDeleted: Bool {
        (flags & EntryFlags.isDeleted.rawValue) != 0
    }

    @inline(__always)
    public var isDirectory: Bool {
        (flags & EntryFlags.isDirectory.rawValue) != 0
    }

    @inline(__always)
    public var isPackage: Bool {
        (flags & EntryFlags.isPackage.rawValue) != 0
    }

    @inline(__always)
    public var isHidden: Bool {
        (flags & EntryFlags.isHidden.rawValue) != 0
    }
}

/// Directory entry in the shared parent-directory table
public struct DirectoryNode: Sendable {
    public var fullPath: String
    public var lowerPathBytes: [UInt8]
    public var parentDirIndex: Int32

    public init(fullPath: String, parentDirIndex: Int32) {
        self.fullPath = fullPath
        var lower = Array(fullPath.utf8)
        for i in 0..<lower.count {
            let b = lower[i]
            if b >= 0x41 && b <= 0x5A {
                lower[i] = b | 0x20
            }
        }
        self.lowerPathBytes = lower
        self.parentDirIndex = parentDirIndex
    }
}

/// Materialized view model for displaying a single row in UI or CLI
public struct FileItemView: Sendable, Equatable {
    public let recordIndex: Int32
    public let name: String
    public let directoryPath: String
    public let fullPath: String
    public let ext: String
    public let size: Int64
    public let modTime: Int64
    public let isDirectory: Bool
    public let isPackage: Bool
    public let isHidden: Bool
    public let category: FileCategory
}

public enum SortField: String, CaseIterable, Codable, Sendable {
    case name          = "name"
    case path          = "path"
    case size          = "size"
    case dateModified  = "dm"
    case extensionName = "ext"

    public var displayName: String {
        switch self {
        case .name:          return "名称"
        case .path:          return "路径"
        case .size:          return "大小"
        case .dateModified:  return "修改时间"
        case .extensionName: return "类型/扩展名"
        }
    }
}

public enum SortOrder: String, Codable, Sendable {
    case ascending
    case descending

    public mutating func toggle() {
        self = (self == .ascending) ? .descending : .ascending
    }
}

public struct IndexStats: Sendable {
    public var totalFiles: Int
    public var totalDirectories: Int
    public var totalBytes: Int64
    public var lastUpdated: Date
    public var scanDurationMs: Double
    public var lastEventId: UInt64

    public init(
        totalFiles: Int = 0,
        totalDirectories: Int = 0,
        totalBytes: Int64 = 0,
        lastUpdated: Date = Date(),
        scanDurationMs: Double = 0,
        lastEventId: UInt64 = 0
    ) {
        self.totalFiles = totalFiles
        self.totalDirectories = totalDirectories
        self.totalBytes = totalBytes
        self.lastUpdated = lastUpdated
        self.scanDurationMs = scanDurationMs
        self.lastEventId = lastEventId
    }

    public var totalItems: Int {
        totalFiles + totalDirectories
    }
}

/// High-performance packed file index arena modeled after Voidtools Everything.
/// Value-type `struct` backed by `ContiguousArray` & `Dictionary` Copy-On-Write storage:
/// readers (search threads & UI) hold immutable snapshots whose buffers are never invalidated by background updates.
public struct CompactFileArena: Sendable {
    public internal(set) var records: ContiguousArray<FileRecord>
    public internal(set) var nameBytes: ContiguousArray<UInt8>
    public internal(set) var lowerNameBytes: ContiguousArray<UInt8>
    public internal(set) var directories: ContiguousArray<DirectoryNode>
    public internal(set) var dirPathToIndex: [String: Int32]
    public internal(set) var deletedCount: Int
    public internal(set) var stats: IndexStats

    public init(
        records: ContiguousArray<FileRecord> = [],
        nameBytes: ContiguousArray<UInt8> = [],
        lowerNameBytes: ContiguousArray<UInt8> = [],
        directories: ContiguousArray<DirectoryNode> = [],
        dirPathToIndex: [String: Int32] = [:],
        deletedCount: Int = 0,
        stats: IndexStats = IndexStats()
    ) {
        self.records = records
        self.nameBytes = nameBytes
        self.lowerNameBytes = lowerNameBytes
        self.directories = directories
        self.dirPathToIndex = dirPathToIndex
        self.deletedCount = deletedCount
        self.stats = stats
    }

    public var activeCount: Int {
        max(0, records.count - deletedCount)
    }

    /// Rebuilds `lowerNameBytes` from `nameBytes` using fast ASCII lowercasing (1:1 byte offset invariant).
    public static func buildLowerNameBytes(from source: ContiguousArray<UInt8>) -> ContiguousArray<UInt8> {
        var lower = ContiguousArray<UInt8>(repeating: 0, count: source.count)
        source.withUnsafeBufferPointer { srcBuf in
            lower.withUnsafeMutableBufferPointer { dstBuf in
                guard let src = srcBuf.baseAddress, let dst = dstBuf.baseAddress else { return }
                for i in 0..<srcBuf.count {
                    let b = src[i]
                    dst[i] = (b >= 0x41 && b <= 0x5A) ? (b | 0x20) : b
                }
            }
        }
        return lower
    }

    /// Extracts the display name String for a record
    @inline(__always)
    public func name(for record: FileRecord) -> String {
        let start = Int(record.nameOffset)
        let end = start + Int(record.nameLength)
        guard start >= 0, end <= nameBytes.count else { return "" }
        return nameBytes.withUnsafeBufferPointer { buf in
            let slice = UnsafeBufferPointer(rebasing: buf[start..<end])
            return String(decoding: slice, as: UTF8.self)
        }
    }

    /// Extracts the lowercase extension String for a record
    @inline(__always)
    public func fileExtension(for record: FileRecord) -> String {
        guard record.extOffset != 0xFFFF, record.extOffset < record.nameLength else {
            return ""
        }
        let start = Int(record.nameOffset) + Int(record.extOffset)
        let end = Int(record.nameOffset) + Int(record.nameLength)
        guard start >= 0, end <= lowerNameBytes.count else { return "" }
        return lowerNameBytes.withUnsafeBufferPointer { buf in
            let slice = UnsafeBufferPointer(rebasing: buf[start..<end])
            return String(decoding: slice, as: UTF8.self)
        }
    }

    /// Returns the parent directory path String in O(1)
    @inline(__always)
    public func directoryPath(for record: FileRecord) -> String {
        let idx = Int(record.parentIndex)
        guard idx >= 0, idx < directories.count else { return "/" }
        return directories[idx].fullPath
    }

    /// Materializes a complete `FileItemView` for UI / CLI rendering
    public func itemView(at recordIndex: Int32) -> FileItemView? {
        let idx = Int(recordIndex)
        guard idx >= 0, idx < records.count else { return nil }
        let rec = records[idx]
        if rec.isDeleted { return nil }

        let itemName = name(for: rec)
        let dirPath = directoryPath(for: rec)
        let fullPath: String
        if dirPath == "/" {
            fullPath = "/" + itemName
        } else {
            fullPath = dirPath + "/" + itemName
        }

        return FileItemView(
            recordIndex: recordIndex,
            name: itemName,
            directoryPath: dirPath,
            fullPath: fullPath,
            ext: fileExtension(for: rec),
            size: rec.size,
            modTime: rec.modTime,
            isDirectory: rec.isDirectory,
            isPackage: rec.isPackage,
            isHidden: rec.isHidden,
            category: rec.fileCategory
        )
    }

    /// Appends a single record to the arena (used during incremental updates and indexing)
    @discardableResult
    public mutating func appendEntry(
        nameUTF8: UnsafeBufferPointer<UInt8>,
        parentDirIndex: Int32,
        isDirectory: Bool,
        isSymlink: Bool,
        isHidden: Bool,
        size: Int64,
        modTime: Int64
    ) -> Int32 {
        let offset = UInt32(nameBytes.count)
        let length = UInt16(min(nameUTF8.count, Int(UInt16.max)))

        var lastDot: Int = -1
        for i in 0..<Int(length) {
            let b = nameUTF8[i]
            nameBytes.append(b)
            lowerNameBytes.append((b >= 0x41 && b <= 0x5A) ? (b | 0x20) : b)
            if b == 0x2E && i > 0 { // '.' not at index 0 (leading dotfile without ext has no ext)
                lastDot = i
            }
        }

        let extOff: UInt16
        var extLower = ""
        if lastDot >= 0 && (lastDot + 1) < Int(length) {
            extOff = UInt16(lastDot + 1)
            let start = Int(offset) + Int(extOff)
            let end = Int(offset) + Int(length)
            lowerNameBytes.withUnsafeBufferPointer { buf in
                extLower = String(decoding: UnsafeBufferPointer(rebasing: buf[start..<end]), as: UTF8.self)
            }
        } else {
            extOff = 0xFFFF
        }

        let isPkg = isDirectory && !extLower.isEmpty && FileCategory.macPackageExts.contains(extLower)
        var fl: EntryFlags = []
        if isDirectory { fl.insert(.isDirectory) }
        if isSymlink   { fl.insert(.isSymlink) }
        if isHidden    { fl.insert(.isHidden) }
        if isPkg       { fl.insert(.isPackage) }

        let cat = FileCategory.classify(lowercaseExtension: extLower, isDirectory: isDirectory, isPackage: isPkg)

        let rec = FileRecord(
            nameOffset: offset,
            nameLength: length,
            extOffset: extOff,
            flags: fl.rawValue,
            category: cat.rawValue,
            parentIndex: parentDirIndex,
            size: isDirectory ? 0 : size,
            modTime: modTime
        )
        let idx = Int32(records.count)
        records.append(rec)
        return idx
    }

    /// Interns or looks up a directory path in `directories`
    public mutating func internDirectory(_ path: String) -> Int32 {
        let normalized = Self.normalizePath(path)
        if let existing = dirPathToIndex[normalized] {
            return existing
        }
        let parentIdx: Int32
        if normalized == "/" {
            parentIdx = -1
        } else {
            let parentPath = (normalized as NSString).deletingLastPathComponent
            parentIdx = internDirectory(parentPath.isEmpty ? "/" : parentPath)
        }
        let newIdx = Int32(directories.count)
        directories.append(DirectoryNode(fullPath: normalized, parentDirIndex: parentIdx))
        dirPathToIndex[normalized] = newIdx
        return newIdx
    }

    public static func normalizePath(_ path: String) -> String {
        if path.isEmpty || path == "/" { return "/" }
        var p = path
        while p.count > 1 && p.hasSuffix("/") {
            p.removeLast()
        }
        return p
    }
}
