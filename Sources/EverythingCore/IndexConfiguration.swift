import Foundation

/// Hotkey preset choices for summoning EverythingMac globally
public enum GlobalHotkeyPreset: String, CaseIterable, Codable, Sendable {
    case optionSpace        = "option_space"         // ⌥ Space
    case controlOptionSpace = "ctrl_option_space"    // ⌃⌥ Space
    case cmdShiftE          = "cmd_shift_e"          // ⌘⇧ E
    case cmdShiftF          = "cmd_shift_f"          // ⌘⇧ F
    case disabled           = "disabled"             // 关闭

    public var displayName: String {
        switch self {
        case .optionSpace:        return "⌥ Space (Option + 空格)"
        case .controlOptionSpace: return "⌃⌥ Space (Ctrl + Option + 空格)"
        case .cmdShiftE:          return "⌘⇧ E (Command + Shift + E)"
        case .cmdShiftF:          return "⌘⇧ F (Command + Shift + F)"
        case .disabled:           return "禁用全局快捷键"
        }
    }

    public var shortLabel: String {
        switch self {
        case .optionSpace:        return "⌥Space"
        case .controlOptionSpace: return "⌃⌥Space"
        case .cmdShiftE:          return "⌘⇧E"
        case .cmdShiftF:          return "⌘⇧F"
        case .disabled:           return "无"
        }
    }
}

/// Persistent configuration shared between EverythingMac.app and the `es` CLI
public struct IndexConfiguration: Codable, Equatable, Sendable {
    public var rootPaths: [String]
    public var excludedDirNames: [String]
    public var excludedPaths: [String]
    public var indexInsidePackages: Bool
    public var showHiddenFilesByDefault: Bool
    public var hotkeyPreset: GlobalHotkeyPreset

    public init(
        rootPaths: [String]? = nil,
        excludedDirNames: [String]? = nil,
        excludedPaths: [String]? = nil,
        indexInsidePackages: Bool = false,
        showHiddenFilesByDefault: Bool = true,
        hotkeyPreset: GlobalHotkeyPreset = .optionSpace
    ) {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        self.rootPaths = rootPaths ?? Self.defaultRootPaths(home: home)
        self.excludedDirNames = excludedDirNames ?? [
            ".Trash",
            ".Spotlight-V100",
            ".fseventsd",
            ".DocumentRevisions-V100",
            ".TemporaryItems",
            ".DS_Store"
        ]
        self.excludedPaths = excludedPaths ?? [
            "/System/Volumes/Data",
            "/System/Volumes/VM",
            "/System/Volumes/Preboot",
            "/System/Volumes/Update",
            "/System/Volumes/Recovery",
            "/dev",
            "/net",
            "/home",
            "/Volumes/Recovery",
            "/private/var/vm",
            Self.appSupportDirectory.path
        ]
        self.indexInsidePackages = indexInsidePackages
        self.showHiddenFilesByDefault = showHiddenFilesByDefault
        self.hotkeyPreset = hotkeyPreset
    }

    public static func defaultRootPaths(home: String) -> [String] {
        var paths: [String] = []
        if FileManager.default.fileExists(atPath: home) {
            paths.append(home)
        }
        for candidate in ["/Applications", "/System/Applications"] {
            if FileManager.default.fileExists(atPath: candidate) && !paths.contains(candidate) {
                paths.append(candidate)
            }
        }
        return paths
    }

    /// Always includes `appSupportDirectory` even when loading older config.json files,
    /// preventing index cache writes (`index.evidx`) from re-triggering incremental indexing.
    public var effectiveExcludedPaths: Set<String> {
        var result = Set(excludedPaths.map { CompactFileArena.normalizePath($0) })
        result.insert(CompactFileArena.normalizePath(Self.appSupportDirectory.path))
        return result
    }

    /// Computes a deterministic 64-bit FNV-1a fingerprint so cache invalidation detects scope changes
    public var fingerprint: UInt64 {
        var hash: UInt64 = 14695981039346656037
        let mix = { (str: String) in
            for b in str.utf8 {
                hash ^= UInt64(b)
                hash &*= 1099511628211
            }
            hash ^= 0xFF
            hash &*= 1099511628211
        }
        for p in rootPaths.sorted() { mix(CompactFileArena.normalizePath(p)) }
        for e in excludedDirNames.sorted() { mix(e) }
        for p in excludedPaths.sorted() { mix(CompactFileArena.normalizePath(p)) }
        mix(indexInsidePackages ? "pkg:1" : "pkg:0")
        return hash
    }

    // MARK: - Shared Storage Paths

    public static var appSupportDirectory: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        let dir = base.appendingPathComponent("EverythingMac", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    public static var configFileURL: URL {
        appSupportDirectory.appendingPathComponent("config.json")
    }

    public static var defaultIndexCacheURL: URL {
        appSupportDirectory.appendingPathComponent("index.evidx")
    }

    public static func load(from url: URL = configFileURL) -> IndexConfiguration {
        guard let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode(IndexConfiguration.self, from: data) else {
            return IndexConfiguration()
        }
        return decoded
    }

    public func save(to url: URL = configFileURL) throws {
        let dir = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(self)
        try data.write(to: url, options: .atomic)
    }
}
