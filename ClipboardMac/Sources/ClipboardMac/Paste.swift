import AppKit
import CoreGraphics

enum Paste {
    /// 把条目写回系统剪贴板，并告知 Monitor 这是自写内容，避免重复入库。
    static func write(_ item: ClipItem) {
        let pb = NSPasteboard.general
        pb.clearContents()
        var text: String?
        var png: Data?

        if item.isImage {
            if let data = ClipStore.shared.imageData(item.hash) {
                pb.setData(data, forType: .png)
                png = data
            }
        } else {
            let value = item.text ?? ""
            pb.setString(value, forType: .string)
            text = value
        }

        ClipboardMonitor.shared.noteSelfWrite(text: text, png: png)
        ClipStore.shared.increment(item.hash)
    }

    /// 模拟 ⌘V，把内容送进当前前台应用的输入框。
    static func sendCommandV() {
        guard let source = CGEventSource(stateID: .hidSystemState) else { return }
        let vKey: CGKeyCode = 9
        let down = CGEvent(keyboardEventSource: source, virtualKey: vKey, keyDown: true)
        down?.flags = .maskCommand
        down?.post(tap: .cghidEventTap)
        let up = CGEvent(keyboardEventSource: source, virtualKey: vKey, keyDown: false)
        up?.flags = .maskCommand
        up?.post(tap: .cghidEventTap)
    }
}
