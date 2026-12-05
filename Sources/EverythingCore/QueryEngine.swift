import Foundation

/// Options controlling query evaluation and result sorting
public struct SearchOptions: Sendable, Equatable {
    public var matchCase: Bool
    public var matchWholeWord: Bool
    public var matchPath: Bool
    public var enableRegex: Bool
    public var categoryFilter: FileCategory
    public var includeHidden: Bool
    public var sortField: SortField
    public var sortOrder: SortOrder
    public var maxResults: Int?

    public init(
        matchCase: Bool = false,
        matchWholeWord: Bool = false,
        matchPath: Bool = false,
        enableRegex: Bool = false,
        categoryFilter: FileCategory = .all,
        includeHidden: Bool = true,
        sortField: SortField = .name,
        sortOrder: SortOrder = .ascending,
        maxResults: Int? = nil
    ) {
        self.matchCase = matchCase
        self.matchWholeWord = matchWholeWord
        self.matchPath = matchPath
        self.enableRegex = enableRegex
        self.categoryFilter = categoryFilter
        self.includeHidden = includeHidden
        self.sortField = sortField
        self.sortOrder = sortOrder
        self.maxResults = maxResults
    }
}

/// Result returned by `QueryEngine.search`
public struct SearchResult: Sendable {
    public let matchingIndices: [Int32]
    public let totalMatchCount: Int
    public let elapsedMs: Double

    public init(matchingIndices: [Int32], totalMatchCount: Int, elapsedMs: Double) {
        self.matchingIndices = matchingIndices
        self.totalMatchCount = totalMatchCount
        self.elapsedMs = elapsedMs
    }
}

/// Voidtools Everything-compatible search parser & multi-core byte-slice execution engine.
///
/// Supported syntax:
/// - Space = `AND`, `|` = `OR` (higher precedence than space, matching Everything), `!` = `NOT`
/// - `< ... >` grouping expressions, `"..."` exact phrase quotes
/// - Wildcards `*` and `?`
/// - Global or per-term `regex:<pattern>`
/// - `ext:swift;c;h` (semicolon or comma separated extensions)
/// - `size:>10mb`, `size:1mb..100mb`, `size:empty|tiny|small|medium|large|huge|gigantic`
/// - `dm:today|yesterday|thisweek|thismonth|thisyear|last7days|last30days|>2026-01-01|2026-01-01..2026-12-31|<24h`
/// - `folder:` / `dir:`, `file:`, `parent:<path>`, `path:<term>`, `case:<term>`, `ww:<term>`, `len:>30`
/// - Category macros: `audio:`, `video:`, `pic:`, `doc:`, `code:`, `zip:`, `exe:` / `app:`
public final class QueryEngine {
    public init() {}

    // MARK: - Compiled AST

    public indirect enum CompiledNode: @unchecked Sendable {
        case matchAll
        case and([CompiledNode])
        case or([CompiledNode])
        case not(CompiledNode)
        case substring(needle: [UInt8], caseSensitive: Bool, wholeWord: Bool, matchPath: Bool)
        case wildcard(pattern: [UInt8], caseSensitive: Bool, matchPath: Bool)
        case regex(NSRegularExpression, matchPath: Bool)
        case extensions([[UInt8]])
        case sizeRange(min: Int64?, max: Int64?, notEqual: Int64?)
        case dateRange(min: Int64?, max: Int64?)
        case nameLengthRange(min: Int?, max: Int?)
        case folderOnly
        case fileOnly
        case category(FileCategory)
        case parentDirectory(normalizedLowerPath: [UInt8], exactCasePath: String, caseSensitive: Bool)
    }

    // MARK: - Public Search API

