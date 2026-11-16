import AppKit
import SwiftUI

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var statusItem: NSStatusItem!
    private var panel: OverlayPanel!
    private let state = AppState()
    private let store = ClipStore.shared
    private let sync = SyncEngine.shared
    private var previousApp: NSRunningApplication?

    func applicationDidFinishLaunching(_ notification: Notification) {
        setupStatusItem()

        let root = RootView()
            .environmentObject(state)
            .environmentObject(store)
            .environmentObject(sync)
        panel = OverlayPanel(rootView: root)

        setupHotKey()
        NotificationCenter.default.addObserver(
            self, selector: #selector(pasteFromNotification),
            name: .pasteRequested, object: nil
        )

        ClipboardMonitor.shared.start()
        sync.configureFromSettings()

        if !HotKey.isTrusted {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                HotKey.requestTrust()
            }
        }
        logLine("启动完成，快捷键 ⌥V")
    }

    func applicationWillTerminate(_ notification: Notification) {
        ClipboardMonitor.shared.stop()
        HotKey.shared.stop()
    }

    // MARK: - 菜单栏

    private func setupStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = statusItem.button {
            button.image = NSImage(systemSymbolName: "clipboard",
                                   accessibilityDescription: "剪贴板助手")
        }
        let menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu
        rebuildMenu(menu)
    }

    func menuWillOpen(_ menu: NSMenu) {
        rebuildMenu(menu)
    }

    private func rebuildMenu(_ menu: NSMenu) {
        menu.removeAllItems()
        menu.addItem(item("打开剪贴板  ⌥V", #selector(togglePanel)))
        menu.addItem(item(store.settings.paused ? "继续记录" : "暂停记录", #selector(togglePause)))
        menu.addItem(.separator())

        let status = NSMenuItem(title: sync.statusText, action: nil, keyEquivalent: "")
        status.isEnabled = false
        menu.addItem(status)

        if !HotKey.isTrusted {
            menu.addItem(item("授权辅助功能…", #selector(requestTrust)))
        }
        menu.addItem(.separator())
        menu.addItem(item("设置…", #selector(openSettings)))
        menu.addItem(item("退出", #selector(quit), "q"))
    }

    private func item(_ title: String, _ action: Selector, _ key: String = "") -> NSMenuItem {
        let menuItem = NSMenuItem(title: title, action: action, keyEquivalent: key)
        menuItem.target = self
        return menuItem
    }

    @objc private func togglePause() {
        store.settings.paused.toggle()
        store.saveSettings()
    }

    @objc private func requestTrust() {
        HotKey.requestTrust()
    }

    @objc private func quit() {
        NSApp.terminate(nil)
    }

    @objc private func openSettings() {
        state.showSettings = true
        if !panel.isVisible { presentPanel() }
    }

    @objc private func togglePanel() {
        if panel.isVisible {
            panel.dismiss()
            return
        }
        state.showSettings = false
        presentPanel()
    }

    private func presentPanel() {
        previousApp = NSWorkspace.shared.frontmostApplication
        state.searchText = ""
        state.selectionIndex = 0
        state.toast = nil
        panel.showCentered()
    }

    // MARK: - 快捷键

    private func setupHotKey() {
        let hotKey = HotKey.shared
        hotKey.onToggle = { [weak self] in self?.togglePanel() }
        hotKey.onEscape = { [weak self] in
            guard let self = self else { return }
            if self.state.showSettings {
                self.state.showSettings = false
            } else {
                self.panel.dismiss()
            }
        }
        hotKey.onEnter = { [weak self] in
            guard let self = self, !self.state.showSettings else { return }
            self.pasteSelected()
        }
        hotKey.onArrow = { [weak self] delta in
            guard let self = self, !self.state.showSettings else { return }
            let count = filteredItems(self.store.items, self.state.searchText).count
            guard count > 0 else { return }
            self.state.selectionIndex = max(0, min(count - 1, self.state.selectionIndex + delta))
        }
        hotKey.onSearch = { [weak self] in
            guard let self = self else { return }
            self.state.showSettings = false
            self.state.focusSearchTick += 1
        }
        hotKey.start()
    }

    // MARK: - 粘贴

    @objc private func pasteFromNotification() {
        pasteSelected()
    }

    private func pasteSelected() {
        let list = filteredItems(store.items, state.searchText)
        guard list.indices.contains(state.selectionIndex) else { return }
        let item = list[state.selectionIndex]

        if item.isImage && !store.hasLocalImage(item.hash) {
            state.toast = "正在获取图片…"
            sync.requestImage(hash: item.hash) { [weak self] error in
                guard let self = self else { return }
                self.state.toast = error
                if error == nil { self.performPaste(item) }
            }
            return
        }
        performPaste(item)
    }

    /// 先关浮层、把前台应用切回去，再写剪贴板并模拟 ⌘V。
    private func performPaste(_ item: ClipItem) {
        panel.dismiss()
        let target = previousApp
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.10) {
            target?.activate(options: [.activateIgnoringOtherApps])
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) {
                Paste.write(item)
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.06) {
                    Paste.sendCommandV()
                }
            }
        }
    }
}
