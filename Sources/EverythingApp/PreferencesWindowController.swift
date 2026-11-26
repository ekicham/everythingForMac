import AppKit
import EverythingCore

/// Preferences window (`⌘,`) for configuring indexed folders, excluded directories, package scanning, and global shortcuts.
final class PreferencesWindowController: NSWindowController, NSTableViewDataSource, NSTableViewDelegate {
    private let indexManager: IndexManager
    var onConfigurationSaved: ((IndexConfiguration) -> Void)?

    private var workingConfig: IndexConfiguration
    private let rootsTableView = NSTableView()
    private let excludedNamesField = NSTextField()
    private let indexPackagesCheckbox = NSButton(checkboxWithTitle: "索引应用包 (.app / .framework / .xcodeproj) 内部文件", target: nil, action: nil)
    private let showHiddenCheckbox = NSButton(checkboxWithTitle: "默认显示隐藏文件 (以 . 开头的文件)", target: nil, action: nil)
    private let hotkeyPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private let cacheInfoLabel = NSTextField(labelWithString: "")

    init(indexManager: IndexManager) {
        self.indexManager = indexManager
        self.workingConfig = indexManager.configuration

        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 580, height: 490),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        win.title = "EverythingMac 偏好设置"
        win.isReleasedWhenClosed = false
        super.init(window: win)
        setupUI()
        reloadFromWorkingConfig()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func presentWindow() {
        workingConfig = indexManager.configuration
        reloadFromWorkingConfig()
        window?.center()
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    private func setupUI() {
        guard let contentView = window?.contentView else { return }

        let rootStack = NSStackView()
        rootStack.orientation = .vertical
        rootStack.alignment = .leading
        rootStack.spacing = 14
        rootStack.edgeInsets = NSEdgeInsets(top: 18, left: 20, bottom: 18, right: 20)
        rootStack.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(rootStack)

        NSLayoutConstraint.activate([
            rootStack.topAnchor.constraint(equalTo: contentView.topAnchor),
            rootStack.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            rootStack.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
            rootStack.bottomAnchor.constraint(equalTo: contentView.bottomAnchor)
        ])

        // 1. Indexed Roots section
        let rootsTitle = NSTextField(labelWithString: "索引目录范围 (支持用户目录、外置硬盘或全盘 /):")
        rootsTitle.font = .boldSystemFont(ofSize: 13)
        rootStack.addArrangedSubview(rootsTitle)

        let col = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("RootPathCol"))
        col.title = "目录路径"
        col.width = 510
        rootsTableView.addTableColumn(col)
        rootsTableView.headerView = nil
        rootsTableView.rowHeight = 24
        rootsTableView.usesAlternatingRowBackgroundColors = true
        rootsTableView.dataSource = self
        rootsTableView.delegate = self

        let scroll = NSScrollView()
        scroll.documentView = rootsTableView
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder
        scroll.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            scroll.widthAnchor.constraint(equalToConstant: 540),
            scroll.heightAnchor.constraint(equalToConstant: 125)
        ])
        rootStack.addArrangedSubview(scroll)

        let rootBtnRow = NSStackView()
        rootBtnRow.orientation = .horizontal
        rootBtnRow.spacing = 8

        let addBtn = NSButton(title: "+ 添加目录…", target: self, action: #selector(addDirectoryTapped))
        let removeBtn = NSButton(title: "- 移除选中", target: self, action: #selector(removeDirectoryTapped))
        let addFullDiskBtn = NSButton(title: "添加全盘 (/)", target: self, action: #selector(addFullDiskTapped))
        let resetRootsBtn = NSButton(title: "恢复默认目录", target: self, action: #selector(resetDefaultRootsTapped))
        for b in [addBtn, removeBtn, addFullDiskBtn, resetRootsBtn] {
            b.bezelStyle = .rounded
            rootBtnRow.addArrangedSubview(b)
        }
        rootStack.addArrangedSubview(rootBtnRow)

        // 2. Excluded Directory Names
        let excludeTitle = NSTextField(labelWithString: "排除目录名 (逗号分隔，匹配的文件夹将跳过递归扫描):")
        excludeTitle.font = .boldSystemFont(ofSize: 13)
        rootStack.addArrangedSubview(excludeTitle)

        excludedNamesField.placeholderString = ".Trash, .Spotlight-V100, node_modules, .git"
        excludedNamesField.translatesAutoresizingMaskIntoConstraints = false
        excludedNamesField.widthAnchor.constraint(equalToConstant: 540).isActive = true
        rootStack.addArrangedSubview(excludedNamesField)

        let presetRow = NSStackView()
        presetRow.orientation = .horizontal
        presetRow.spacing = 8
        let toggleNodeModulesBtn = NSButton(title: "切换排除 node_modules", target: self, action: #selector(toggleNodeModules))
        let toggleGitBtn = NSButton(title: "切换排除 .git", target: self, action: #selector(toggleGit))
        let toggleCachesBtn = NSButton(title: "切换排除 Caches", target: self, action: #selector(toggleCaches))
        for b in [toggleNodeModulesBtn, toggleGitBtn, toggleCachesBtn] {
            b.bezelStyle = .inline
            b.font = .systemFont(ofSize: 11)
            presetRow.addArrangedSubview(b)
        }
        rootStack.addArrangedSubview(presetRow)

        // 3. Behavior & Hotkey
        let optionsTitle = NSTextField(labelWithString: "搜索与全局呼出:")
        optionsTitle.font = .boldSystemFont(ofSize: 13)
        rootStack.addArrangedSubview(optionsTitle)

        rootStack.addArrangedSubview(indexPackagesCheckbox)
        rootStack.addArrangedSubview(showHiddenCheckbox)

        let hkRow = NSStackView()
        hkRow.orientation = .horizontal
        hkRow.spacing = 10
        let hkLabel = NSTextField(labelWithString: "全局呼出快捷键:")
        for preset in GlobalHotkeyPreset.allCases {
            hotkeyPopup.addItem(withTitle: preset.displayName)
            hotkeyPopup.lastItem?.representedObject = preset.rawValue
        }
        hkRow.addArrangedSubview(hkLabel)
        hkRow.addArrangedSubview(hotkeyPopup)
        rootStack.addArrangedSubview(hkRow)

        // 4. Cache Info & Actions
        cacheInfoLabel.font = .systemFont(ofSize: 11)
        cacheInfoLabel.textColor = .secondaryLabelColor
        rootStack.addArrangedSubview(cacheInfoLabel)

        let bottomRow = NSStackView()
        bottomRow.orientation = .horizontal
        bottomRow.spacing = 10
        bottomRow.translatesAutoresizingMaskIntoConstraints = false

        let revealCacheBtn = NSButton(title: "在 Finder 中查看索引缓存", target: self, action: #selector(revealCacheInFinder))
        let rebuildNowBtn = NSButton(title: "立即重建索引", target: self, action: #selector(rebuildNowTapped))
        let spacer = NSView()
        let cancelBtn = NSButton(title: "取消", target: self, action: #selector(cancelTapped))
        cancelBtn.keyEquivalent = "\u{1b}"
        let saveBtn = NSButton(title: "保存并应用", target: self, action: #selector(saveTapped))
        saveBtn.keyEquivalent = "\r"
        saveBtn.bezelStyle = .rounded

        bottomRow.addArrangedSubview(revealCacheBtn)
        bottomRow.addArrangedSubview(rebuildNowBtn)
        bottomRow.addArrangedSubview(spacer)
        bottomRow.addArrangedSubview(cancelBtn)
        bottomRow.addArrangedSubview(saveBtn)
        rootStack.addArrangedSubview(bottomRow)
        bottomRow.widthAnchor.constraint(equalToConstant: 540).isActive = true
    }

    private func reloadFromWorkingConfig() {
        rootsTableView.reloadData()
        excludedNamesField.stringValue = workingConfig.excludedDirNames.joined(separator: ", ")
        indexPackagesCheckbox.state = workingConfig.indexInsidePackages ? .on : .off
        showHiddenCheckbox.state = workingConfig.showHiddenFilesByDefault ? .on : .off

        if let idx = GlobalHotkeyPreset.allCases.firstIndex(of: workingConfig.hotkeyPreset) {
            hotkeyPopup.selectItem(at: idx)
        }

        let cacheURL = IndexConfiguration.defaultIndexCacheURL
        let sizeStr: String
        if let attrs = try? FileManager.default.attributesOfItem(atPath: cacheURL.path),
           let sz = attrs[.size] as? Int64 {
            sizeStr = EverythingFormatters.formatByteCount(sz)
        } else {
            sizeStr = "未生成"
        }
        let stats = indexManager.arena.stats
        cacheInfoLabel.stringValue = "当前缓存: \(EverythingFormatters.formatCount(stats.totalFiles)) 个文件, \(EverythingFormatters.formatCount(stats.totalDirectories)) 个文件夹 | 缓存文件大小: \(sizeStr)"
    }

    // MARK: - NSTableViewDataSource

    func numberOfRows(in tableView: NSTableView) -> Int {
        workingConfig.rootPaths.count
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let id = NSUserInterfaceItemIdentifier("RootCell")
        let cell: NSTableCellView
        if let reused = tableView.makeView(withIdentifier: id, owner: self) as? NSTableCellView {
            cell = reused
        } else {
            cell = NSTableCellView()
            cell.identifier = id
            let tf = NSTextField(labelWithString: "")
            tf.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
            tf.lineBreakMode = .byTruncatingMiddle
            tf.translatesAutoresizingMaskIntoConstraints = false
            cell.addSubview(tf)
            cell.textField = tf
            NSLayoutConstraint.activate([
                tf.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 6),
                tf.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -6),
                tf.centerYAnchor.constraint(equalTo: cell.centerYAnchor)
            ])
        }
        if row >= 0 && row < workingConfig.rootPaths.count {
            cell.textField?.stringValue = workingConfig.rootPaths[row]
        }
        return cell
    }

    // MARK: - Actions

    @objc private func addDirectoryTapped() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = true
        panel.prompt = "添加索引目录"
        if panel.runModal() == .OK {
            for url in panel.urls {
                let p = CompactFileArena.normalizePath(url.path)
                if !workingConfig.rootPaths.contains(p) {
                    workingConfig.rootPaths.append(p)
                }
            }
            rootsTableView.reloadData()
        }
    }

    @objc private func removeDirectoryTapped() {
        let row = rootsTableView.selectedRow
        guard row >= 0, row < workingConfig.rootPaths.count else { return }
        workingConfig.rootPaths.remove(at: row)
        rootsTableView.reloadData()
    }

    @objc private func addFullDiskTapped() {
        if !workingConfig.rootPaths.contains("/") {
            workingConfig.rootPaths.insert("/", at: 0)
            rootsTableView.reloadData()
        }
    }

    @objc private func resetDefaultRootsTapped() {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        workingConfig.rootPaths = IndexConfiguration.defaultRootPaths(home: home)
        rootsTableView.reloadData()
    }

    @objc private func toggleNodeModules() { toggleExcludedToken("node_modules") }
    @objc private func toggleGit() { toggleExcludedToken(".git") }
    @objc private func toggleCaches() { toggleExcludedToken("Caches") }

    private func toggleExcludedToken(_ token: String) {
        var tokens = parseExcludedField()
        if let idx = tokens.firstIndex(of: token) {
            tokens.remove(at: idx)
        } else {
            tokens.append(token)
        }
        excludedNamesField.stringValue = tokens.joined(separator: ", ")
    }

    private func parseExcludedField() -> [String] {
        excludedNamesField.stringValue
            .split { $0 == "," || $0 == ";" }
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    @objc private func revealCacheInFinder() {
        let url = IndexConfiguration.defaultIndexCacheURL
        if FileManager.default.fileExists(atPath: url.path) {
            NSWorkspace.shared.activateFileViewerSelecting([url])
        } else {
            NSWorkspace.shared.open(IndexConfiguration.appSupportDirectory)
        }
    }

    @objc private func rebuildNowTapped() {
        applyChanges()
        indexManager.rebuildIndex()
        window?.close()
    }

    @objc private func cancelTapped() {
        window?.close()
    }

    @objc private func saveTapped() {
        applyChanges()
        window?.close()
    }

    private func applyChanges() {
        if workingConfig.rootPaths.isEmpty {
            let home = FileManager.default.homeDirectoryForCurrentUser.path
            workingConfig.rootPaths = IndexConfiguration.defaultRootPaths(home: home)
        }
        workingConfig.excludedDirNames = parseExcludedField()
        workingConfig.indexInsidePackages = (indexPackagesCheckbox.state == .on)
        workingConfig.showHiddenFilesByDefault = (showHiddenCheckbox.state == .on)
        let selIdx = hotkeyPopup.indexOfSelectedItem
        if selIdx >= 0 && selIdx < GlobalHotkeyPreset.allCases.count {
            workingConfig.hotkeyPreset = GlobalHotkeyPreset.allCases[selIdx]
        }
        indexManager.updateConfiguration(workingConfig)
        onConfigurationSaved?(workingConfig)
    }
}