    public func search(
        query: String,
        in arena: CompactFileArena,
        options: SearchOptions = SearchOptions(),
        cancellation: FileIndexer.CancellationToken? = nil
    ) -> SearchResult {
        let startTime = CFAbsoluteTimeGetCurrent()
        let recordCount = arena.records.count
        if recordCount == 0 {
            return SearchResult(matchingIndices: [], totalMatchCount: 0, elapsedMs: 0)
        }

        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let ast: CompiledNode
        if trimmed.isEmpty {
            ast = .matchAll
        } else if options.enableRegex {
            var regOpts: NSRegularExpression.Options = []
            if !options.matchCase {
                regOpts.insert(.caseInsensitive)
            }
            if let rx = try? NSRegularExpression(pattern: trimmed, options: regOpts) {
                ast = .regex(rx, matchPath: options.matchPath)
            } else {
                // Invalid regex while user is mid-typing -> 0 results without crashing
                return SearchResult(
                    matchingIndices: [],
                    totalMatchCount: 0,
                    elapsedMs: (CFAbsoluteTimeGetCurrent() - startTime) * 1000.0
                )
            }
        } else {
            ast = Self.parseQuery(trimmed, defaultOptions: options)
        }

        let filterCategory = options.categoryFilter
        let includeHidden = options.includeHidden

        // Partition records across CPU cores for lock-free parallel scan
        let coreCount = max(1, min(12, ProcessInfo.processInfo.activeProcessorCount))
        let chunkCount = recordCount < 4096 ? 1 : coreCount
        let chunkSize = (recordCount + chunkCount - 1) / chunkCount

        var chunkBuckets = Array(repeating: [Int32](), count: chunkCount)

        arena.records.withUnsafeBufferPointer { recBuf in
            arena.nameBytes.withUnsafeBufferPointer { origNames in
                arena.lowerNameBytes.withUnsafeBufferPointer { lowerNames in
                    arena.directories.withUnsafeBufferPointer { dirsBuf in
                        chunkBuckets.withUnsafeMutableBufferPointer { bucketsPtr in
                            guard let bucketsBase = bucketsPtr.baseAddress else { return }
                            let evalParallel = { (chunkIdx: Int) in
                                if cancellation?.isCancelled == true { return }
                                let startIdx = chunkIdx * chunkSize
                                let endIdx = min(recordCount, startIdx + chunkSize)
                                if startIdx >= endIdx { return }

                                var localMatches = [Int32]()
                                localMatches.reserveCapacity(min(2048, (endIdx - startIdx) / 4 + 16))

                                guard let recBase = recBuf.baseAddress,
                                      let origBase = origNames.baseAddress,
                                      let lowerBase = lowerNames.baseAddress else { return }
                                let dirsBase = dirsBuf.baseAddress

                                for i in startIdx..<endIdx {
                                    if (i & 4095) == 0 && cancellation?.isCancelled == true {
                                        return
                                    }
                                    let rec = recBase[i]
                                    if rec.isDeleted { continue }
                                    if !includeHidden && rec.isHidden { continue }
                                    if filterCategory != .all && rec.category != filterCategory.rawValue {
                                        continue
                                    }

                                    if Self.evaluate(
                                        node: ast,
                                        record: rec,
                                        origNames: origBase,
                                        origCount: origNames.count,
                                        lowerNames: lowerBase,
                                        dirsBase: dirsBase,
                                        dirsCount: dirsBuf.count
                                    ) {
                                        localMatches.append(Int32(i))
                                    }
                                }
                                bucketsBase[chunkIdx] = localMatches
                            }

                            if chunkCount == 1 {
                                evalParallel(0)
                            } else {
                                DispatchQueue.concurrentPerform(iterations: chunkCount, execute: evalParallel)
                            }
                        }
                    }
                }
            }
        }

        if cancellation?.isCancelled == true {
            return SearchResult(matchingIndices: [], totalMatchCount: 0, elapsedMs: 0)
        }

        var totalMatches = 0
        for b in chunkBuckets { totalMatches += b.count }

        var merged = [Int32]()
        merged.reserveCapacity(totalMatches)
        for b in chunkBuckets where !b.isEmpty {
            merged.append(contentsOf: b)
        }

        // Sort matching indices directly using packed byte slices & integer fields (zero String allocations!)
        Self.sortIndices(
            &merged,
            in: arena,
            field: options.sortField,
            order: options.sortOrder,
            cancellation: cancellation
        )

        if cancellation?.isCancelled == true {
            return SearchResult(matchingIndices: [], totalMatchCount: 0, elapsedMs: 0)
        }

        let finalIndices: [Int32]
        if let limit = options.maxResults, limit >= 0, merged.count > limit {
            finalIndices = Array(merged.prefix(limit))
        } else {
            finalIndices = merged
        }

        let elapsedMs = (CFAbsoluteTimeGetCurrent() - startTime) * 1000.0
        return SearchResult(
            matchingIndices: finalIndices,
            totalMatchCount: totalMatches,
            elapsedMs: elapsedMs
        )
    }

    // MARK: - Zero-Allocation Sorting

    private static func sortIndices(
        _ indices: inout [Int32],
        in arena: CompactFileArena,
        field: SortField,
        order: SortOrder,
        cancellation: FileIndexer.CancellationToken?
    ) {
        guard indices.count > 1 else { return }
        let asc = (order == .ascending)

        arena.records.withUnsafeBufferPointer { recBuf in
            arena.lowerNameBytes.withUnsafeBufferPointer { lowerNames in
                arena.directories.withUnsafeBufferPointer { dirsBuf in
                    guard let recs = recBuf.baseAddress,
                          let names = lowerNames.baseAddress else { return }
                    let dirs = dirsBuf.baseAddress
                    let dirsCount = dirsBuf.count

                    @inline(__always)
                    func cmpName(_ a: FileRecord, _ b: FileRecord) -> Int {
                        compareByteSlices(
                            names.advanced(by: Int(a.nameOffset)), Int(a.nameLength),
                            names.advanced(by: Int(b.nameOffset)), Int(b.nameLength)
                        )
                    }

                    indices.sort { idxA, idxB in
                        let a = recs[Int(idxA)]
                        let b = recs[Int(idxB)]
                        let diff: Int

                        switch field {
                        case .name:
                            diff = cmpName(a, b)
                        case .size:
                            // Folders group cleanly when sorting by size
                            if a.isDirectory != b.isDirectory {
                                return asc ? a.isDirectory : !a.isDirectory
                            }
                            if a.size != b.size {
                                diff = (a.size < b.size) ? -1 : 1
                            } else {
                                diff = cmpName(a, b)
                            }
                        case .dateModified:
                            if a.modTime != b.modTime {
                                diff = (a.modTime < b.modTime) ? -1 : 1
                            } else {
                                diff = cmpName(a, b)
                            }
                        case .path:
                            if a.parentIndex == b.parentIndex {
                                diff = cmpName(a, b)
                            } else if let dBase = dirs,
                                      a.parentIndex >= 0, Int(a.parentIndex) < dirsCount,
                                      b.parentIndex >= 0, Int(b.parentIndex) < dirsCount {
                                let da = dBase[Int(a.parentIndex)].lowerPathBytes
                                let db = dBase[Int(b.parentIndex)].lowerPathBytes
                                let pDiff = da.withUnsafeBufferPointer { bufA in
                                    db.withUnsafeBufferPointer { bufB in
                                        compareByteSlices(
                                            bufA.baseAddress!, bufA.count,
                                            bufB.baseAddress!, bufB.count
                                        )
                                    }
                                }
                                diff = (pDiff != 0) ? pDiff : cmpName(a, b)
                            } else {
                                diff = Int(a.parentIndex - b.parentIndex)
                            }
                        case .extensionName:
                            let hasExtA = a.extOffset != 0xFFFF && a.extOffset < a.nameLength
                            let hasExtB = b.extOffset != 0xFFFF && b.extOffset < b.nameLength
                            if hasExtA && hasExtB {
                                let offA = Int(a.nameOffset) + Int(a.extOffset)
                                let lenA = Int(a.nameLength) - Int(a.extOffset)
                                let offB = Int(b.nameOffset) + Int(b.extOffset)
                                let lenB = Int(b.nameLength) - Int(b.extOffset)
                                let eDiff = compareByteSlices(
                                    names.advanced(by: offA), lenA,
                                    names.advanced(by: offB), lenB
                                )
                                diff = (eDiff != 0) ? eDiff : cmpName(a, b)
                            } else if hasExtA != hasExtB {
                                diff = hasExtA ? 1 : -1
                            } else {
                                diff = cmpName(a, b)
                            }
                        }

                        if diff == 0 {
                            return idxA < idxB
                        }
                        return asc ? (diff < 0) : (diff > 0)
                    }
                }
            }
        }
    }

