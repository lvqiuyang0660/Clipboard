import Foundation

/// 与 Windows 端 Sync.cs / Msg 完全一致的管道帧：
///   Type|key=value|key=value
///   Add    -> value 做 Base64(UTF8)
///   AddRaw -> 原样，但滤掉 | \r \n
final class Msg {
    let type: String
    private var fields: [(String, String)] = []

    init(_ type: String) {
        self.type = type
    }

    @discardableResult
    func add(_ key: String, _ value: String) -> Msg {
        fields.append((key, b64Encode(value)))
        return self
    }

    @discardableResult
    func addRaw(_ key: String, _ value: String) -> Msg {
        let clean = value
            .replacingOccurrences(of: "|", with: "")
            .replacingOccurrences(of: "\r", with: "")
            .replacingOccurrences(of: "\n", with: "")
        fields.append((key, clean))
        return self
    }

    func raw(_ key: String) -> String {
        fields.first(where: { $0.0 == key })?.1 ?? ""
    }

    func get(_ key: String) -> String {
        b64Decode(raw(key))
    }

    func int(_ key: String, _ fallback: Int) -> Int {
        Int(raw(key)) ?? fallback
    }

    func int64(_ key: String, _ fallback: Int64) -> Int64 {
        Int64(raw(key)) ?? fallback
    }

    func toBytes() -> [UInt8] {
        var text = type
        for (key, value) in fields {
            text += "|\(key)=\(value)"
        }
        return Array(text.utf8)
    }

    static func parse(_ bytes: [UInt8]) -> Msg? {
        guard let text = String(bytes: bytes, encoding: .utf8), !text.isEmpty else { return nil }
        let parts = text.split(separator: "|", omittingEmptySubsequences: false).map(String.init)
        guard let head = parts.first, !head.isEmpty else { return nil }
        let msg = Msg(head)
        for part in parts.dropFirst() {
            guard let eq = part.firstIndex(of: "="), eq > part.startIndex else { continue }
            let key = String(part[part.startIndex..<eq])
            let value = String(part[part.index(after: eq)...])
            msg.fields.append((key, value))
        }
        return msg
    }
}

// MARK: - item / tomb <-> Msg

extension Msg {
    /// 本地条目 -> item 帧（字段顺序与 Windows ItemMsg 一致，便于排查）
    static func item(_ it: ClipItem, deviceName: String) -> Msg {
        let m = Msg("item")
        m.addRaw("id", it.id)
        m.addRaw("hash", it.hash)
        m.addRaw("kind", it.kind)
        m.add("text", it.text ?? "")
        m.add("app", it.app)
        m.addRaw("color", it.appColor)
        m.addRaw("created", String(ticksFromDate(it.created)))
        m.addRaw("count", String(it.count))
        m.addRaw("pin", it.pinned ? "1" : "0")
        m.addRaw("fav", it.favorite ? "1" : "0")
        m.add("src", deviceName)
        if it.isImage {
            m.addRaw("w", String(it.width))
            m.addRaw("h", String(it.height))
            m.addRaw("bytes", String(it.bytes))
            m.add("fmt", it.format)
        }
        return m
    }

    /// item 帧 -> 本地条目（远端来的图片只有元数据，不落图片文件）
    func asClipItem() -> ClipItem? {
        let hash = raw("hash")
        guard !hash.isEmpty else { return nil }
        let isImage = raw("kind") == "image"
        var it = ClipItem()
        it.hash = hash
        it.kind = isImage ? "image" : "text"
        it.text = isImage ? nil : get("text")
        it.app = get("app")
        it.appColor = raw("color")
        it.created = dateFromTicks(int64("created", 0))
        it.modified = Date()
        it.count = max(1, int("count", 1))
        it.pinned = raw("pin") == "1"
        it.favorite = raw("fav") == "1"
        it.sourceDevice = get("src")
        it.remoteId = raw("id")
        if isImage {
            it.width = int("w", 0)
            it.height = int("h", 0)
            it.bytes = int64("bytes", 0)
            it.format = get("fmt").isEmpty ? "png" : get("fmt")
        }
        it.dirty = false               // 防止把收到的条目再回推给对端
        return it
    }

    static func tomb(_ t: Tombstone) -> Msg {
        Msg("tomb").addRaw("hash", t.hash).addRaw("at", String(t.ticks))
    }
}
