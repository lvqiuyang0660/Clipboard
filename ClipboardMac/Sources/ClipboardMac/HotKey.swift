import AppKit
import ApplicationServices

/// 全局快捷键默认 ⌥V（对齐 Windows 版 Alt+V）。
/// 全局监听与模拟粘贴都需要「辅助功能」授权，这是 macOS 的硬性要求。
final class HotKey {
    static let shared = HotKey()

    private var globalMonitor: Any?
    private var localMonitor: Any?

    var onToggle: (() -> Void)?
    var onEscape: (() -> Void)?
    var onEnter: (() -> Void)?
    var onArrow: ((Int) -> Void)?
    var onSearch: (() -> Void)?

    static var isTrusted: Bool { AXIsProcessTrusted() }

    static func requestTrust() {
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(options)
    }

    static func openPrivacyPane() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    func start() {
        globalMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self = self else { return }
            if self.isToggle(event) {
                DispatchQueue.main.async { self.onToggle?() }
            }
        }

        localMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self = self else { return event }
            return self.handleLocal(event) ? nil : event
        }
    }

    func stop() {
        if let g = globalMonitor { NSEvent.removeMonitor(g) }
        if let l = localMonitor { NSEvent.removeMonitor(l) }
        globalMonitor = nil
        localMonitor = nil
    }

    private func isToggle(_ event: NSEvent) -> Bool {
        let mods = event.modifierFlags.intersection([.option, .command, .control, .shift])
        return mods == .option && (event.charactersIgnoringModifiers ?? "").lowercased() == "v"
    }

    /// 返回 true 表示事件已被消费（不再传给输入框）。
    private func handleLocal(_ event: NSEvent) -> Bool {
        switch event.keyCode {
        case 53:                                   // Esc
            onEscape?()
            return true
        case 36, 76:                              // Return / Enter
            onEnter?()
            return true
        case 125:                                  // ↓
            onArrow?(1)
            return true
        case 126:                                  // ↑
            onArrow?(-1)
            return true
        case 3 where event.modifierFlags.contains(.command):   // ⌘F
            onSearch?()
            return true
        default:
            if isToggle(event) {
                onToggle?()
                return true
            }
            return false
        }
    }
}
