import AppKit
import EverythingCore

final class EverythingAppDelegate: NSObject, NSApplicationDelegate {
    private let indexManager = IndexManager()
    private var mainWindowController: MainWindowController?
    private var preferencesController: PreferencesWindowController?
    private var statusItem: NSStatusItem?

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.applicationIconImage = IconHelper.makeApplicationIcon(size: 512)
        setupMainMenu()
        setupStatusBarItem()

        let mainWC = MainWindowController(indexManager: indexManager)
        mainWC.onOpenPreferences = { [weak self] in
            self?.openPreferences()
        }
        self.mainWindowController = mainWC

        indexManager.onArenaUpdated = { [weak self] arena in
            self?.mainWindowController?.applyArenaSnapshot(arena)
        }
        indexManager.onIndexingStateChanged = { [weak self] isIndexing, count in
            self?.mainWindowController?.updateIndexingProgress(isIndexing: isIndexing, count: count)
        }

        GlobalHotKeyCenter.shared.onTrigger = { [weak self] in
            self?.mainWindowController?.toggleWindowVisibility()
        }
        GlobalHotKeyCenter.shared.apply(preset: indexManager.configuration.hotkeyPreset)

        mainWC.showAndFocus()
        indexManager.start()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        mainWindowController?.showAndFocus()
        return true
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        // Stay resident in menu bar / Dock for 0ms hotkey summoning just like Everything
        false
    }

    func applicationWillTerminate(_ notification: Notification) {
        indexManager.shutdown()
    }

    // MARK: - Menu Bar Status Item

    private func setupStatusBarItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = item.button {
            if let symbol = NSImage(systemSymbolName: "magnifyingglass", accessibilityDescription: "EverythingMac") {
                symbol.isTemplate = true
                button.image = symbol
            } else {
                button.title = "🔍"
            }
            button.toolTip = "EverythingMac 极速搜索"
        }

        let menu = NSMenu()
        let toggleItem = NSMenuItem(title: "显示 / 隐藏搜索窗口", action: #selector(toggleMainWindow), keyEquivalent: "")
        toggleItem.target = self
        menu.addItem(toggleItem)

        let rebuildItem = NSMenuItem(title: "立即重建文件索引", action: #selector(rebuildIndexAction), keyEquivalent: "")
        rebuildItem.target = self
        menu.addItem(rebuildItem)

        let prefsItem = NSMenuItem(title: "偏好设置…", action: #selector(openPreferences), keyEquivalent: ",")
        prefsItem.target = self
        menu.addItem(prefsItem)

        menu.addItem(.separator())

        let quitItem = NSMenuItem(title: "退出 EverythingMac", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        menu.addItem(quitItem)

        item.menu = menu
        self.statusItem = item
    }

    // MARK: - Application Main Menu (Enables standard shortcuts ⌘C/⌘V/⌘A/⌘F/⌘I/⌘U/⌘R/⌘,)

    private func setupMainMenu() {
        let mainMenu = NSMenu()

        // 1. App Menu
        let appMenuItem = NSMenuItem()
        mainMenu.addItem(appMenuItem)
        let appMenu = NSMenu()
        appMenuItem.submenu = appMenu

        appMenu.addItem(withTitle: "关于 EverythingMac", action: #selector(showAboutPanel), keyEquivalent: "")
        appMenu.addItem(.separator())
        let prefs = NSMenuItem(title: "偏好设置…", action: #selector(openPreferences), keyEquivalent: ",")
        prefs.target = self
        appMenu.addItem(prefs)
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "隐藏 EverythingMac", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        appMenu.addItem(withTitle: "退出 EverythingMac", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")

        // 2. File Menu
        let fileMenuItem = NSMenuItem()
        mainMenu.addItem(fileMenuItem)
        let fileMenu = NSMenu(title: "文件")
        fileMenuItem.submenu = fileMenu

        let focusSearch = NSMenuItem(title: "聚焦搜索框", action: #selector(focusSearchAction), keyEquivalent: "f")
        focusSearch.target = self
        fileMenu.addItem(focusSearch)

        let ql = NSMenuItem(title: "快速预览 (Quick Look)", action: #selector(quickLookAction), keyEquivalent: "y")
        ql.target = self
        fileMenu.addItem(ql)

        fileMenu.addItem(.separator())
        fileMenu.addItem(withTitle: "关闭窗口", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")

        // 3. Edit Menu (Crucial so NSTextView inside NSSearchField receives Cut/Copy/Paste/SelectAll!)
        let editMenuItem = NSMenuItem()
        mainMenu.addItem(editMenuItem)
        let editMenu = NSMenu(title: "编辑")
        editMenuItem.submenu = editMenu

        editMenu.addItem(withTitle: "撤销", action: Selector(("undo:")), keyEquivalent: "z")
        editMenu.addItem(withTitle: "重做", action: Selector(("redo:")), keyEquivalent: "Z")
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: "剪切", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "复制", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "粘贴", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "全选", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")

        // 4. Search Menu (Everything classic shortcuts!)
        let searchMenuItem = NSMenuItem()
        mainMenu.addItem(searchMenuItem)
        let searchMenu = NSMenu(title: "搜索")
        searchMenuItem.submenu = searchMenu

        let caseItem = NSMenuItem(title: "区分大小写", action: #selector(toggleCaseAction), keyEquivalent: "i")
        caseItem.target = self
        searchMenu.addItem(caseItem)

        let wwItem = NSMenuItem(title: "全字匹配", action: #selector(toggleWholeWordAction), keyEquivalent: "b")
        wwItem.target = self
        searchMenu.addItem(wwItem)

        let pathItem = NSMenuItem(title: "匹配完整路径", action: #selector(togglePathAction), keyEquivalent: "u")
        pathItem.target = self
        searchMenu.addItem(pathItem)

        let rxItem = NSMenuItem(title: "启用正则表达式", action: #selector(toggleRegexAction), keyEquivalent: "r")
        rxItem.target = self
        searchMenu.addItem(rxItem)

        let hiddenItem = NSMenuItem(title: "显示/隐藏点文件", action: #selector(toggleHiddenAction), keyEquivalent: ".")
        hiddenItem.keyEquivalentModifierMask = [.command, .shift]
        hiddenItem.target = self
        searchMenu.addItem(hiddenItem)

        searchMenu.addItem(.separator())
        for (idx, cat) in FileCategory.allCases.prefix(9).enumerated() {
            let item = NSMenuItem(title: "过滤: \(cat.displayName)", action: #selector(selectCategoryMenuAction(_:)), keyEquivalent: "\(idx + 1)")
            item.tag = Int(cat.rawValue)
            item.target = self
            searchMenu.addItem(item)
        }

        // 5. Index Menu
        let indexMenuItem = NSMenuItem()
        mainMenu.addItem(indexMenuItem)
        let indexMenu = NSMenu(title: "索引")
        indexMenuItem.submenu = indexMenu

        let rebuild = NSMenuItem(title: "重建全部索引", action: #selector(rebuildIndexAction), keyEquivalent: "r")
        rebuild.keyEquivalentModifierMask = [.command, .shift]
        rebuild.target = self
        indexMenu.addItem(rebuild)

        // 6. Window Menu
        let winMenuItem = NSMenuItem()
        mainMenu.addItem(winMenuItem)
        let winMenu = NSMenu(title: "窗口")
        winMenuItem.submenu = winMenu
        winMenu.addItem(withTitle: "最小化", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        winMenu.addItem(withTitle: "缩放", action: #selector(NSWindow.performZoom(_:)), keyEquivalent: "")
        NSApp.windowsMenu = winMenu

        NSApp.mainMenu = mainMenu
    }

    // MARK: - Actions

    @objc private func showAboutPanel() {
        NSApp.orderFrontStandardAboutPanel(options: [
            .applicationName: "EverythingMac",
            .applicationVersion: "v\(EverythingCoreInfo.version)",
            .credits: NSAttributedString(string: "受 Voidtools Everything 启发构建的原生 macOS 毫秒级文件搜索引擎。\n底层基于 getattrlistbulk + 紧凑内存 Arena + FSEvents 实时监听。")
        ])
    }

    @objc private func toggleMainWindow() {
        mainWindowController?.toggleWindowVisibility()
    }

    @objc private func focusSearchAction() {
        mainWindowController?.showAndFocus()
    }

    @objc private func quickLookAction() {
        mainWindowController?.toggleQuickLook()
    }

    @objc private func rebuildIndexAction() {
        indexManager.rebuildIndex()
    }

    @objc private func toggleCaseAction() { mainWindowController?.toggleMatchCase() }
    @objc private func toggleWholeWordAction() { mainWindowController?.toggleWholeWord() }
    @objc private func togglePathAction() { mainWindowController?.toggleMatchPath() }
    @objc private func toggleRegexAction() { mainWindowController?.toggleRegex() }
    @objc private func toggleHiddenAction() { mainWindowController?.toggleHiddenFiles() }

    @objc private func selectCategoryMenuAction(_ sender: NSMenuItem) {
        if let cat = FileCategory(rawValue: UInt8(sender.tag)) {
            mainWindowController?.selectCategory(cat)
        }
    }

    @objc private func openPreferences() {
        if preferencesController == nil {
            let prefs = PreferencesWindowController(indexManager: indexManager)
            prefs.onConfigurationSaved = { [weak self] newCfg in
                GlobalHotKeyCenter.shared.apply(preset: newCfg.hotkeyPreset)
                self?.mainWindowController?.applyConfigurationUpdate(newCfg)
            }
            preferencesController = prefs
        }
        preferencesController?.presentWindow()
    }
}

@main
struct EverythingAppMain {
    private static let appDelegate = EverythingAppDelegate()

    static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.regular)
        app.delegate = appDelegate
        app.run()
    }
}
