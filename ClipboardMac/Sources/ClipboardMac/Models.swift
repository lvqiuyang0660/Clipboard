import Foundation

// MARK: - 本地条目

struct ClipItem: Codable, Identifiable, Equatable {
    var id: String = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
    var hash: String = ""
    var kind: String = "text"               // "text" | "image"
    var text: String? = nil
    var app: String = ""
    var appColor: String = ""
    var created: Date = Date()
    var modified: Date = Date()
    var count: Int = 1
    var pinned: Bool = false
    var favorite: Bool = false
    var sourceDevice: String = ""
    var remoteId: String = ""
    var width: Int = 0
    var height: Int = 0
    var bytes: Int64 = 0
    var format: String = "png"
    var sensitive: Bool = false
    var dirty: Bool = true                  // 待推送给对端

    var isImage: Bool { kind == "image" }

    var title: String {
        if isImage { return "图片 · \(width)×\(height)" }
        let t = (text ?? "").replacingOccurrences(of: "\n", with: " ")
        return t.isEmpty ? "（空）" : String(t.prefix(160))
    }

    static func == (lhs: ClipItem, rhs: ClipItem) -> Bool { lhs.id == rhs.id }
}

// MARK: - 设置 / 身份

struct Settings: Codable {
    var serverHost: String = ""
    var serverPort: Int = 47820
    var useHTTPS: Bool = false

    var deviceId: String = ""               // 32 位小写 hex，服务端要求 8-64 位 [0-9a-f-]
    var deviceName: String = ""
    var token: String = ""                  // 64 位小写 hex

    var roomId: String = ""
    var pairCode: String = ""               // 6 位配对码（仅配对阶段使用）
    var pairCodeExpire: Date = Date.distantPast
    var isOwner: Bool = false               // 是否是开房间、生成配对码的那一台
    var peerId: String = ""
    var peerName: String = ""
    var masterKeyBase64: String = ""        // 32 字节共享密钥
    var seq: Int64 = 0                      // pull 游标

    var paused: Bool = false
    var dedup: Bool = true
    var retentionDays: Int = 90
    var maxItems: Int = 1000
}

enum Identity {
    static func ensure(_ settings: inout Settings) {
        if settings.deviceId.isEmpty { settings.deviceId = randomHex(16) }
        if settings.deviceName.isEmpty {
            settings.deviceName = Host.current().localizedName ?? "Mac"
        }
        if settings.token.isEmpty { settings.token = randomHex(32) }
    }

    static var osText: String {
        let v = ProcessInfo.processInfo.operatingSystemVersion
        return "macOS \(v.majorVersion).\(v.minorVersion).\(v.patchVersion)"
    }
}

// MARK: - 墓碑：本地删除要通知对端

struct Tombstone: Codable {
    var hash: String
    var ticks: Int64
}
