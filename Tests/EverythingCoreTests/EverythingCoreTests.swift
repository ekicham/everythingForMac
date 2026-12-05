import Foundation
import EverythingCore

@main
struct EverythingTestsRunner {
    private static var passed = 0
    private static var failed = 0

    private static func check(_ condition: @autoclosure () -> Bool, _ message: String, file: String = #fileID, line: Int = #line) {
        if condition() {
            passed += 1
        } else {
            failed += 1
            fputs("FAIL [\(file):\(line)] \(message)\n", stderr)
        }
    }

    static func main() {
        print("=== Running EverythingMac v\(EverythingCoreInfo.version) Unit, Concurrency & Performance Tests ===")
        testRecordMemoryLayout()
        testScannerPersistenceAndIncrementalUpdate()
        testEverythingQuerySyntaxAndSorting()
        testConcurrentSearchDuringIncrementalUpdates()
        testSynthetic100kBenchmark()

        print("=== Summary: \(passed) assertions passed, \(failed) failed ===")
        if failed > 0 {
            exit(1)
        }
    }

    // 1. Verify 32-byte compact FileRecord invariant
    static func testRecordMemoryLayout() {
        let stride = MemoryLayout<FileRecord>.stride
        check(stride == 32, "Expected FileRecord stride == 32 bytes, got \(stride)")
        print("[PASS] MemoryLayout<FileRecord>.stride == 32 bytes")
    }