    @inline(__always)
    private static func compareByteSlices(
        _ ptrA: UnsafePointer<UInt8>, _ lenA: Int,
        _ ptrB: UnsafePointer<UInt8>, _ lenB: Int
    ) -> Int {
        let minLen = min(lenA, lenB)
        if minLen > 0 {
            let c = memcmp(ptrA, ptrB, minLen)
            if c != 0 { return Int(c) }
        }
        return lenA - lenB
    }

    // MARK: - AST Evaluator (Hot Loop)

    private static func evaluate(
        node: CompiledNode,
        record: FileRecord,
        origNames: UnsafePointer<UInt8>,
        origCount: Int,
        lowerNames: UnsafePointer<UInt8>,
        dirsBase: UnsafePointer<DirectoryNode>?,
        dirsCount: Int
    ) -> Bool {
        switch node {
        case .matchAll:
            return true

        case .and(let children):
            for child in children {
                if !evaluate(
                    node: child, record: record,
                    origNames: origNames, origCount: origCount,
                    lowerNames: lowerNames, dirsBase: dirsBase, dirsCount: dirsCount
                ) {
                    return false
                }
            }
            return true

        case .or(let children):
            for child in children {
                if evaluate(
                    node: child, record: record,
                    origNames: origNames, origCount: origCount,
                    lowerNames: lowerNames, dirsBase: dirsBase, dirsCount: dirsCount
                ) {
                    return true
                }
            }
            return false

        case .not(let inner):
            return !evaluate(
                node: inner, record: record,
                origNames: origNames, origCount: origCount,
                lowerNames: lowerNames, dirsBase: dirsBase, dirsCount: dirsCount
            )

        case .folderOnly:
            return record.isDirectory

        case .fileOnly:
            return !record.isDirectory

        case .category(let cat):
            if cat == .all { return true }
            return record.category == cat.rawValue

        case .extensions(let extList):
            guard record.extOffset != 0xFFFF, record.extOffset < record.nameLength else {
                return false
            }
            let start = Int(record.nameOffset) + Int(record.extOffset)
            let len = Int(record.nameLength) - Int(record.extOffset)
            guard start >= 0, start + len <= origCount else { return false }
            let extPtr = lowerNames.advanced(by: start)
            for candidate in extList where candidate.count == len {
                let matched = candidate.withUnsafeBufferPointer { cBuf in
                    memcmp(extPtr, cBuf.baseAddress!, len) == 0
                }
                if matched { return true }
            }
            return false

        case .sizeRange(let minVal, let maxVal, let notEq):
            if record.isDirectory { return false }
            if let ne = notEq, record.size == ne { return false }
            if let mn = minVal, record.size < mn { return false }
            if let mx = maxVal, record.size > mx { return false }
            return true

        case .dateRange(let minEpoch, let maxEpoch):
            if let mn = minEpoch, record.modTime < mn { return false }
            if let mx = maxEpoch, record.modTime > mx { return false }
            return true

        case .nameLengthRange(let minLen, let maxLen):
            let namePtr = UnsafeBufferPointer(
                start: origNames.advanced(by: Int(record.nameOffset)),
                count: Int(record.nameLength)
            )
            // Count UTF-8 codepoints (non-continuation bytes: (b & 0xC0) != 0x80)
            var charCount = 0
            for b in namePtr where (b & 0xC0) != 0x80 {
                charCount += 1
            }
            if let mn = minLen, charCount < mn { return false }
            if let mx = maxLen, charCount > mx { return false }
            return true

        case .parentDirectory(let lowerTarget, let exactTarget, let caseSensitive):
            guard let dBase = dirsBase,
                  record.parentIndex >= 0,
                  Int(record.parentIndex) < dirsCount else { return false }
            let dirNode = dBase[Int(record.parentIndex)]
            if caseSensitive {
                return dirNode.fullPath == exactTarget
            } else {
                return dirNode.lowerPathBytes == lowerTarget
            }

        case .substring(let needle, let caseSensitive, let wholeWord, let matchPath):
            if needle.isEmpty { return true }
            let nameBase = (caseSensitive ? origNames : lowerNames).advanced(by: Int(record.nameOffset))
            let nameLen = Int(record.nameLength)

            if !matchPath {
                return needle.withUnsafeBufferPointer { nBuf in
                    containsBytes(
                        haystack: nameBase,
                        haystackLen: nameLen,
                        needle: nBuf.baseAddress!,
                        needleLen: nBuf.count,
                        wholeWord: wholeWord
                    )
                }
            } else {
                // Fast check in filename first (if no '/' in needle)
                let hasSlash = needle.contains(0x2F)
                if !hasSlash {
                    let inName = needle.withUnsafeBufferPointer { nBuf in
                        containsBytes(
                            haystack: nameBase,
                            haystackLen: nameLen,
                            needle: nBuf.baseAddress!,
                            needleLen: nBuf.count,
                            wholeWord: wholeWord
                        )
                    }
                    if inName { return true }
                }
                // Check full path (directory + "/" + filename)
                guard let dBase = dirsBase,
                      record.parentIndex >= 0,
                      Int(record.parentIndex) < dirsCount else { return false }
                let dirNode = dBase[Int(record.parentIndex)]
                var fullBytes = [UInt8]()
                if caseSensitive {
                    let dirUTF8 = Array(dirNode.fullPath.utf8)
                    fullBytes.reserveCapacity(dirUTF8.count + 1 + nameLen)
                    fullBytes.append(contentsOf: dirUTF8)
                } else {
                    fullBytes.reserveCapacity(dirNode.lowerPathBytes.count + 1 + nameLen)
                    fullBytes.append(contentsOf: dirNode.lowerPathBytes)
                }
                if fullBytes.count > 1 || fullBytes.first != 0x2F {
                    fullBytes.append(0x2F)
                }
                fullBytes.append(contentsOf: UnsafeBufferPointer(start: nameBase, count: nameLen))
                return fullBytes.withUnsafeBufferPointer { hBuf in
                    needle.withUnsafeBufferPointer { nBuf in
                        containsBytes(
                            haystack: hBuf.baseAddress!,
                            haystackLen: hBuf.count,
                            needle: nBuf.baseAddress!,
                            needleLen: nBuf.count,
                            wholeWord: wholeWord
                        )
                    }
                }
            }

        case .wildcard(let pattern, let caseSensitive, let matchPath):
            let nameBase = (caseSensitive ? origNames : lowerNames).advanced(by: Int(record.nameOffset))
            let nameLen = Int(record.nameLength)
            if !matchPath {
                return pattern.withUnsafeBufferPointer { pBuf in
                    globMatchUTF8(
                        text: nameBase,
                        textLen: nameLen,
                        pattern: pBuf.baseAddress!,
                        patternLen: pBuf.count
                    )
                }
            } else {
                guard let dBase = dirsBase,
                      record.parentIndex >= 0,
                      Int(record.parentIndex) < dirsCount else { return false }
                let dirNode = dBase[Int(record.parentIndex)]
                var fullBytes = caseSensitive ? Array(dirNode.fullPath.utf8) : dirNode.lowerPathBytes
                if fullBytes.count > 1 || fullBytes.first != 0x2F {
                    fullBytes.append(0x2F)
                }
                fullBytes.append(contentsOf: UnsafeBufferPointer(start: nameBase, count: nameLen))
                return fullBytes.withUnsafeBufferPointer { tBuf in
                    pattern.withUnsafeBufferPointer { pBuf in
                        globMatchUTF8(
                            text: tBuf.baseAddress!,
                            textLen: tBuf.count,
                            pattern: pBuf.baseAddress!,
                            patternLen: pBuf.count
                        )
                    }
                }
            }

        case .regex(let rx, let matchPath):
            let nameSlice = UnsafeBufferPointer(
                start: origNames.advanced(by: Int(record.nameOffset)),
                count: Int(record.nameLength)
            )
            let nameStr = String(decoding: nameSlice, as: UTF8.self)
            let target: String
            if matchPath, let dBase = dirsBase, record.parentIndex >= 0, Int(record.parentIndex) < dirsCount {
                let dPath = dBase[Int(record.parentIndex)].fullPath
                target = (dPath == "/") ? "/\(nameStr)" : "\(dPath)/\(nameStr)"
            } else {
                target = nameStr
            }
            let range = NSRange(target.startIndex..<target.endIndex, in: target)
            return rx.firstMatch(in: target, options: [], range: range) != nil
        }
    }

