import Foundation

struct PullFrame {
    let seq: Int64
    let data: String
}

struct RoomOpenResult {
    let roomId: String
    let code: String
    let expireSec: Int
    let error: String?
}

struct JoinResult {
    let roomId: String
    let state: String
    let status: Int
    let error: String?
}

struct PullResult {
    let frames: [PullFrame]
    let next: Int64
    let peerOnline: Bool
    let revoked: Bool
    let status: Int
    let error: String?
}

private final class ReplyBox {
    var value = RoomClient.Reply(status: 0, body: Data(), error: "请求未发出")
}

/// 与 Go 中继（server/main.go）的 HTTP 契约。
/// 服务端只存密文，不持有明文与解密密钥。
final class RoomClient {
    struct Reply {
        let status: Int
        let body: Data
        let error: String?
    }

    private let session: URLSession
    private let lock = NSLock()
    private var _baseURL = ""

    var baseURL: String {
        get { lock.lock(); defer { lock.unlock() }; return _baseURL }
        set { lock.lock(); _baseURL = newValue; lock.unlock() }
    }

    init() {
        let config = URLSessionConfiguration.default
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.timeoutIntervalForRequest = 40
        config.timeoutIntervalForResource = 90
        session = URLSession(configuration: config)
    }

    func configure(host: String, port: Int, https: Bool) {
        baseURL = (https ? "https://" : "http://") + host + ":" + String(port)
    }

    // MARK: - 基础

    private func q(_ value: String) -> String {
        value.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? value
    }

    private func object(_ reply: Reply) -> [String: Any]? {
        (try? JSONSerialization.jsonObject(with: reply.body)) as? [String: Any]
    }

    private func int64(_ any: Any?) -> Int64 {
        if let n = any as? NSNumber { return n.int64Value }
        if let i = any as? Int { return Int64(i) }
        if let s = any as? String { return Int64(s) ?? 0 }
        return 0
    }

    private func errorText(_ reply: Reply) -> String? {
        if let e = reply.error { return "连不上服务器：\(e)" }
        if reply.status == 200 || reply.status == 201 { return nil }
        if let o = object(reply), let msg = o["message"] as? String { return msg }
        return "服务器返回 HTTP \(reply.status)"
    }

    func call(_ method: String, _ path: String, json: [String: Any]? = nil,
              timeout: TimeInterval = 12) -> Reply {
        guard let url = URL(string: baseURL + path), !baseURL.isEmpty else {
            return Reply(status: 0, body: Data(), error: "服务器地址无效")
        }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData,
                                 timeoutInterval: timeout)
        request.httpMethod = method
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let json = json {
            request.httpBody = try? JSONSerialization.data(withJSONObject: json, options: [])
        }

        let box = ReplyBox()
        let semaphore = DispatchSemaphore(value: 0)
        session.dataTask(with: request) { data, response, error in
            if let error = error {
                box.value = Reply(status: 0, body: Data(), error: error.localizedDescription)
            } else {
                let code = (response as? HTTPURLResponse)?.statusCode ?? 0
                box.value = Reply(status: code, body: data ?? Data(), error: nil)
            }
            semaphore.signal()
        }.resume()

