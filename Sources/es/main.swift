import Foundation
import EverythingCore

struct ESCommandLine {
    static func run() {
        let args = Array(CommandLine.arguments.dropFirst())

        if args.contains("-h") || args.contains("--help") {
            printHelp()
            return
        }
        if args.contains("-v") || args.contains("--version") {
            print("es (EverythingMac CLI) v\(EverythingCoreInfo.version)")
            return
        }

        var options = SearchOptions()
        let config = IndexConfiguration.load()
        options.includeHidden = config.showHiddenFilesByDefault

        var longFormat = false
        var countOnly = false
        var jsonOutput = false
        var nullDelimited = false
        var showStats = false
        var forceRebuild = false
        var customRoot: String?
        var explicitSortOrder: EverythingCore.SortOrder?
        var queryParts: [String] = []

        var i = 0
        while i < args.count {
            let arg = args[i]
            switch arg {
            case "-r", "--regex":
                options.enableRegex = true
            case "-i", "--case":
                options.matchCase = true
            case "-w", "--whole-word":
                options.matchWholeWord = true
            case "-p", "--match-path":
                options.matchPath = true
            case "-a", "--hidden":
                options.includeHidden = true
            case "--no-hidden":
                options.includeHidden = false
            case "-l", "--long":
                longFormat = true
            case "-c", "--count":
                countOnly = true
            case "--json":
                jsonOutput = true
            case "-0", "--null":
                nullDelimited = true
            case "--stat", "--stats":
                showStats = true
            case "--rebuild":
                forceRebuild = true
            case "--asc":
                explicitSortOrder = .ascending
            case "--desc":
                explicitSortOrder = .descending
            case "-n", "--max-results":
                if i + 1 < args.count, let limit = Int(args[i + 1]), limit >= 0 {
                    options.maxResults = limit
                    i += 1
                }
            case "-s", "--sort":
                if i + 1 < args.count {
                    let rawSort = args[i + 1].lowercased()
                    i += 1
                    parseSortFlag(rawSort, into: &options, explicitOrder: &explicitSortOrder)
                }
            case "-t", "--type":
                if i + 1 < args.count {
                    let rawType = args[i + 1].lowercased()
                    i += 1
                    if let matched = FileCategory.allCases.first(where: {
                        $0.englishKeyword == rawType || $0.displayName == rawType
                    }) {
                        options.categoryFilter = matched
                    }
                }
            case "--root":
                if i + 1 < args.count {
                    customRoot = (args[i + 1] as NSString).expandingTildeInPath
                    i += 1
                }
            default:
                queryParts.append(arg)
            }
            i += 1
        }

        if let explicit = explicitSortOrder {
            options.sortOrder = explicit
        }

        // Load or build index
        let arena: CompactFileArena
        let indexer = FileIndexer()

        if let adHocRoot = customRoot {
            var tempCfg = config
            tempCfg.rootPaths = [adHocRoot]
            arena = indexer.buildIndex(configuration: tempCfg)
        } else if forceRebuild {
            fputs("正在扫描并重建共享索引...\n", stderr)
            let built = indexer.buildIndex(configuration: config)
            try? IndexPersistence.save(arena: built, configFingerprint: config.fingerprint)
            fputs(String(
                format: "索引完成：%@ 个对象 (耗时 %.0f ms)\n",
                EverythingFormatters.formatCount(built.activeCount),
                built.stats.scanDurationMs
            ), stderr)
            arena = built
            if queryParts.isEmpty && !showStats && !countOnly {
                return
            }
        } else if let cached = IndexPersistence.load(expectedFingerprint: config.fingerprint) {
            arena = cached
        } else {
            fputs("首次运行：正在建立初始索引缓存...\n", stderr)
            let built = indexer.buildIndex(configuration: config)
            try? IndexPersistence.save(arena: built, configFingerprint: config.fingerprint)
            arena = built
        }

        if showStats {
            let st = arena.stats
            print("EverythingMac 索引统计")
            print("  文件数量:   \(EverythingFormatters.formatCount(st.totalFiles))")
            print("  目录数量:   \(EverythingFormatters.formatCount(st.totalDirectories))")
            print("  总计大小:   \(EverythingFormatters.formatByteCount(st.totalBytes))")
            print("  更新时间:   \(EverythingFormatters.formatTimestamp(Int64(st.lastUpdated.timeIntervalSince1970)))")
            print("  加载/扫描:  \(String(format: "%.1f ms", st.scanDurationMs))")
            print("  缓存路径:   \(IndexConfiguration.defaultIndexCacheURL.path)")
            print("  索引范围:   \(config.rootPaths.joined(separator: ", "))")
            if queryParts.isEmpty {
                return
            }
        }

        let queryString = queryParts.joined(separator: " ")
        let engine = QueryEngine()
        let result = engine.search(query: queryString, in: arena, options: options)

        if countOnly {
            print(result.totalMatchCount)
            return
        }

        if jsonOutput {
            var rows = [[String: Any]]()
            rows.reserveCapacity(result.matchingIndices.count)
            for idx in result.matchingIndices {
                if let item = arena.itemView(at: idx) {
                    rows.append([
                        "name": item.name,
                        "path": item.fullPath,
                        "directory": item.directoryPath,
                        "size": item.size,
                        "modified": item.modTime,
                        "isDirectory": item.isDirectory,
                        "category": item.category.englishKeyword
                    ])
                }
            }
            let payload: [String: Any] = [
                "totalMatches": result.totalMatchCount,
                "returned": rows.count,
                "elapsedMs": result.elapsedMs,
                "items": rows
            ]
            if let data = try? JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted, .sortedKeys]),
               let str = String(data: data, encoding: .utf8) {
                print(str)
            }
            return
        }

        for idx in result.matchingIndices {
            guard let item = arena.itemView(at: idx) else { continue }
            if nullDelimited {
                FileHandle.standardOutput.write(Data(item.fullPath.utf8))
                FileHandle.standardOutput.write(Data([0]))
            } else if longFormat {
                let szStr = item.isDirectory
                    ? "<DIR>".padding(toLength: 10, withPad: " ", startingAt: 0)
                    : EverythingFormatters.formatByteCount(item.size).leftPadding(toLength: 10, withPad: " ")
                let dmStr = EverythingFormatters.formatTimestamp(item.modTime)
                print("\(szStr)  \(dmStr)  \(item.fullPath)")
            } else {
                print(item.fullPath)
            }
        }
    }

    private static func parseSortFlag(_ raw: String, into options: inout SearchOptions, explicitOrder: inout EverythingCore.SortOrder?) {
        var key = raw
        if raw.hasSuffix("-desc") {
            key = String(raw.dropLast(5))
            explicitOrder = .descending
        } else if raw.hasSuffix("-asc") {
            key = String(raw.dropLast(4))
            explicitOrder = .ascending
        }

        switch key {
        case "name":
            options.sortField = .name
        case "path":
            options.sortField = .path
        case "size":
            options.sortField = .size
            if explicitOrder == nil { explicitOrder = .descending }
        case "dm", "date", "modified":
            options.sortField = .dateModified
            if explicitOrder == nil { explicitOrder = .descending }
        case "ext", "type":
            options.sortField = .extensionName
        default:
            break
        }
    }

    private static func printHelp() {
        print("""
        es — EverythingMac 命令行极速搜索工具 (v\(EverythingCoreInfo.version))

        用法:
          es [选项] <搜索表达式...>

        搜索选项:
          -i, --case              区分大小写
          -w, --whole-word        全字匹配
          -p, --match-path        匹配完整路径
          -r, --regex             启用正则表达式搜索
          -t, --type <类别>       按类型过滤: all|folder|doc|pic|audio|video|code|zip|exe
          -n, --max-results <N>   最多返回前 N 条结果
          -s, --sort <字段>       排序字段: name|path|size|dm|ext (支持后缀 -desc / -asc)
          -l, --long              显示文件大小与修改时间详情
          -c, --count             仅输出匹配总数
          -0, --null              以 NUL (\\0) 分隔输出路径 (配合 xargs -0)
              --json              输出 JSON 格式结果
              --root <目录>       临时针对指定目录实时扫描并搜索 (不修改全局缓存)
              --rebuild           强制重新扫描并更新共享磁盘缓存
              --stat              查看当前索引库统计信息
          -h, --help              显示此帮助信息

        Everything 语法示例:
          es "*.swift"                         通配符匹配所有 Swift 源码
          es "report 2026 pdf"                 同时包含多个关键词 (空格 = AND)
          es "ext:jpg;png;webp size:>2mb"      大于 2MB 的图片
          es "dm:today !node_modules"          今天修改过且排除 node_modules 的文件
          es --root ~/Downloads -l -s size     按大小倒序查看下载目录文件
        """)
    }
}

private extension String {
    func leftPadding(toLength newLength: Int, withPad pad: Character) -> String {
        if count >= newLength { return self }
        return String(repeating: pad, count: newLength - count) + self
    }
}

ESCommandLine.run()