    // MARK: - Fast Byte Substring & UTF-8 Glob Matchers

    @inline(__always)
    private static func isWordByte(_ b: UInt8) -> Bool {
        // ASCII alphanumeric or '_' or non-ASCII UTF-8 byte
        return (b >= 0x30 && b <= 0x39) ||
               (b >= 0x41 && b <= 0x5A) ||
               (b >= 0x61 && b <= 0x7A) ||
               b == 0x5F ||
               b >= 0x80
    }

    @inline(__always)
    private static func containsBytes(
        haystack: UnsafePointer<UInt8>,
        haystackLen: Int,
        needle: UnsafePointer<UInt8>,
        needleLen: Int,
        wholeWord: Bool
    ) -> Bool {
        if needleLen == 0 { return true }
        if needleLen > haystackLen { return false }

        let first = needle[0]
        let maxStart = haystackLen - needleLen
        var offset = 0

        while offset <= maxStart {
            guard let foundRaw = memchr(haystack.advanced(by: offset), Int32(first), maxStart - offset + 1) else {
                return false
            }
            let pos = haystack.distance(to: foundRaw.assumingMemoryBound(to: UInt8.self))
            if needleLen == 1 || memcmp(haystack.advanced(by: pos + 1), needle.advanced(by: 1), needleLen - 1) == 0 {
                if !wholeWord {
                    return true
                }
                let leftOK = (pos == 0) || !isWordByte(haystack[pos - 1])
                let endPos = pos + needleLen
                let rightOK = (endPos == haystackLen) || !isWordByte(haystack[endPos])
                if leftOK && rightOK {
                    return true
                }
            }
            offset = pos + 1
        }
        return false
    }

    /// Non-recursive linear-time glob matcher (`*` matches 0+ bytes, `?` matches 1 UTF-8 codepoint).
    private static func globMatchUTF8(
        text: UnsafePointer<UInt8>,
        textLen: Int,
        pattern: UnsafePointer<UInt8>,
        patternLen: Int
    ) -> Bool {
        var ti = 0
        var pi = 0
        var starPi = -1
        var starTi = 0

        @inline(__always)
        func advanceOneUTF8Char(_ idx: Int) -> Int {
            var next = idx + 1
            while next < textLen && (text[next] & 0xC0) == 0x80 {
                next += 1
            }
            return next
        }

        while ti < textLen {
            if pi < patternLen && pattern[pi] == 0x2A { // '*'
                starPi = pi
                starTi = ti
                pi += 1
            } else if pi < patternLen && pattern[pi] == 0x3F { // '?'
                ti = advanceOneUTF8Char(ti)
                pi += 1
            } else if pi < patternLen && pattern[pi] == text[ti] {
                ti += 1
                pi += 1
            } else if starPi != -1 {
                pi = starPi + 1
                starTi = advanceOneUTF8Char(starTi)
                ti = starTi
            } else {
                return false
            }
        }

        while pi < patternLen && pattern[pi] == 0x2A {
            pi += 1
        }
        return pi == patternLen
    }

