import AppKit

/// macOS 没有剪贴板变更通知，标准做法是轮询 NSPasteboard.changeCount。
/// noteSelfWrite 用来抑制「自己写回剪贴板」被当成新内容再记一次。
final class ClipboardMonitor {
    static let shared = ClipboardMonitor()

    private var timer: Timer?
    private var lastChange: Int = NSPasteboard.general.changeCount
    private var suppressText: String?
    private var suppressImageHash: String?
    private var suppressUntil: Date = .distantPast

    func start() {
        lastChange = NSPasteboard.general.changeCount
        let t = Timer(timeInterval: 0.4, repeats: true) { [weak self] _ in
            self?.tick()
        }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    func stop() {
        timer?.invalidate()
        timer = nil
    }

    func noteSelfWrite(text: String?, png: Data?) {
        let pb = NSPasteboard.general
        lastChange = pb.changeCount
        suppressText = text
        suppressImageHash = png.map { imageHash($0) }
        suppressUntil = Date().addingTimeInterval(2.0)
    }

    private func tick() {
        let pb = NSPasteboard.general
        let change = pb.changeCount
        guard change != lastChange else { return }
        lastChange = change

        let app = NSWorkspace.shared.frontmostApplication?.localizedName ?? ""

        if let image = pngFromPasteboard(pb) {
            if Date() < suppressUntil, suppressImageHash == imageHash(image.0) { return }
            onMain { _ = ClipStore.shared.addImage(png: image.0, width: image.1, height: image.2, app: app) }
            return
        }

        if let text = pb.string(forType: .string), !text.isEmpty {
            if Date() < suppressUntil, suppressText == text { return }
            onMain { _ = ClipStore.shared.addText(text, app: app) }
        }
    }

    /// 统一转 PNG：Mac 截图常见 TIFF / PNG，Windows 侧也只认 PNG 字节。
    private func pngFromPasteboard(_ pb: NSPasteboard) -> (Data, Int, Int)? {
        if let data = pb.data(forType: .png),
           let rep = NSBitmapImageRep(data: data) {
            return (data, rep.pixelsWide, rep.pixelsHigh)
        }
        if let tiff = pb.data(forType: .tiff),
           let rep = NSBitmapImageRep(data: tiff),
           let png = rep.representation(using: .png, properties: [:]) {
            return (png, rep.pixelsWide, rep.pixelsHigh)
        }
        return nil
    }
}