    // 2. Real APFS filesystem scan, binary .evidx persistence, excluded cache path, and incremental update
    static func testScannerPersistenceAndIncrementalUpdate() {
        let fm = FileManager.default
        let tempRoot = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("EverythingMacTest_\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: tempRoot) }

        let docsDir = tempRoot.appendingPathComponent("Documents", isDirectory: true)
        let srcDir = tempRoot.appendingPathComponent("src", isDirectory: true)
        let imgDir = tempRoot.appendingPathComponent("Pictures", isDirectory: true)
        let excludedDir = tempRoot.appendingPathComponent("node_modules/lodash", isDirectory: true)
        let appPkgDir = tempRoot.appendingPathComponent("Calculator.app/Contents/MacOS", isDirectory: true)

        for d in [docsDir, srcDir, imgDir, excludedDir, appPkgDir] {
            try! fm.createDirectory(at: d, withIntermediateDirectories: true)
        }

        // Populate diverse test files
        try! Data().write(to: docsDir.appendingPathComponent("empty.txt"))
        try! Data(repeating: 0x41, count: 2048).write(to: docsDir.appendingPathComponent("年度财务报告_2026.pdf"))
        try! Data(repeating: 0x42, count: 512).write(to: docsDir.appendingPathComponent("My Exact Notes.md"))
        try! Data(repeating: 0x43, count: 4096).write(to: srcDir.appendingPathComponent("QueryEngine.swift"))
        try! Data(repeating: 0x44, count: 1024).write(to: srcDir.appendingPathComponent("scanner_1.c"))
        try! Data(repeating: 0x45, count: 1024).write(to: srcDir.appendingPathComponent("scanner_2.h"))
        try! Data(repeating: 0x46, count: 128).write(to: srcDir.appendingPathComponent(".env.local"))
        try! Data(repeating: 0x47, count: 50_000).write(to: imgDir.appendingPathComponent("IMG_0042.JPG"))
        try! Data(repeating: 0x48, count: 60_000).write(to: imgDir.appendingPathComponent("avatar.webp"))
        try! Data(repeating: 0x49, count: 999).write(to: excludedDir.appendingPathComponent("ignored.js"))
        try! Data(repeating: 0x4A, count: 8192).write(to: appPkgDir.appendingPathComponent("CalculatorBin"))

        let cfg = IndexConfiguration(
            rootPaths: [tempRoot.path],
            excludedDirNames: ["node_modules"],
            excludedPaths: [],
            indexInsidePackages: false,
            showHiddenFilesByDefault: true
        )

        // Verify appSupportDirectory is always in effectiveExcludedPaths
        check(
            cfg.effectiveExcludedPaths.contains(CompactFileArena.normalizePath(IndexConfiguration.appSupportDirectory.path)),
            "effectiveExcludedPaths must always contain appSupportDirectory"
        )

        let indexer = FileIndexer()
        let arena = indexer.buildIndex(configuration: cfg)

        let engine = QueryEngine()
        let allRes = engine.search(query: "", in: arena)
        let allNames = Set(allRes.matchingIndices.compactMap { arena.itemView(at: $0)?.name })

        check(allNames.contains("年度财务报告_2026.pdf"), "Should index Chinese UTF-8 filename")
        check(allNames.contains(".env.local"), "Should index hidden dotfile")
        check(allNames.contains("Calculator.app"), "Should index .app bundle itself")
        check(!allNames.contains("CalculatorBin"), "Should NOT descend inside .app bundle when indexInsidePackages=false")
        check(!allNames.contains("ignored.js"), "Should skip excluded directory node_modules")

        // Verify .evidx binary persistence round-trip
        let cacheURL = tempRoot.appendingPathComponent("test_cache.evidx")
        try! IndexPersistence.save(arena: arena, configFingerprint: cfg.fingerprint, to: cacheURL)
        let loaded = IndexPersistence.load(from: cacheURL, expectedFingerprint: cfg.fingerprint)
        check(loaded != nil, "Loaded arena should not be nil")
        if let loaded = loaded {
            check(loaded.activeCount == arena.activeCount, "Loaded activeCount matches original (\(loaded.activeCount) == \(arena.activeCount))")
            let pdfRes = engine.search(query: "年度财务", in: loaded)
            check(pdfRes.totalMatchCount == 1, "Chinese filename query works after binary cache reload")
        }
        let wrongFpLoad = IndexPersistence.load(from: cacheURL, expectedFingerprint: cfg.fingerprint &+ 1)
        check(wrongFpLoad == nil, "Mismatched config fingerprint should invalidate cache")

        // Verify FSEvents inside appSupportDirectory does NOT mutate arena (breaks self-trigger loop!)
        var selfTriggerMutated = true
        _ = indexer.applyIncrementalUpdate(
            changedDirPaths: [IndexConfiguration.appSupportDirectory.path],
            latestEventId: 88888,
            to: arena,
            configuration: cfg,
            didMutate: &selfTriggerMutated
        )
        check(selfTriggerMutated == false, "Changes in appSupportDirectory must NOT trigger index mutation")

        // Verify incremental directory update (create + delete + new subfolder + deleted subfolder)
        try! fm.removeItem(at: srcDir.appendingPathComponent("scanner_1.c"))
        try! Data(repeating: 0x55, count: 8192).write(to: srcDir.appendingPathComponent("NewFeature.swift"))
        let subNewDir = srcDir.appendingPathComponent("submodule", isDirectory: true)
        try! fm.createDirectory(at: subNewDir, withIntermediateDirectories: true)
        try! Data(repeating: 0x56, count: 256).write(to: subNewDir.appendingPathComponent("helper.swift"))

        let updated = indexer.applyIncrementalUpdate(
            changedDirPaths: [srcDir.path],
            latestEventId: 99999,
            to: arena,
            configuration: cfg
        )

        // Original `arena` snapshot must remain untouched (COW guarantee!)
        check(engine.search(query: "scanner_1.c", in: arena).totalMatchCount == 1, "Original COW snapshot must still contain scanner_1.c")
        check(engine.search(query: "scanner_1.c", in: updated).totalMatchCount == 0, "Deleted file should no longer match in updated snapshot")
        check(engine.search(query: "NewFeature.swift", in: updated).totalMatchCount == 1, "Created file should match immediately")
        check(engine.search(query: "helper.swift", in: updated).totalMatchCount == 1, "File in newly created child directory should match")

        // Now remove the entire `submodule` directory and verify subtree removal
        try! fm.removeItem(at: subNewDir)
        let afterDirRemove = indexer.applyIncrementalUpdate(
            changedDirPaths: [subNewDir.path],
            latestEventId: 100000,
            to: updated,
            configuration: cfg
        )
        check(engine.search(query: "helper.swift", in: afterDirRemove).totalMatchCount == 0, "File inside deleted directory should be removed")
        check(engine.search(query: "submodule", in: afterDirRemove).totalMatchCount == 0, "Deleted directory record itself should be removed")

        print("[PASS] Scanner, COW snapshot isolation, self-trigger prevention, and incremental update verified")
    }

    // 3. Full Everything query language & sorting verification
    static func testEverythingQuerySyntaxAndSorting() {
        var arena = CompactFileArena()
        let dDocs = arena.internDirectory("/Users/demo/Documents")
        let dCode = arena.internDirectory("/Users/demo/Projects/App")
        let dMedia = arena.internDirectory("/Users/demo/Media")

        let now = Int64(Date().timeIntervalSince1970)
        let tenDaysAgo = now - 10 * 86400

        func add(_ name: String, dir: Int32, isDir: Bool = false, size: Int64 = 100, mod: Int64 = now) {
            let bytes = Array(name.utf8)
            bytes.withUnsafeBufferPointer { buf in
                _ = arena.appendEntry(
                    nameUTF8: buf,
                    parentDirIndex: dir,
                    isDirectory: isDir,
                    isSymlink: false,
                    isHidden: name.hasPrefix("."),
                    size: size,
                    modTime: mod
                )
            }
        }

        add("Report_2026_Final.pdf", dir: dDocs, size: 5 * 1024 * 1024, mod: now)
        add("report_2025_draft.pdf", dir: dDocs, size: 200 * 1024, mod: tenDaysAgo)
        add("Budget Summary.xlsx", dir: dDocs, size: 50 * 1024, mod: now)
        add("empty_note.txt", dir: dDocs, size: 0, mod: now)
        add("MainViewController.swift", dir: dCode, size: 18 * 1024, mod: now)
        add("test_1.py", dir: dCode, size: 2048, mod: tenDaysAgo)
        add("test_2.py", dir: dCode, size: 4096, mod: now)
        add("test_10.py", dir: dCode, size: 4096, mod: now)
        add("测试报告_A.docx", dir: dDocs, size: 120 * 1024, mod: now)
        add("IMG_2048.JPG", dir: dMedia, size: 12 * 1024 * 1024, mod: now)
        add("trailer.mp4", dir: dMedia, size: 250 * 1024 * 1024, mod: tenDaysAgo)
        add("Archives", dir: dDocs, isDir: true, size: 0, mod: now)

        let engine = QueryEngine()

        check(engine.search(query: "report pdf !draft", in: arena).totalMatchCount == 1, "AND + NOT")
        check(engine.search(query: "xlsx | mp4", in: arena).totalMatchCount == 2, "OR operator")
        check(engine.search(query: "<report 2025> | mp4", in: arena).totalMatchCount == 2, "Angle bracket grouping")
        check(engine.search(query: "\"Budget Summary\"", in: arena).totalMatchCount == 1, "Quoted phrase with space")
        check(engine.search(query: "*.py", in: arena).totalMatchCount == 3, "Glob *.py")
        check(engine.search(query: "test_?.py", in: arena).totalMatchCount == 2, "Single-char ? glob (excludes test_10.py)")
        check(engine.search(query: "测试报告_?.docx", in: arena).totalMatchCount == 1, "UTF-8 Chinese + ? glob")
        check(engine.search(query: "case:Report", in: arena).totalMatchCount == 1, "Inline case:Report")
        check(engine.search(query: "ww:test", in: arena).totalMatchCount == 0, "ww:test should not match test_1 because '_' is word char")
        check(engine.search(query: "ww:Budget", in: arena).totalMatchCount == 1, "ww:Budget matches Budget Summary.xlsx")
        check(engine.search(query: "ext:swift;py", in: arena).totalMatchCount == 4, "ext:swift;py")
        check(engine.search(query: "size:empty", in: arena).totalMatchCount == 1, "size:empty")
        check(engine.search(query: "size:>10mb", in: arena).totalMatchCount == 2, "size:>10mb (12MB JPG + 250MB MP4)")
        check(engine.search(query: "size:1mb..20mb", in: arena).totalMatchCount == 2, "size:1mb..20mb (5MB PDF + 12MB JPG)")
        check(engine.search(query: "dm:today", in: arena).totalMatchCount == 9, "dm:today")
        check(engine.search(query: "folder:", in: arena).totalMatchCount == 1, "folder: modifier")
        check(engine.search(query: "parent:/Users/demo/Media", in: arena).totalMatchCount == 2, "parent: modifier")
        check(engine.search(query: "regex:^IMG_\\d+\\.JPG$", in: arena).totalMatchCount == 1, "Inline regex:")

        var sortOpts = SearchOptions(sortField: .size, sortOrder: .descending)
        let sortedBySize = engine.search(query: "file:", in: arena, options: sortOpts)
        if let first = sortedBySize.matchingIndices.first, let topItem = arena.itemView(at: first) {
            check(topItem.name == "trailer.mp4", "Largest file should be trailer.mp4, got \(topItem.name)")
        }
        sortOpts.sortOrder = .ascending
        let sortedAsc = engine.search(query: "file:", in: arena, options: sortOpts)
        if let first = sortedAsc.matchingIndices.first, let minItem = arena.itemView(at: first) {
            check(minItem.name == "empty_note.txt", "Smallest file should be empty_note.txt, got \(minItem.name)")
        }

        print("[PASS] Everything query syntax & zero-allocation sorting verified")
    }

    // 4. Regression Stress Test for Crash C826FBCF (Concurrent Search/memcmp Sort vs. Incremental Buffer Reallocation)
    static func testConcurrentSearchDuringIncrementalUpdates() {
        let fm = FileManager.default
        let tempRoot = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("EverythingMacRaceTest_\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: tempRoot) }

        let hotDir = tempRoot.appendingPathComponent("hot_updates", isDirectory: true)
        try! fm.createDirectory(at: hotDir, withIntermediateDirectories: true)

        for i in 0..<600 {
            try! Data(repeating: 0x30, count: 16).write(
                to: hotDir.appendingPathComponent("InitialLongFileNameForBufferGrowth_\(i)_测试文件.swift")
            )
        }

        let cfg = IndexConfiguration(
            rootPaths: [tempRoot.path],
            excludedDirNames: [],
            excludedPaths: [],
            indexInsidePackages: false,
            showHiddenFilesByDefault: true
        )

        let indexer = FileIndexer()
        let lock = NSLock()
        var sharedArena = indexer.buildIndex(configuration: cfg)
        var writerDone = false

        let group = DispatchGroup()
        let searchQueue = DispatchQueue(label: "test.concurrent.readers", attributes: .concurrent)
        let sortFields: [SortField] = [.name, .path, .extensionName, .size]

        // Launch 4 concurrent search + sort + itemView threads hammering `memcmp` on `lowerNameBytes`
        var totalCompletedSearches = 0
        let countLock = NSLock()

        for workerId in 0..<4 {
            group.enter()
            searchQueue.async {
                let engine = QueryEngine()
                var localRuns = 0
                while true {
                    lock.lock()
                    let snapshot = sharedArena
                    let finished = writerDone
                    lock.unlock()

                    let field = sortFields[(workerId + localRuns) % sortFields.count]
                    let res = engine.search(
                        query: "",
                        in: snapshot,
                        options: SearchOptions(sortField: field, sortOrder: .ascending)
                    )
                    // Materialize first & last items to verify `nameBytes` and `directories` integrity
                    if let firstIdx = res.matchingIndices.first {
                        _ = snapshot.itemView(at: firstIdx)
                    }
                    if let lastIdx = res.matchingIndices.last {
                        _ = snapshot.itemView(at: lastIdx)
                    }
                    localRuns += 1
                    if finished { break }
                }
                countLock.lock()
                totalCompletedSearches += localRuns
                countLock.unlock()
                group.leave()
            }
        }

        // Simultaneously mutate filesystem and trigger repeated buffer growth + compactions on writer thread
        for round in 0..<40 {
            let newFile = hotDir.appendingPathComponent("DynamicFile_Round_\(round)_ExtraPaddingBytesForRealloc.swift")
            try? Data(repeating: 0x31, count: 32).write(to: newFile)

            lock.lock()
            let baseSnap = sharedArena
            lock.unlock()

            var updated = indexer.applyIncrementalUpdate(
                changedDirPaths: [hotDir.path],
                latestEventId: UInt64(1000 + round),
                to: baseSnap,
                configuration: cfg
            )
            if round % 5 == 0 {
                updated = FileIndexer.compactArena(updated)
            }

            lock.lock()
            sharedArena = updated
            lock.unlock()
        }

        lock.lock()
        writerDone = true
        let finalCount = sharedArena.activeCount
        lock.unlock()

        group.wait()

        check(finalCount >= 640, "Expected final activeCount >= 640 after 40 incremental rounds, got \(finalCount)")
        check(totalCompletedSearches >= 4, "Concurrent search workers completed \(totalCompletedSearches) sorted searches without crash")
        print("[PASS] Concurrent search/sort vs. incremental reallocation stress test passed (\(totalCompletedSearches) parallel searches)")
    }

    // 5. 100,000-file Synthetic Arena Benchmark
    static func testSynthetic100kBenchmark() {
        var arena = CompactFileArena()
        let itemCount = 100_000

        var dirIds = [Int32]()
        for d in 0..<250 {
            dirIds.append(arena.internDirectory("/Users/bench/Workspace/Module_\(d)/Sources"))
        }

        let exts = ["swift", "c", "h", "md", "json", "png", "pdf", "mp4", "zip", "py"]
        let now = Int64(Date().timeIntervalSince1970)

        for i in 0..<itemCount {
            let ext = exts[i % exts.count]
            let name = "ComponentFile_\(i).\(ext)"
            let utf8 = Array(name.utf8)
            utf8.withUnsafeBufferPointer { buf in
                _ = arena.appendEntry(
                    nameUTF8: buf,
                    parentDirIndex: dirIds[i % dirIds.count],
                    isDirectory: false,
                    isSymlink: false,
                    isHidden: false,
                    size: Int64((i % 5000) * 1024),
                    modTime: now - Int64(i % 86400)
                )
            }
        }

        let engine = QueryEngine()
        let r1 = engine.search(query: "componentfile_9999", in: arena)
        check(r1.totalMatchCount == 11, "100k substring match count expected 11 (9999 + 99990..99999), got \(r1.totalMatchCount)")

        let r2 = engine.search(query: "ext:swift size:>4mb", in: arena)
        check(r2.totalMatchCount > 0, "100k compound ext+size query should return matches")

        print(String(
            format: "[BENCHMARK] 100,000 items: substring search = %.2f ms (%d hits), ext+size search = %.2f ms (%d hits)",
            r1.elapsedMs, r1.totalMatchCount,
            r2.elapsedMs, r2.totalMatchCount
        ))
    }
}