    // MARK: - Everything Query Tokenizer & Recursive-Descent Parser

    private enum QueryToken {
        case lAngle      // <
        case rAngle      // >
        case pipe        // |
        case bang        // !
        case term(String, quoted: Bool)
    }

    public static func parseQuery(_ input: String, defaultOptions: SearchOptions) -> CompiledNode {
        let tokens = tokenize(input)
        if tokens.isEmpty { return .matchAll }
        var pos = 0
        return parseAndExpr(tokens, pos: &pos, options: defaultOptions)
    }

    private static func tokenize(_ input: String) -> [QueryToken] {
        var tokens = [QueryToken]()
        let chars = Array(input)
        let n = chars.count
        var i = 0

        while i < n {
            let c = chars[i]
            if c.isWhitespace {
                i += 1
                continue
            }
            if c == "|" {
                tokens.append(.pipe)
                i += 1
                continue
            }
            if c == "<" {
                // Distinguish grouping `<expr>` from comparison like `<10mb` (only happens after `:` inside a term, so standalone `<` at token start: check if followed by digit? No, standalone `<` in Everything is grouping!)
                tokens.append(.lAngle)
                i += 1
                continue
            }
            if c == ">" {
                tokens.append(.rAngle)
                i += 1
                continue
            }
            if c == "!" && i + 1 < n && !chars[i + 1].isWhitespace && chars[i + 1] != "|" {
                tokens.append(.bang)
                i += 1
                continue
            }
            if c == "\"" {
                i += 1
                var buf = String()
                while i < n && chars[i] != "\"" {
                    buf.append(chars[i])
                    i += 1
                }
                if i < n && chars[i] == "\"" { i += 1 }
                if !buf.isEmpty {
                    tokens.append(.term(buf, quoted: true))
                }
                continue
            }

            // Read unquoted term (allowing quoted segment inside modifier like parent:"/Users/My Files")
            var buf = String()
            var sawQuotes = false
            while i < n {
                let ch = chars[i]
                if ch.isWhitespace || ch == "|" {
                    break
                }
                // Break on `>` or `<` ONLY if `buf` doesn't end with `:` or `=` (so `size:>10mb`, `dm:<7d`, `size:>=5kb` stay a single term!)
                if ch == ">" || ch == "<" {
                    let prev = buf.last
                    if prev != ":" && prev != "=" && prev != "!" {
                        break
                    }
                }
                if ch == "\"" {
                    sawQuotes = true
                    i += 1
                    while i < n && chars[i] != "\"" {
                        buf.append(chars[i])
                        i += 1
                    }
                    if i < n && chars[i] == "\"" { i += 1 }
                    continue
                }
                buf.append(ch)
                i += 1
            }

            if !buf.isEmpty {
                tokens.append(.term(buf, quoted: sawQuotes))
            }
        }
        return tokens
    }

    // Precedence matching Voidtools Everything:
    //   Space (AND) has lower precedence than `|` (OR), and `!` (NOT) has highest unary precedence!
    //   `foo bar | baz` => `AND(foo, OR(bar, baz))`
    //   `<foo bar> | baz` => `OR(AND(foo, bar), baz)`
    private static func parseAndExpr(_ tokens: [QueryToken], pos: inout Int, options: SearchOptions) -> CompiledNode {
        var children = [CompiledNode]()
        while pos < tokens.count {
            if case .rAngle = tokens[pos] {
                break
            }
            if case .pipe = tokens[pos] {
                pos += 1
                continue
            }
            let orNode = parseOrExpr(tokens, pos: &pos, options: options)
            children.append(orNode)
        }
        if children.isEmpty { return .matchAll }
        if children.count == 1 { return children[0] }
        return .and(children)
    }

    private static func parseOrExpr(_ tokens: [QueryToken], pos: inout Int, options: SearchOptions) -> CompiledNode {
        var branches = [CompiledNode]()
        branches.append(parseUnary(tokens, pos: &pos, options: options))

        while pos < tokens.count {
            if case .pipe = tokens[pos] {
                pos += 1
                if pos < tokens.count {
                    branches.append(parseUnary(tokens, pos: &pos, options: options))
                }
            } else {
                break
            }
        }
        if branches.count == 1 { return branches[0] }
        return .or(branches)
    }

    private static func parseUnary(_ tokens: [QueryToken], pos: inout Int, options: SearchOptions) -> CompiledNode {
        guard pos < tokens.count else { return .matchAll }
        if case .bang = tokens[pos] {
            pos += 1
            let inner = parseUnary(tokens, pos: &pos, options: options)
            return .not(inner)
        }
        if case .lAngle = tokens[pos] {
            pos += 1
            let group = parseAndExpr(tokens, pos: &pos, options: options)
            if pos < tokens.count, case .rAngle = tokens[pos] {
                pos += 1
            }
            return group
        }
        if case .term(let raw, let quoted) = tokens[pos] {
            pos += 1
            return compileTerm(raw, quoted: quoted, options: options)
        }
        pos += 1
        return .matchAll
    }

    // MARK: - Term & Function Compiler

    private static func compileTerm(_ raw: String, quoted: Bool, options: SearchOptions) -> CompiledNode {
        if !quoted, let colonIdx = raw.firstIndex(of: ":") {
            let prefix = raw[..<colonIdx].lowercased()
            let arg = String(raw[raw.index(after: colonIdx)...])
            if let special = compileModifier(prefix: prefix, arg: arg, options: options) {
                return special
            }
        }
        return compilePlainPattern(
            raw,
            quoted: quoted,
            caseSensitive: options.matchCase,
            wholeWord: options.matchWholeWord,
            matchPath: options.matchPath || raw.contains("/")
        )
    }