        if semaphore.wait(timeout: .now() + timeout + 5) != .success {
            return Reply(status: 0, body: Data(), error: "请求超时")
        }
        return box.value
    }

    // MARK: - 健康检查

    func health() -> (Bool, String) {
        let reply = call("GET", "/v1/health", timeout: 9)
        if let e = errorText(reply) { return (false, e) }
        return (true, "连接正常")
    }

    // MARK: - 房间 / 配对

    func openRoom(deviceId: String, name: String, os: String, token: String) -> RoomOpenResult {
        let body: [String: Any] = ["deviceId": deviceId, "name": name, "os": os, "token": token]
        let reply = call("POST", "/v1/room/open", json: body, timeout: 12)
        if let e = errorText(reply) { return RoomOpenResult(roomId: "", code: "", expireSec: 0, error: e) }
        let o = object(reply)
        return RoomOpenResult(
            roomId: o?["roomId"] as? String ?? "",
            code: o?["code"] as? String ?? "",
            expireSec: Int(int64(o?["expireSec"])),
            error: nil
        )
    }

    /// 已配对设备：给现有房间再要一个 6 位邀请码，用来加第 3 / 4 台。
    /// 服务端在 approve 后会把码作废，且 /v1/room/open 只会新建房间，所以加设备必须走这里。
    func invite(roomId: String, deviceId: String, token: String) -> (String, Int, String?) {
        let body: [String: Any] = ["roomId": roomId, "deviceId": deviceId, "token": token]
        let reply = call("POST", "/v1/room/invite", json: body, timeout: 12)
        if let e = errorText(reply) { return ("", 0, e) }
        let o = object(reply)
        return (o?["code"] as? String ?? "", Int(int64(o?["expireSec"])), nil)
    }

    func joinRoom(code: String, deviceId: String, name: String, os: String, token: String) -> JoinResult {
        let body: [String: Any] = ["code": code, "deviceId": deviceId,
                                   "name": name, "os": os, "token": token]
        let reply = call("POST", "/v1/room/join", json: body, timeout: 12)
        let o = object(reply)
        let state = o?["state"] as? String ?? ""
        if reply.status == 404 { return JoinResult(roomId: "", state: "", status: 404, error: "配对码不正确或已过期") }
        if reply.status == 429 { return JoinResult(roomId: "", state: "", status: 429, error: "试错次数太多，请 10 分钟后再试") }
        if reply.status == 409 {
            let code = o?["code"] as? String ?? ""
            let msg = code == "room_full" ? "对方设备已达上限（最多 4 台），需要先移除一台" : "这台设备已经在配对里，请先在另一端移除"
            return JoinResult(roomId: "", state: "", status: 409, error: msg)
        }
        if let e = errorText(reply) { return JoinResult(roomId: "", state: "", status: reply.status, error: e) }
        return JoinResult(roomId: o?["roomId"] as? String ?? "", state: state,
                          status: reply.status, error: nil)
    }

    func joinState(roomId: String, deviceId: String, token: String) -> (String, Int, String?) {
        let path = "/v1/room/join?roomId=\(q(roomId))&deviceId=\(q(deviceId))&token=\(q(token))"
        let reply = call("GET", path, timeout: 9)
        if reply.status == 403 || reply.status == 404 {
            return ("", reply.status, "配对已失效，请重新配对")
        }
        if let e = errorText(reply) { return ("", reply.status, e) }
        let state = object(reply)?["state"] as? String ?? ""
        return (state, reply.status, nil)
    }

    func pending(roomId: String, deviceId: String, token: String) -> ([[String: Any]], Int, String?) {
        let path = "/v1/room/pending?roomId=\(q(roomId))&deviceId=\(q(deviceId))&token=\(q(token))"
        let reply = call("GET", path, timeout: 8)
        if let e = errorText(reply) { return ([], reply.status, e) }
        let list = object(reply)?["pending"] as? [[String: Any]] ?? []
        return (list, reply.status, nil)
    }

    func decide(approve: Bool, roomId: String, deviceId: String, token: String, target: String) -> String? {
        let body: [String: Any] = ["roomId": roomId, "deviceId": deviceId,
                                   "token": token, "target": target]
        let reply = call("POST", approve ? "/v1/room/approve" : "/v1/room/deny",
                         json: body, timeout: 12)
        return errorText(reply)
    }

    func devices(roomId: String, deviceId: String, token: String) -> [[String: Any]] {
        let path = "/v1/room/devices?roomId=\(q(roomId))&deviceId=\(q(deviceId))&token=\(q(token))"
        let reply = call("GET", path, timeout: 8)
        return object(reply)?["devices"] as? [[String: Any]] ?? []
    }

    func revoke(roomId: String, deviceId: String, token: String, target: String) -> String? {
        let body: [String: Any] = ["roomId": roomId, "deviceId": deviceId,
                                   "token": token, "target": target]
        return errorText(call("POST", "/v1/room/revoke", json: body, timeout: 10))
    }

    // MARK: - 密文帧收发

    func push(roomId: String, deviceId: String, token: String, frames: [String]) -> (Int64, String?) {
        let body: [String: Any] = ["roomId": roomId, "deviceId": deviceId,
                                   "token": token, "frames": frames]
        let reply = call("POST", "/v1/push", json: body, timeout: 40)
        if let e = errorText(reply) { return (0, e) }
        return (int64(object(reply)?["seq"]), nil)
    }

    func pull(roomId: String, deviceId: String, token: String, since: Int64, wait: Int) -> PullResult {
        let path = "/v1/pull?roomId=\(q(roomId))&deviceId=\(q(deviceId))&token=\(q(token))"
            + "&since=\(since)&wait=\(wait)"
        let reply = call("GET", path, timeout: TimeInterval(wait) + 10)
        if let e = errorText(reply) {
            return PullResult(frames: [], next: since, peerOnline: false,
                              revoked: false, status: reply.status, error: e)
        }
        guard let o = object(reply) else {
            return PullResult(frames: [], next: since, peerOnline: false,
                              revoked: false, status: reply.status, error: "服务器返回格式异常")
        }
        var frames: [PullFrame] = []
        if let list = o["frames"] as? [[String: Any]] {
            for f in list {
                frames.append(PullFrame(seq: int64(f["seq"]), data: f["data"] as? String ?? ""))
            }
        }
        return PullResult(
            frames: frames,
            next: int64(o["next"]),
            peerOnline: o["peerOnline"] as? Bool ?? false,
            revoked: o["revoked"] as? Bool ?? false,
            status: reply.status,
            error: nil
        )
    }

    func ack(roomId: String, deviceId: String, token: String, upTo: Int64) {
        let body: [String: Any] = ["roomId": roomId, "deviceId": deviceId,
                                   "token": token, "upTo": upTo]
        _ = call("POST", "/v1/ack", json: body, timeout: 8)
    }
}
