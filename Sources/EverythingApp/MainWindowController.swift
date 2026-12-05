import AppKit
import Quartz
import EverythingCore

/// Custom table view supporting Spacebar Quick Look, Return to open, and Delete to Trash
final class ResultsTableView: NSTableView {
    var onSpacePressed: (() -> Void)?
    var onReturnPressed: ((Bool) -> Void)? // Bool = cmdPressed
    var onDeletePressed: (() -> Void)?

    override func keyDown(with event: NSEvent) {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        switch event.keyCode {
        case 49: // Space
            onSpacePressed?()
            return
        case 36, 76: // Return / Enter
            onReturnPressed?(flags.contains(.command))
            return
        case 51: // Backspace
            if flags.contains(.command) {
                onDeletePressed?()
                return
            }
        default:
            break
        }
        super.keyDown(with: event)
    }
}

/// Native macOS Everything main search window with virtualized NSTableView, instant search-as-you-type,
/// category filters, search mode toggles, Quick Look integration, and rich context menu.
final class MainWindowController: NSWindowController,
    NSSearchFieldDelegate,
    NSTableViewDataSource,
    NSTableViewDelegate,
    NSMenuDelegate,
    QLPreviewPanelDataSource,
    QLPreviewPanelDelegate
{
    private let indexManager: IndexManager
    private let queryEngine = QueryEngine()
    private let searchQueue = DispatchQueue(label: "com.everythingmac.search", qos: .userInteractive)

    var onOpenPreferences: (() -> Void)?

    // UI Controls
    private let searchField = NSSearchField()
    private let categoryPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private let caseToggleBtn = NSButton(title: "Aa", target: nil, action: nil)
    private let wholeWordToggleBtn = NSButton(title: "全字", target: nil, action: nil)
    private let pathToggleBtn = NSButton(title: "路径", target: nil, action: nil)
    private let regexToggleBtn = NSButton(title: ".*", target: nil, action: nil)
    private let syntaxHelpBtn = NSButton(title: "语法?", target: nil, action: nil)

    private let tableView = ResultsTableView()
    private let statusSpinner = NSProgressIndicator()
    private let statusLeftLabel = NSTextField(labelWithString: "正在加载索引…")
    private let pathPreviewLabel = NSTextField(labelWithString: "")
    private let statusRightLabel = NSTextField(labelWithString: "")

    // State
    private var latestIndexedArena = CompactFileArena()
    private var displayedArena = CompactFileArena()
    private var matchingIndices: [Int32] = []
    private var lastElapsedMs: Double = 0
    private var searchOptions = SearchOptions()
    private var activeSearchCancellation: FileIndexer.CancellationToken?
    private var searchGeneration: UInt64 = 0
    private var isIndexing = false
    private var indexingScannedCount = 0
    private weak var activePreviewPanel: QLPreviewPanel?

    private enum ColID {
        static let name = NSUserInterfaceItemIdentifier("col_name")
        static let path = NSUserInterfaceItemIdentifier("col_path")
        static let size = NSUserInterfaceItemIdentifier("col_size")
        static let modified = NSUserInterfaceItemIdentifier("col_modified")
        static let ext = NSUserInterfaceItemIdentifier("col_ext")
    }

    init(indexManager: IndexManager) {
        self.indexManager = indexManager
        var initialOpts = SearchOptions()
        initialOpts.includeHidden = indexManager.configuration.showHiddenFilesByDefault
        self.searchOptions = initialOpts

        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1020, height: 660),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        win.title = "EverythingMac"
        win.minSize = NSSize(width: 680, height: 420)
        win.isReleasedWhenClosed = false
        win.setFrameAutosaveName("EverythingMacMainWindow")
        super.init(window: win)

        setupUI()
        win.center()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    // MARK: - External Hooks

    func applyArenaSnapshot(_ arena: CompactFileArena) {
        self.latestIndexedArena = arena
        triggerSearch(preserveSelection: true)
    }

    func updateIndexingProgress(isIndexing: Bool, count: Int) {
        self.isIndexing = isIndexing
        self.indexingScannedCount = count
        if isIndexing {
            statusSpinner.isHidden = false
            statusSpinner.startAnimation(nil)
        } else {
            statusSpinner.stopAnimation(nil)
            statusSpinner.isHidden = true
        }
        refreshStatusBar()
    }

    func applyConfigurationUpdate(_ config: IndexConfiguration) {
        searchOptions.includeHidden = config.showHiddenFilesByDefault
        refreshStatusBar()
        triggerSearch()
    }

    func focusSearchBar(selectAll: Bool = true) {
        window?.makeFirstResponder(searchField)
        if selectAll {
            searchField.selectText(nil)
        }
    }

    func toggleWindowVisibility() {
        guard let win = window else { return }
        if win.isVisible && NSApp.isActive && win.isKeyWindow {
            win.orderOut(nil)
        } else {
            showAndFocus()
        }
    }

    func showAndFocus() {
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        focusSearchBar(selectAll: true)
    }

    // MARK: - Menu Command Handlers

    @objc func toggleMatchCase() {
        searchOptions.matchCase.toggle()
        caseToggleBtn.state = searchOptions.matchCase ? .on : .off
        triggerSearch()
    }

    @objc func toggleWholeWord() {
        searchOptions.matchWholeWord.toggle()
        wholeWordToggleBtn.state = searchOptions.matchWholeWord ? .on : .off
        triggerSearch()
    }

    @objc func toggleMatchPath() {
        searchOptions.matchPath.toggle()
        pathToggleBtn.state = searchOptions.matchPath ? .on : .off
        triggerSearch()
    }

    @objc func toggleRegex() {
        searchOptions.enableRegex.toggle()
        regexToggleBtn.state = searchOptions.enableRegex ? .on : .off
        triggerSearch()
    }

    @objc func toggleHiddenFiles() {
        searchOptions.includeHidden.toggle()
        triggerSearch()
    }

    func selectCategory(_ category: FileCategory) {
        searchOptions.categoryFilter = category
        if let idx = FileCategory.allCases.firstIndex(of: category) {
            categoryPopup.selectItem(at: idx)
        }
        triggerSearch()
    }

    // MARK: - UI Construction

    private func setupUI() {
        guard let contentView = window?.contentView else { return }

        // Top Toolbar Row
        let topBar = NSView()
        topBar.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(topBar)

        searchField.placeholderString = "即时搜索文件与文件夹… (空格=与  |=或  !=非  *.ext  ext:swift  size:>10mb  dm:today)"
        searchField.font = .systemFont(ofSize: 14)
        searchField.sendsSearchStringImmediately = true
        searchField.sendsWholeSearchString = false
        searchField.delegate = self
        searchField.translatesAutoresizingMaskIntoConstraints = false

        for cat in FileCategory.allCases {
            categoryPopup.addItem(withTitle: "类型: \(cat.displayName)")
        }
        categoryPopup.target = self
        categoryPopup.action = #selector(categoryChanged)
        categoryPopup.font = .systemFont(ofSize: 12)
        categoryPopup.translatesAutoresizingMaskIntoConstraints = false

        configureTogglePill(caseToggleBtn, tooltip: "区分大小写 (⌘I)", action: #selector(toggleMatchCase))
        configureTogglePill(wholeWordToggleBtn, tooltip: "全字匹配 (⌘B)", action: #selector(toggleWholeWord))
        configureTogglePill(pathToggleBtn, tooltip: "匹配完整路径 (⌘U)", action: #selector(toggleMatchPath))
        configureTogglePill(regexToggleBtn, tooltip: "正则表达式模式 (⌘R)", action: #selector(toggleRegex))

        syntaxHelpBtn.bezelStyle = .recessed
        syntaxHelpBtn.setButtonType(.momentaryPushIn)
        syntaxHelpBtn.font = .systemFont(ofSize: 11, weight: .medium)
        syntaxHelpBtn.toolTip = "查看 Everything 搜索语法速查表"
        syntaxHelpBtn.target = self
        syntaxHelpBtn.action = #selector(showSyntaxPopover)
        syntaxHelpBtn.translatesAutoresizingMaskIntoConstraints = false

        let controlsStack = NSStackView(views: [
            caseToggleBtn, wholeWordToggleBtn, pathToggleBtn, regexToggleBtn, categoryPopup, syntaxHelpBtn
        ])
        controlsStack.orientation = .horizontal
        controlsStack.spacing = 6
        controlsStack.translatesAutoresizingMaskIntoConstraints = false

        topBar.addSubview(searchField)
        topBar.addSubview(controlsStack)

        // Divider
        let topDivider = NSBox()
        topDivider.boxType = .separator
        topDivider.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(topDivider)

        // Results Table
        setupTableColumns()
        tableView.rowHeight = 24
        tableView.intercellSpacing = NSSize(width: 8, height: 0)
        tableView.usesAlternatingRowBackgroundColors = true
        tableView.allowsMultipleSelection = true
        tableView.columnAutoresizingStyle = .firstColumnOnlyAutoresizingStyle
        tableView.dataSource = self
        tableView.delegate = self
        tableView.target = self
        tableView.doubleAction = #selector(handleRowDoubleClick)
        tableView.menu = buildContextMenu()

        tableView.onSpacePressed = { [weak self] in self?.toggleQuickLook() }
        tableView.onReturnPressed = { [weak self] cmd in
            if cmd { self?.revealSelectedInFinder() } else { self?.openSelectedItems() }
        }
        tableView.onDeletePressed = { [weak self] in self?.moveSelectedToTrash() }

        let scrollView = NSScrollView()
        scrollView.documentView = tableView
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.borderType = .noBorder
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(scrollView)

        // Bottom Divider & Status Bar
        let bottomDivider = NSBox()
        bottomDivider.boxType = .separator
        bottomDivider.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(bottomDivider)

        let bottomBar = NSView()
        bottomBar.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(bottomBar)

        statusSpinner.style = .spinning
        statusSpinner.controlSize = .small
        statusSpinner.isDisplayedWhenStopped = false
        statusSpinner.isHidden = true
        statusSpinner.translatesAutoresizingMaskIntoConstraints = false

        statusLeftLabel.font = .monospacedDigitSystemFont(ofSize: 11.5, weight: .regular)
        statusLeftLabel.textColor = .secondaryLabelColor
        statusLeftLabel.lineBreakMode = .byTruncatingTail
        statusLeftLabel.setContentCompressionResistancePriority(.required, for: .horizontal)

        pathPreviewLabel.font = .systemFont(ofSize: 11.5)
        pathPreviewLabel.textColor = .tertiaryLabelColor
        pathPreviewLabel.lineBreakMode = .byTruncatingMiddle
        pathPreviewLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        statusRightLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        statusRightLabel.textColor = .secondaryLabelColor
        statusRightLabel.setContentCompressionResistancePriority(.required, for: .horizontal)

        let refreshBtn = NSButton(title: "↻ 重建索引", target: self, action: #selector(rebuildIndexClicked))
        refreshBtn.bezelStyle = .inline
        refreshBtn.font = .systemFont(ofSize: 11)
        refreshBtn.toolTip = "立即重新扫描索引目录 (⌘⇧R)"

        let prefsBtn = NSButton(title: "⚙ 设置", target: self, action: #selector(openPrefsClicked))
        prefsBtn.bezelStyle = .inline
        prefsBtn.font = .systemFont(ofSize: 11)
        prefsBtn.toolTip = "打开索引目录与快捷键设置 (⌘,)"

        let bottomStack = NSStackView(views: [
            statusSpinner, statusLeftLabel, pathPreviewLabel, statusRightLabel, refreshBtn, prefsBtn
        ])
        bottomStack.orientation = .horizontal
        bottomStack.alignment = .centerY
        bottomStack.spacing = 10
        bottomStack.translatesAutoresizingMaskIntoConstraints = false
        bottomBar.addSubview(bottomStack)

        NSLayoutConstraint.activate([
            topBar.topAnchor.constraint(equalTo: contentView.topAnchor),
            topBar.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            topBar.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
            topBar.heightAnchor.constraint(equalToConstant: 46),

            searchField.leadingAnchor.constraint(equalTo: topBar.leadingAnchor, constant: 12),
            searchField.centerYAnchor.constraint(equalTo: topBar.centerYAnchor),
            searchField.trailingAnchor.constraint(equalTo: controlsStack.leadingAnchor, constant: -10),

            controlsStack.trailingAnchor.constraint(equalTo: topBar.trailingAnchor, constant: -12),
            controlsStack.centerYAnchor.constraint(equalTo: topBar.centerYAnchor),

            topDivider.topAnchor.constraint(equalTo: topBar.bottomAnchor),
            topDivider.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            topDivider.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),

            scrollView.topAnchor.constraint(equalTo: topDivider.bottomAnchor),
            scrollView.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
            scrollView.bottomAnchor.constraint(equalTo: bottomDivider.topAnchor),

            bottomDivider.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            bottomDivider.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
            bottomDivider.bottomAnchor.constraint(equalTo: bottomBar.topAnchor),

            bottomBar.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            bottomBar.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
            bottomBar.bottomAnchor.constraint(equalTo: contentView.bottomAnchor),
            bottomBar.heightAnchor.constraint(equalToConstant: 28),

            bottomStack.leadingAnchor.constraint(equalTo: bottomBar.leadingAnchor, constant: 12),
            bottomStack.trailingAnchor.constraint(equalTo: bottomBar.trailingAnchor, constant: -12),
            bottomStack.centerYAnchor.constraint(equalTo: bottomBar.centerYAnchor)
        ])

        pathPreviewLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)
        refreshSortIndicator()
        refreshStatusBar()
    }

    private func configureTogglePill(_ btn: NSButton, tooltip: String, action: Selector) {
        btn.setButtonType(.pushOnPushOff)
        btn.bezelStyle = .recessed
        btn.showsBorderOnlyWhileMouseInside = false
        btn.font = .monospacedSystemFont(ofSize: 11.5, weight: .semibold)
        btn.toolTip = tooltip
        btn.target = self
        btn.action = action
    }

    private func setupTableColumns() {
        let cols: [(NSUserInterfaceItemIdentifier, String, CGFloat, CGFloat)] = [
            (ColID.name,     "名称",     290, 140),
            (ColID.path,     "路径",     390, 160),
            (ColID.size,     "大小",     95,  70),
            (ColID.modified, "修改时间", 135, 110),
            (ColID.ext,      "扩展名",   75,  55)
        ]

        for (id, title, width, minWidth) in cols {
            let col = NSTableColumn(identifier: id)
            col.title = title
            col.width = width
            col.minWidth = minWidth
            col.sortDescriptorPrototype = NSSortDescriptor(key: id.rawValue, ascending: true)
            tableView.addTableColumn(col)
        }
    }

    private func buildContextMenu() -> NSMenu {
        let menu = NSMenu(title: "Context")
        menu.delegate = self

        let openItem = NSMenuItem(title: "打开", action: #selector(openSelectedItems), keyEquivalent: "\r")
        openItem.keyEquivalentModifierMask = []
        menu.addItem(openItem)

        let revealItem = NSMenuItem(title: "在 Finder 中显示", action: #selector(revealSelectedInFinder), keyEquivalent: "\r")
        revealItem.keyEquivalentModifierMask = [.command]
        menu.addItem(revealItem)

        let qlItem = NSMenuItem(title: "快速预览 (Quick Look)", action: #selector(toggleQuickLook), keyEquivalent: "y")
        qlItem.keyEquivalentModifierMask = [.command]
        menu.addItem(qlItem)

        let termItem = NSMenuItem(title: "在此目录打开终端", action: #selector(openSelectedInTerminal), keyEquivalent: "t")
        termItem.keyEquivalentModifierMask = [.command]
        menu.addItem(termItem)

        menu.addItem(.separator())

        let copyPathItem = NSMenuItem(title: "复制完整路径", action: #selector(copySelectedFullPath), keyEquivalent: "c")
        copyPathItem.keyEquivalentModifierMask = [.command, .option]
        menu.addItem(copyPathItem)

        let copyNameItem = NSMenuItem(title: "复制文件名", action: #selector(copySelectedFileName), keyEquivalent: "c")
        copyNameItem.keyEquivalentModifierMask = [.command, .shift]
        menu.addItem(copyNameItem)

        let copyFileItem = NSMenuItem(title: "复制文件", action: #selector(copySelectedFileObjects), keyEquivalent: "c")
        copyFileItem.keyEquivalentModifierMask = [.command]
        menu.addItem(copyFileItem)

        menu.addItem(.separator())

        let trashItem = NSMenuItem(title: "移到废纸篓", action: #selector(moveSelectedToTrash), keyEquivalent: "\u{08}")
        trashItem.keyEquivalentModifierMask = [.command]
        menu.addItem(trashItem)

        for item in menu.items {
            item.target = self
        }
        return menu
    }

    // MARK: - Search Execution

    func controlTextDidChange(_ obj: Notification) {
        triggerSearch()
    }

    /// Keyboard arrow & Return forwarding directly from the search field (Everything / Spotlight UX!)
    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        if commandSelector == #selector(NSResponder.moveDown(_:)) {
            guard !matchingIndices.isEmpty else { return true }
            let next = min(matchingIndices.count - 1, max(0, tableView.selectedRow + 1))
            tableView.selectRowIndexes(IndexSet(integer: next), byExtendingSelection: false)
            tableView.scrollRowToVisible(next)
            return true
        }
        if commandSelector == #selector(NSResponder.moveUp(_:)) {
            guard !matchingIndices.isEmpty else { return true }
            let prev = max(0, tableView.selectedRow - 1)
            tableView.selectRowIndexes(IndexSet(integer: prev), byExtendingSelection: false)
            tableView.scrollRowToVisible(prev)
            return true
        }
        if commandSelector == #selector(NSResponder.insertNewline(_:)) {
            let flags = NSApp.currentEvent?.modifierFlags ?? []
            if flags.contains(.command) {
                revealSelectedInFinder()
            } else {
                openSelectedItems()
            }
            return true
        }
        if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
            if !searchField.stringValue.isEmpty {
                searchField.stringValue = ""
                triggerSearch()
            } else {
                window?.orderOut(nil)
            }
            return true
        }
        return false
    }

    private func triggerSearch(preserveSelection: Bool = false) {
        activeSearchCancellation?.cancel()
        let token = FileIndexer.CancellationToken()
        activeSearchCancellation = token

        searchGeneration &+= 1
        let gen = searchGeneration
        let queryText = searchField.stringValue
        let opts = searchOptions
        let arenaSnapshot = latestIndexedArena
        let previouslySelectedPaths: Set<String> = preserveSelection
            ? Set(selectedItemViews().map(\.fullPath))
            : []

        searchQueue.async { [weak self] in
            guard let self = self else { return }
            let result = self.queryEngine.search(
                query: queryText,
                in: arenaSnapshot,
                options: opts,
                cancellation: token
            )
            if token.isCancelled { return }

            DispatchQueue.main.async { [weak self] in
                guard let self = self, self.searchGeneration == gen else { return }
                // Update displayedArena and matchingIndices atomically from the exact same snapshot!
                self.displayedArena = arenaSnapshot
                self.matchingIndices = result.matchingIndices
                self.lastElapsedMs = result.elapsedMs
                self.tableView.reloadData()
                if !self.matchingIndices.isEmpty {
                    var restoredIndexes = IndexSet()
                    if !previouslySelectedPaths.isEmpty {
                        for (row, recIdx) in self.matchingIndices.prefix(5000).enumerated() {
                            if let item = self.displayedArena.itemView(at: recIdx),
                               previouslySelectedPaths.contains(item.fullPath) {
                                restoredIndexes.insert(row)
                                if restoredIndexes.count == previouslySelectedPaths.count {
                                    break
                                }
                            }
                        }
                    }
                    if !restoredIndexes.isEmpty {
                        self.tableView.selectRowIndexes(restoredIndexes, byExtendingSelection: false)
                    } else {
                        self.tableView.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
                        if !preserveSelection {
                            self.tableView.scrollRowToVisible(0)
                        }
                    }
                } else {
                    self.pathPreviewLabel.stringValue = ""
                }
                self.refreshStatusBar()
            }
        }
    }

    // MARK: - NSTableViewDataSource & Delegate

    func numberOfRows(in tableView: NSTableView) -> Int {
        matchingIndices.count
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard row >= 0, row < matchingIndices.count,
              let colID = tableColumn?.identifier,
              let item = displayedArena.itemView(at: matchingIndices[row]) else {
            return nil
        }

        if colID == ColID.name {
            let cell = makeIconTextCell(in: tableView, identifier: colID)
            cell.imageView?.image = IconHelper.shared.icon(for: item)
            cell.textField?.stringValue = item.name
            cell.textField?.textColor = item.isHidden ? .secondaryLabelColor : .labelColor
            cell.toolTip = item.fullPath
            return cell
        }

        let isRightAligned = (colID == ColID.size)
        let isMono = (colID == ColID.size || colID == ColID.modified)
        let cell = makePlainTextCell(in: tableView, identifier: colID, rightAligned: isRightAligned, monospaced: isMono)

        switch colID {
        case ColID.path:
            cell.textField?.stringValue = item.directoryPath
            cell.textField?.textColor = .secondaryLabelColor
            cell.textField?.lineBreakMode = .byTruncatingMiddle
            cell.toolTip = item.directoryPath
        case ColID.size:
            cell.textField?.stringValue = (item.isDirectory && !item.isPackage)
                ? "-"
                : (item.isDirectory ? "包" : EverythingFormatters.formatByteCount(item.size))
            cell.textField?.textColor = .secondaryLabelColor
        case ColID.modified:
            cell.textField?.stringValue = EverythingFormatters.formatTimestamp(item.modTime)
            cell.textField?.textColor = .secondaryLabelColor
        case ColID.ext:
            if item.isPackage && item.ext == "app" {
                cell.textField?.stringValue = "应用"
            } else if item.isDirectory {
                cell.textField?.stringValue = "文件夹"
            } else {
                cell.textField?.stringValue = item.ext
            }
            cell.textField?.textColor = .secondaryLabelColor
        default:
            break
        }
        return cell
    }

    func tableView(_ tableView: NSTableView, didClick tableColumn: NSTableColumn) {
        let clickedField: SortField
        switch tableColumn.identifier {
        case ColID.name:     clickedField = .name
        case ColID.path:     clickedField = .path
        case ColID.size:     clickedField = .size
        case ColID.modified: clickedField = .dateModified
        case ColID.ext:      clickedField = .extensionName
        default: return
        }

        if searchOptions.sortField == clickedField {
            searchOptions.sortOrder.toggle()
        } else {
            searchOptions.sortField = clickedField
            // Default descending for size & modified date (largest/newest first!), ascending for text
            searchOptions.sortOrder = (clickedField == .size || clickedField == .dateModified) ? .descending : .ascending
        }
        refreshSortIndicator()
        triggerSearch()
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        if let first = selectedItemViews().first {
            pathPreviewLabel.stringValue = first.fullPath
        } else {
            pathPreviewLabel.stringValue = ""
        }
        if let panel = activePreviewPanel, panel.isVisible {
            panel.reloadData()
        }
    }

    private func refreshSortIndicator() {
        for col in tableView.tableColumns {
            tableView.setIndicatorImage(nil, in: col)
        }
        let targetColID: NSUserInterfaceItemIdentifier
        switch searchOptions.sortField {
        case .name:          targetColID = ColID.name
        case .path:          targetColID = ColID.path
        case .size:          targetColID = ColID.size
        case .dateModified:  targetColID = ColID.modified
        case .extensionName: targetColID = ColID.ext
        }
        if let col = tableView.tableColumn(withIdentifier: targetColID) {
            let imgName = (searchOptions.sortOrder == .ascending) ? "NSAscendingSortIndicator" : "NSDescendingSortIndicator"
            tableView.setIndicatorImage(NSImage(named: imgName), in: col)
            tableView.highlightedTableColumn = col
        }
    }

    // MARK: - Cell Factories

    private func makeIconTextCell(in tv: NSTableView, identifier: NSUserInterfaceItemIdentifier) -> NSTableCellView {
        if let reused = tv.makeView(withIdentifier: identifier, owner: self) as? NSTableCellView {
            return reused
        }
        let cell = NSTableCellView()
        cell.identifier = identifier

        let iv = NSImageView()
        iv.imageScaling = .scaleProportionallyUpOrDown
        iv.translatesAutoresizingMaskIntoConstraints = false

        let tf = NSTextField(labelWithString: "")
        tf.font = .systemFont(ofSize: 13)
        tf.lineBreakMode = .byTruncatingTail
        tf.translatesAutoresizingMaskIntoConstraints = false

        cell.addSubview(iv)
        cell.addSubview(tf)
        cell.imageView = iv
        cell.textField = tf

        NSLayoutConstraint.activate([
            iv.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 4),
            iv.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
            iv.widthAnchor.constraint(equalToConstant: 16),
            iv.heightAnchor.constraint(equalToConstant: 16),

            tf.leadingAnchor.constraint(equalTo: iv.trailingAnchor, constant: 6),
            tf.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -4),
            tf.centerYAnchor.constraint(equalTo: cell.centerYAnchor)
        ])
        return cell
    }

    private func makePlainTextCell(
        in tv: NSTableView,
        identifier: NSUserInterfaceItemIdentifier,
        rightAligned: Bool,
        monospaced: Bool
    ) -> NSTableCellView {
        if let reused = tv.makeView(withIdentifier: identifier, owner: self) as? NSTableCellView {
            return reused
        }
        let cell = NSTableCellView()
        cell.identifier = identifier

        let tf = NSTextField(labelWithString: "")
        tf.font = monospaced
            ? .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
            : .systemFont(ofSize: 12.5)
        tf.alignment = rightAligned ? .right : .left
        tf.lineBreakMode = .byTruncatingTail
        tf.translatesAutoresizingMaskIntoConstraints = false

        cell.addSubview(tf)
        cell.textField = tf

        NSLayoutConstraint.activate([
            tf.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 4),
            tf.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -6),
            tf.centerYAnchor.constraint(equalTo: cell.centerYAnchor)
        ])
        return cell
    }

    // MARK: - Item Actions & Context Menu

    func menuNeedsUpdate(_ menu: NSMenu) {
        let clicked = tableView.clickedRow
        if clicked >= 0 && !tableView.selectedRowIndexes.contains(clicked) {
            tableView.selectRowIndexes(IndexSet(integer: clicked), byExtendingSelection: false)
        }
    }

    private func selectedItemViews() -> [FileItemView] {
        var indexes = tableView.selectedRowIndexes
        if indexes.isEmpty && tableView.clickedRow >= 0 {
            indexes = IndexSet(integer: tableView.clickedRow)
        }
        return indexes.compactMap { row in
            guard row >= 0, row < matchingIndices.count else { return nil }
            return displayedArena.itemView(at: matchingIndices[row])
        }
    }

    @objc private func handleRowDoubleClick() {
        guard tableView.clickedRow >= 0 else { return }
        let flags = NSApp.currentEvent?.modifierFlags ?? []
        if flags.contains(.option) || flags.contains(.command) {
            revealSelectedInFinder()
        } else {
            openSelectedItems()
        }
    }

    @objc func openSelectedItems() {
        let items = selectedItemViews()
        guard !items.isEmpty else { return }
        for item in items.prefix(10) {
            NSWorkspace.shared.open(URL(fileURLWithPath: item.fullPath))
        }
    }

    @objc func revealSelectedInFinder() {
        let urls = selectedItemViews().map { URL(fileURLWithPath: $0.fullPath) }
        guard !urls.isEmpty else { return }
        NSWorkspace.shared.activateFileViewerSelecting(urls)
    }

    @objc func openSelectedInTerminal() {
        guard let first = selectedItemViews().first else { return }
        let targetDir = (first.isDirectory && !first.isPackage) ? first.fullPath : first.directoryPath
        if let termURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.Terminal") {
            let cfg = NSWorkspace.OpenConfiguration()
            NSWorkspace.shared.open([URL(fileURLWithPath: targetDir)], withApplicationAt: termURL, configuration: cfg)
        }
    }

    @objc func copySelectedFullPath() {
        let paths = selectedItemViews().map(\.fullPath)
        guard !paths.isEmpty else { return }
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(paths.joined(separator: "\n"), forType: .string)
    }

    @objc func copySelectedFileName() {
        let names = selectedItemViews().map(\.name)
        guard !names.isEmpty else { return }
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(names.joined(separator: "\n"), forType: .string)
    }

    @objc func copySelectedFileObjects() {
        let urls = selectedItemViews().map { URL(fileURLWithPath: $0.fullPath) as NSURL }
        guard !urls.isEmpty else { return }
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.writeObjects(urls)
    }

    @objc func moveSelectedToTrash() {
        let urls = selectedItemViews().map { URL(fileURLWithPath: $0.fullPath) }
        guard !urls.isEmpty else { return }
        NSWorkspace.shared.recycle(urls) { _, _ in }
    }

    @objc private func categoryChanged() {
        let idx = categoryPopup.indexOfSelectedItem
        if idx >= 0 && idx < FileCategory.allCases.count {
            searchOptions.categoryFilter = FileCategory.allCases[idx]
            triggerSearch()
        }
    }

    @objc private func rebuildIndexClicked() {
        indexManager.rebuildIndex()
    }

    @objc private func openPrefsClicked() {
        onOpenPreferences?()
    }

    // MARK: - Quick Look (QLPreviewPanel)

    @objc func toggleQuickLook() {
        guard !selectedItemViews().isEmpty, let panel = QLPreviewPanel.shared() else { return }
        if QLPreviewPanel.sharedPreviewPanelExists() && panel.isVisible {
            panel.orderOut(nil)
        } else {
            window?.makeFirstResponder(tableView)
            panel.makeKeyAndOrderFront(nil)
            panel.reloadData()
        }
    }

    override func acceptsPreviewPanelControl(_ panel: QLPreviewPanel!) -> Bool {
        true
    }

    override func beginPreviewPanelControl(_ panel: QLPreviewPanel!) {
        activePreviewPanel = panel
        panel.dataSource = self
        panel.delegate = self
    }

    override func endPreviewPanelControl(_ panel: QLPreviewPanel!) {
        activePreviewPanel = nil
    }

    func numberOfPreviewItems(in panel: QLPreviewPanel!) -> Int {
        selectedItemViews().count
    }

    func previewPanel(_ panel: QLPreviewPanel!, previewItemAt index: Int) -> QLPreviewItem! {
        let items = selectedItemViews()
        guard index >= 0, index < items.count else { return nil }
        return URL(fileURLWithPath: items[index].fullPath) as NSURL
    }

    // MARK: - Syntax Cheat-Sheet Popover

    @objc private func showSyntaxPopover(_ sender: NSButton) {
        let vc = NSViewController()
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 430, height: 310))

        let helpText = """
        EverythingMac 搜索语法速查

        • 多词与 (AND)     report 2026 pdf     同时包含多个词
        • 逻辑或 (OR)      jpg | png | webp    任一匹配即可
        • 逻辑非 (NOT)     swift !Tests        排除包含 Tests 的项
        • 分组表达式       <foo bar> | baz     使用尖括号分组
        • 精确短语         "my project"        双引号包含空格
        • 通配符           *.swift   test_?.c  * 任意字符，? 单字符
        • 扩展名过滤       ext:swift;c;h       分号或逗号分隔扩展名
        • 文件大小         size:>10mb          支持 b/kb/mb/gb、1mb..50mb、empty
        • 修改日期         dm:today            支持 yesterday/thisweek/last7days/<24h/>2026-01-01
        • 仅文件夹/文件    folder:   file:     过滤目录或普通文件
        • 指定父目录       parent:~/Downloads  仅搜索该目录直属子项
        • 内联正则         regex:^IMG_\\d+\\.JPG$ 单项使用正则表达式
        """

        let tf = NSTextField(wrappingLabelWithString: helpText)
        tf.font = .monospacedSystemFont(ofSize: 11.5, weight: .regular)
        tf.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(tf)

        NSLayoutConstraint.activate([
            tf.topAnchor.constraint(equalTo: container.topAnchor, constant: 14),
            tf.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 16),
            tf.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -16),
            tf.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -14)
        ])
        vc.view = container

        let pop = NSPopover()
        pop.contentViewController = vc
        pop.behavior = .transient
        pop.show(relativeTo: sender.bounds, of: sender, preferredEdge: .maxY)
    }

    // MARK: - Status Bar Formatting

    private func refreshStatusBar() {
        let shownCount = EverythingFormatters.formatCount(matchingIndices.count)
        let totalCount = EverythingFormatters.formatCount(displayedArena.activeCount)
        let msStr = String(format: "%.1f ms", lastElapsedMs)

        if isIndexing {
            let scanned = EverythingFormatters.formatCount(indexingScannedCount)
            statusLeftLabel.stringValue = "正在建立索引 (\(scanned) 项)… | 当前显示 \(shownCount) 个对象"
        } else if matchingIndices.count == displayedArena.activeCount {
            statusLeftLabel.stringValue = "共 \(totalCount) 个对象 (\(msStr))"
        } else {
            statusLeftLabel.stringValue = "\(shownCount) / \(totalCount) 个对象 (\(msStr))"
        }

        let hk = indexManager.configuration.hotkeyPreset.shortLabel
        statusRightLabel.stringValue = "呼出: \(hk)"
    }
}