    private static func compilePlainPattern(
        _ text: String,
        quoted: Bool,
        caseSensitive: Bool,
        wholeWord: Bool,
        matchPath: Bool
    ) -> CompiledNode {
        if text.isEmpty { return .matchAll }
        let prepared = caseSensitive ? Array(text.utf8) : asciiLowerUTF8(text)

        if !quoted && (text.contains("*") || text.contains("?")) {
            // If user wrote `*.swift`, match whole filename; if matchPath with slash e.g. `src/*.swift` without leading *, prepend `*` so relative path patterns work intuitively
            var pat = prepared
            if matchPath && !text.hasPrefix("/") && !text.hasPrefix("*") {
                pat.insert(contentsOf: [0x2A, 0x2F], at: 0) // "*/"
            }
            return .wildcard(pattern: pat, caseSensitive: caseSensitive, matchPath: matchPath)
        }

        return .substring(
            needle: prepared,
            caseSensitive: caseSensitive,
            wholeWord: wholeWord,
            matchPath: matchPath
        )
    }

    private static func compileModifier(prefix: String, arg: String, options: SearchOptions) -> CompiledNode? {
        switch prefix {
        case "ext":
            let parts = arg
                .split { $0 == ";" || $0 == "," }
                .map { sub -> [UInt8] in
                    var s = String(sub).trimmingCharacters(in: .whitespaces)
                    while s.hasPrefix(".") { s.removeFirst() }
                    return asciiLowerUTF8(s)
                }
                .filter { !$0.isEmpty }
            if parts.isEmpty { return .matchAll }
            return .extensions(Array(Set(parts)))

        case "folder", "dir", "folders":
            if arg.isEmpty { return .folderOnly }
            return .and([
                .folderOnly,
                compilePlainPattern(
                    arg, quoted: false,
                    caseSensitive: options.matchCase,
                    wholeWord: options.matchWholeWord,
                    matchPath: options.matchPath || arg.contains("/")
                )
            ])

        case "file", "files":
            if arg.isEmpty { return .fileOnly }
            return .and([
                .fileOnly,
                compilePlainPattern(
                    arg, quoted: false,
                    caseSensitive: options.matchCase,
                    wholeWord: options.matchWholeWord,
                    matchPath: options.matchPath || arg.contains("/")
                )
            ])

        case "audio":
            return arg.isEmpty ? .category(.audio) : .and([.category(.audio), compilePlainPattern(arg, quoted: false, caseSensitive: options.matchCase, wholeWord: options.matchWholeWord, matchPath: options.matchPath)])
        case "video":
            return arg.isEmpty ? .category(.video) : .and([.category(.video), compilePlainPattern(arg, quoted: false, caseSensitive: options.matchCase, wholeWord: options.matchWholeWord, matchPath: options.matchPath)])
        case "pic", "picture", "img", "image":
            return arg.isEmpty ? .category(.picture) : .and([.category(.picture), compilePlainPattern(arg, quoted: false, caseSensitive: options.matchCase, wholeWord: options.matchWholeWord, matchPath: options.matchPath)])
        case "doc", "document":
            return arg.isEmpty ? .category(.document) : .and([.category(.document), compilePlainPattern(arg, quoted: false, caseSensitive: options.matchCase, wholeWord: options.matchWholeWord, matchPath: options.matchPath)])
        case "code", "src":
            return arg.isEmpty ? .category(.code) : .and([.category(.code), compilePlainPattern(arg, quoted: false, caseSensitive: options.matchCase, wholeWord: options.matchWholeWord, matchPath: options.matchPath)])
        case "zip", "compressed", "archive":
            return arg.isEmpty ? .category(.compressed) : .and([.category(.compressed), compilePlainPattern(arg, quoted: false, caseSensitive: options.matchCase, wholeWord: options.matchWholeWord, matchPath: options.matchPath)])
        case "exe", "app", "executable":
            return arg.isEmpty ? .category(.executable) : .and([.category(.executable), compilePlainPattern(arg, quoted: false, caseSensitive: options.matchCase, wholeWord: options.matchWholeWord, matchPath: options.matchPath)])

        case "parent", "infolder":
            if arg.isEmpty { return .matchAll }
            let expanded = (arg as NSString).expandingTildeInPath
            let norm = CompactFileArena.normalizePath(expanded)
            return .parentDirectory(
                normalizedLowerPath: asciiLowerUTF8(norm),
                exactCasePath: norm,
                caseSensitive: options.matchCase
            )

        case "path":
            if arg.isEmpty { return .matchAll }
            return compilePlainPattern(
                arg, quoted: false,
                caseSensitive: options.matchCase,
                wholeWord: options.matchWholeWord,
                matchPath: true
            )

        case "case":
            if arg.isEmpty { return .matchAll }
            return compilePlainPattern(
                arg, quoted: false,
                caseSensitive: true,
                wholeWord: options.matchWholeWord,
                matchPath: options.matchPath || arg.contains("/")
            )

        case "ww", "wholeword":
            if arg.isEmpty { return .matchAll }
            return compilePlainPattern(
                arg, quoted: false,
                caseSensitive: options.matchCase,
                wholeWord: true,
                matchPath: options.matchPath || arg.contains("/")
            )

        case "regex":
            if arg.isEmpty { return .matchAll }
            var regOpts: NSRegularExpression.Options = []
            if !options.matchCase { regOpts.insert(.caseInsensitive) }
            if let rx = try? NSRegularExpression(pattern: arg, options: regOpts) {
                return .regex(rx, matchPath: options.matchPath)
            }
            // Invalid regex matches nothing
            return .not(.matchAll)

        case "size":
            return parseSizeExpression(arg)

        case "empty":
            return .sizeRange(min: 0, max: 0, notEqual: nil)

        case "dm", "datemodified", "modified":
            return parseDateExpression(arg)

        case "len", "length":
            return parseLengthExpression(arg)

        default:
            return nil
        }
    }

    // MARK: - Size, Date & Length Expression Parsers

    private static func parseSizeExpression(_ expr: String) -> CompiledNode {
        let lower = expr.trimmingCharacters(in: .whitespaces).lowercased()
        if lower.isEmpty { return .matchAll }

        // Named Everything constants
        switch lower {
        case "empty":    return .sizeRange(min: 0, max: 0, notEqual: nil)
        case "tiny":     return .sizeRange(min: 1, max: 10 * 1024, notEqual: nil)
        case "small":    return .sizeRange(min: 10 * 1024 + 1, max: 100 * 1024, notEqual: nil)
        case "medium":   return .sizeRange(min: 100 * 1024 + 1, max: 1024 * 1024, notEqual: nil)
        case "large":    return .sizeRange(min: 1024 * 1024 + 1, max: 16 * 1024 * 1024, notEqual: nil)
        case "huge":     return .sizeRange(min: 16 * 1024 * 1024 + 1, max: 128 * 1024 * 1024, notEqual: nil)
        case "gigantic": return .sizeRange(min: 128 * 1024 * 1024 + 1, max: nil, notEqual: nil)
        default: break
        }

        // Range syntax: `10kb..5mb` or `10kb-5mb`
        if let rangeIdx = lower.range(of: "..") {
            let left = String(lower[..<rangeIdx.lowerBound])
            let right = String(lower[rangeIdx.upperBound...])
            let minB = left.isEmpty ? nil : parseByteValue(left)
            let maxB = right.isEmpty ? nil : parseByteValue(right)
            return .sizeRange(min: minB, max: maxB, notEqual: nil)
        }

        if lower.hasPrefix(">=") {
            if let v = parseByteValue(String(lower.dropFirst(2))) {
                return .sizeRange(min: v, max: nil, notEqual: nil)
            }
        } else if lower.hasPrefix("<=") {
            if let v = parseByteValue(String(lower.dropFirst(2))) {
                return .sizeRange(min: nil, max: v, notEqual: nil)
            }
        } else if lower.hasPrefix("!=") {
            if let v = parseByteValue(String(lower.dropFirst(2))) {
                return .sizeRange(min: nil, max: nil, notEqual: v)
            }
        } else if lower.hasPrefix(">") {
            if let v = parseByteValue(String(lower.dropFirst(1))) {
                return .sizeRange(min: v + 1, max: nil, notEqual: nil)
            }
        } else if lower.hasPrefix("<") {
            if let v = parseByteValue(String(lower.dropFirst(1))) {
                return .sizeRange(min: 0, max: max(0, v - 1), notEqual: nil)
            }
        } else if lower.hasPrefix("=") {
            if let v = parseByteValue(String(lower.dropFirst(1))) {
                return .sizeRange(min: v, max: v, notEqual: nil)
            }
        } else if let v = parseByteValue(lower) {
            return .sizeRange(min: v, max: v, notEqual: nil)
        }
        return .matchAll
    }

    private static func parseByteValue(_ s: String) -> Int64? {
        let trimmed = s.trimmingCharacters(in: .whitespaces)
        if trimmed.isEmpty { return nil }
        var numPart = ""
        var unitPart = ""
        for ch in trimmed {
            if ch.isNumber || ch == "." {
                if unitPart.isEmpty {
                    numPart.append(ch)
                } else {
                    return nil
                }
            } else if !ch.isWhitespace {
                unitPart.append(ch)
            }
        }
        guard let val = Double(numPart), val >= 0 else { return nil }
        let mult: Double
        switch unitPart {
        case "", "b", "byte", "bytes": mult = 1
        case "k", "kb", "kib":         mult = 1024
        case "m", "mb", "mib":         mult = 1024 * 1024
        case "g", "gb", "gib":         mult = 1024 * 1024 * 1024
        case "t", "tb", "tib":         mult = 1024 * 1024 * 1024 * 1024
        default: return nil
        }
        return Int64(val * mult)
    }

    private static func parseDateExpression(_ expr: String) -> CompiledNode {
        let lower = expr.trimmingCharacters(in: .whitespaces).lowercased()
        if lower.isEmpty { return .matchAll }

        let cal = Calendar.current
        let now = Date()
        let nowSec = Int64(now.timeIntervalSince1970)
        let startOfToday = Int64(cal.startOfDay(for: now).timeIntervalSince1970)

        switch lower {
        case "today":
            return .dateRange(min: startOfToday, max: nil)
        case "yesterday":
            return .dateRange(min: startOfToday - 86400, max: startOfToday - 1)
        case "thisweek":
            let comps = cal.dateComponents([.yearForWeekOfYear, .weekOfYear], from: now)
            let start = Int64((cal.date(from: comps) ?? now).timeIntervalSince1970)
            return .dateRange(min: start, max: nil)
        case "thismonth":
            let comps = cal.dateComponents([.year, .month], from: now)
            let start = Int64((cal.date(from: comps) ?? now).timeIntervalSince1970)
            return .dateRange(min: start, max: nil)
        case "thisyear":
            let comps = cal.dateComponents([.year], from: now)
            let start = Int64((cal.date(from: comps) ?? now).timeIntervalSince1970)
            return .dateRange(min: start, max: nil)
        case "pastweek", "lastweek", "last7days", "7d":
            return .dateRange(min: nowSec - 7 * 86400, max: nil)
        case "pastmonth", "lastmonth", "last30days", "30d":
            return .dateRange(min: nowSec - 30 * 86400, max: nil)
        case "pastyear", "lastyear", "365d":
            return .dateRange(min: nowSec - 365 * 86400, max: nil)
        default:
            break
        }

        // Relative age e.g. `<24h`, `<7d`, `>30d`, `12h`
        if let relNode = parseRelativeDurationDate(lower, nowSec: nowSec) {
            return relNode
        }

        // Date range `2026-01-01..2026-06-30`
        if let rangeIdx = lower.range(of: "..") {
            let left = String(lower[..<rangeIdx.lowerBound])
            let right = String(lower[rangeIdx.upperBound...])
            let minEpoch = left.isEmpty ? nil : parseCalendarDateBounds(left)?.start
            let maxEpoch = right.isEmpty ? nil : parseCalendarDateBounds(right)?.end
            return .dateRange(min: minEpoch, max: maxEpoch)
        }

        if lower.hasPrefix(">=") {
            if let b = parseCalendarDateBounds(String(lower.dropFirst(2))) {
                return .dateRange(min: b.start, max: nil)
            }
        } else if lower.hasPrefix("<=") {
            if let b = parseCalendarDateBounds(String(lower.dropFirst(2))) {
                return .dateRange(min: nil, max: b.end)
            }
        } else if lower.hasPrefix(">") {
            if let b = parseCalendarDateBounds(String(lower.dropFirst(1))) {
                return .dateRange(min: b.end + 1, max: nil)
            }
        } else if lower.hasPrefix("<") {
            if let b = parseCalendarDateBounds(String(lower.dropFirst(1))) {
                return .dateRange(min: nil, max: b.start - 1)
            }
        } else if let b = parseCalendarDateBounds(lower) {
            return .dateRange(min: b.start, max: b.end)
        }

        return .matchAll
    }

    private static func parseRelativeDurationDate(_ s: String, nowSec: Int64) -> CompiledNode? {
        var op = "<="
        var rest = s
        if rest.hasPrefix(">=") || rest.hasPrefix("<=") {
            op = String(rest.prefix(2))
            rest = String(rest.dropFirst(2))
        } else if rest.hasPrefix(">") || rest.hasPrefix("<") {
            op = String(rest.prefix(1))
            rest = String(rest.dropFirst(1))
        }
        guard let unit = rest.last, ["s", "m", "h", "d", "w"].contains(unit),
              let num = Int64(rest.dropLast()), num >= 0 else {
            return nil
        }
        let mult: Int64
        switch unit {
        case "s": mult = 1
        case "m": mult = 60
        case "h": mult = 3600
        case "d": mult = 86400
        case "w": mult = 7 * 86400
        default: return nil
        }
        let threshold = nowSec - num * mult
        // `dm:<7d` means modified within the last 7 days (modTime >= now - 7d); `dm:>30d` means older than 30 days
        if op.hasPrefix("<") {
            return .dateRange(min: threshold, max: nil)
        } else {
            return .dateRange(min: nil, max: threshold)
        }
    }

    private static func parseCalendarDateBounds(_ s: String) -> (start: Int64, end: Int64)? {
        let normalized = s.replacingOccurrences(of: "/", with: "-")
        let parts = normalized.split(separator: "-").compactMap { Int($0) }
        let cal = Calendar.current

        if parts.count == 1, parts[0] >= 1970, parts[0] <= 2100 {
            var c = DateComponents()
            c.year = parts[0]; c.month = 1; c.day = 1
            guard let start = cal.date(from: c),
                  let end = cal.date(byAdding: .year, value: 1, to: start) else { return nil }
            return (Int64(start.timeIntervalSince1970), Int64(end.timeIntervalSince1970) - 1)
        } else if parts.count == 2 {
            var c = DateComponents()
            c.year = parts[0]; c.month = parts[1]; c.day = 1
            guard let start = cal.date(from: c),
                  let end = cal.date(byAdding: .month, value: 1, to: start) else { return nil }
            return (Int64(start.timeIntervalSince1970), Int64(end.timeIntervalSince1970) - 1)
        } else if parts.count == 3 {
            var c = DateComponents()
            c.year = parts[0]; c.month = parts[1]; c.day = parts[2]
            guard let start = cal.date(from: c),
                  let end = cal.date(byAdding: .day, value: 1, to: start) else { return nil }
            return (Int64(start.timeIntervalSince1970), Int64(end.timeIntervalSince1970) - 1)
        }
        return nil
    }

    private static func parseLengthExpression(_ expr: String) -> CompiledNode {
        let s = expr.trimmingCharacters(in: .whitespaces)
        if let rangeIdx = s.range(of: "..") {
            let mn = Int(s[..<rangeIdx.lowerBound])
            let mx = Int(s[rangeIdx.upperBound...])
            return .nameLengthRange(min: mn, max: mx)
        }
        if s.hasPrefix(">="), let v = Int(s.dropFirst(2)) {
            return .nameLengthRange(min: v, max: nil)
        } else if s.hasPrefix("<="), let v = Int(s.dropFirst(2)) {
            return .nameLengthRange(min: nil, max: v)
        } else if s.hasPrefix(">"), let v = Int(s.dropFirst(1)) {
            return .nameLengthRange(min: v + 1, max: nil)
        } else if s.hasPrefix("<"), let v = Int(s.dropFirst(1)) {
            return .nameLengthRange(min: 0, max: max(0, v - 1))
        } else if s.hasPrefix("="), let v = Int(s.dropFirst(1)) {
            return .nameLengthRange(min: v, max: v)
        } else if let v = Int(s) {
            return .nameLengthRange(min: v, max: v)
        }
        return .matchAll
    }

    @inline(__always)
    private static func asciiLowerUTF8(_ s: String) -> [UInt8] {
        var bytes = Array(s.utf8)
        for i in 0..<bytes.count {
            let b = bytes[i]
            if b >= 0x41 && b <= 0x5A {
                bytes[i] = b | 0x20
            }
        }
        return bytes
    }
}
