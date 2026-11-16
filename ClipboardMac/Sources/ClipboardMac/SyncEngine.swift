import Foundation
import SwiftUI

enum PairPhase: String {
    case unconfigured = "未配置"
    case idle = "未配对"
    case ownerWaiting = "等待对方加入"
    case joining = "等待对方允许"
    case paired = "已配对"
}

private enum SyncError: Error {
    case message(String)
}

/// 同步状态机：
///  未配对 -> 开房间(生成配对码) / 输入配对码加入 -> 允许加入并交换 master -> 已配对
///  已配对 -> 推本地增量 -> 长轮询拉密文帧 -> 解密应用 -> ack 游标
/// 所有帧都用 Cipher(master) 加密；配对阶段临时用 Cipher(deriveFromCode(code))。
final class SyncEngine: ObservableObject {
    static let shared = SyncEngine()

    @Published var phase: PairPhase = .unconfigured
    @Published var statusText: String = "未连接"
    @Published var lastError: String = ""
    @Published var peerOnline: Bool = false
    @Published var pairCode: String = ""
    @Published var codeSecondsLeft: Int = 0
    @Published var pendingRequests: [[String: Any]] = []
    @Published var pairedPeerName: String = ""

    private let client = RoomClient()
    private let loopQueue = DispatchQueue(label: "cn.cliphelper.loop", qos: .utility)
    private let workQueue = DispatchQueue(label: "cn.cliphelper.work", qos: .userInitiated)

    private let stateLock = NSLock()
    private var _cipher: Cipher?
    private var cipher: Cipher? {
        get { stateLock.lock(); defer { stateLock.unlock() }; return _cipher }
        set { stateLock.lock(); _cipher = newValue; stateLock.unlock() }
    }

    private let waiterLock = NSLock()
    private var imageWaiters: [String: (String?) -> Void] = [:]

    private var running = false
    private var failures = 0
    private var nextTry = Date.distantPast
    private var lastPairPoll = Date.distantPast
    private var lastJoinPoll = Date.distantPast

    // MARK: - 生命周期

    func configureFromSettings() {
        let s = onMain { ClipStore.shared.settings }
        applySettings(s)
        start()
    }

    func updateServer(host: String, port: Int, https: Bool) {
        onMain {
            var cur = ClipStore.shared.settings
            cur.serverHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
            cur.serverPort = port
            cur.useHTTPS = https
            ClipStore.shared.settings = cur
            ClipStore.shared.saveSettings()
        }
        let s = onMain { ClipStore.shared.settings }
        applySettings(s)
        start()
    }

    private func applySettings(_ s: Settings) {
        client.configure(host: s.serverHost, port: s.serverPort, https: s.useHTTPS)
        if !s.masterKeyBase64.isEmpty,
           let data = Data(base64Encoded: s.masterKeyBase64), data.count == 32 {
            cipher = Cipher(master: [UInt8](data))
            publish {
                self.phase = .paired
                self.pairedPeerName = s.peerName
                self.pairCode = ""
                self.statusText = "已配对"
            }
        } else if !s.roomId.isEmpty {
            cipher = nil
            publish {
                self.phase = s.isOwner ? .ownerWaiting : .joining
                self.pairCode = s.pairCode
                self.statusText = s.isOwner ? "等待对方加入" : "等待对方允许"
            }
        } else {
            cipher = nil
            publish {
                self.phase = s.serverHost.isEmpty ? .unconfigured : .idle
                self.pairCode = ""
                self.statusText = s.serverHost.isEmpty ? "未配置" : "未配对"
            }
        }
    }

    private func start() {
        guard !running else { return }
        running = true
        loopQueue.async { [weak self] in self?.loop() }
    }

    // MARK: - 主循环（独占 loopQueue，交互操作走 workQueue）

    private func loop() {
        while running {
            autoreleasepool {
                if Date() < self.nextTry {
                    Thread.sleep(forTimeInterval: 0.3)
                    return
                }
                let s = onMain { ClipStore.shared.settings }
                guard !s.serverHost.isEmpty else {
                    Thread.sleep(forTimeInterval: 0.6)
                    return
                }
                self.client.configure(host: s.serverHost, port: s.serverPort, https: s.useHTTPS)

                if self.cipher == nil {
                    self.handleUnpaired(s)
                    Thread.sleep(forTimeInterval: 0.9)
                    return
                }
                if s.paused {
                    self.setStatus("已暂停")
                    Thread.sleep(forTimeInterval: 0.9)
                    return
                }
                // 已配对之后，持有有效邀请码的设备继续接收新设备的加入申请
                if s.isOwner && !s.pairCode.isEmpty && Date() < s.pairCodeExpire {
                    self.pollInviteRequests(s)
                }
                do {
                    try self.relayOnce(s)
                    self.failures = 0
                    self.nextTry = Date()
                } catch SyncError.message(let msg) {
                    self.markFailure(msg)
                } catch {
                    self.markFailure("同步出错：\(error.localizedDescription)")
                }
            }
            Thread.sleep(forTimeInterval: 0.15)
        }
    }

    private func relayOnce(_ s: Settings) throws {
        guard let c = cipher else { return }

        // 1) 推本地增量（一批最多 64 条，服务端硬限制）
        let dirty = onMain { ClipStore.shared.drainDirty() }
        let tombs = onMain { ClipStore.shared.drainTombstones() }
        var frames: [String] = []
        for it in dirty {
            if let f = sealed(Msg.item(it, deviceName: s.deviceName), c) { frames.append(f) }
        }
        for t in tombs {
            if let f = sealed(Msg.tomb(t), c) { frames.append(f) }
        }
        if !frames.isEmpty {
            let (_, err) = client.push(roomId: s.roomId, deviceId: s.deviceId,
                                       token: s.token, frames: Array(frames.prefix(64)))
            if let err = err {
                onMain {
                    ClipStore.shared.restoreDirty(dirty)
                    ClipStore.shared.restoreTombstones(tombs)
                }
                throw SyncError.message(err)
            }
        }

        // 2) 长轮询拉对方密文帧
        let result = client.pull(roomId: s.roomId, deviceId: s.deviceId,
                                 token: s.token, since: s.seq, wait: 5)
        if result.status == 403 || result.revoked {
            handleRevoked(s)
            return
        }
        if let err = result.error { throw SyncError.message(err) }

        var maxSeq = s.seq
        for frame in result.frames {
            if frame.seq > maxSeq { maxSeq = frame.seq }
            guard let raw = Data(base64Encoded: frame.data),
                  let plain = c.open([UInt8](raw)),
                  let msg = Msg.parse(plain) else { continue }
            handle(msg, cipher: c, s: s)
        }
        if result.next > maxSeq { maxSeq = result.next }
        if maxSeq > s.seq {
            let saved = maxSeq
            onMain {
                ClipStore.shared.settings.seq = saved
                ClipStore.shared.saveSettings()
            }
            client.ack(roomId: s.roomId, deviceId: s.deviceId, token: s.token, upTo: maxSeq)
        }

        publish {
            self.peerOnline = result.peerOnline
            self.lastError = ""
            self.statusText = result.peerOnline ? "已同步" : "对方离线"
        }
    }

    private func handle(_ msg: Msg, cipher c: Cipher, s: Settings) {
        switch msg.type {
        case "item":
            if let item = msg.asClipItem() {
                onMain { ClipStore.shared.applyRemote(item) }
            }
        case "tomb":
            let hash = msg.raw("hash")
            let ticks = msg.int64("at", 0)
            onMain { ClipStore.shared.applyTombstone(hash: hash, ticks: ticks) }
        case "reqimg":
            respondImage(hash: msg.raw("hash"), cipher: c, s: s)
        case "img":
            let hash = msg.raw("hash")
            if let png = Data(base64Encoded: msg.get("data")) {
                onMain { ClipStore.shared.saveImage(hash: hash, data: png) }
                resolveImage(hash: hash, error: nil)
            }
        case "imgerr":
            resolveImage(hash: msg.raw("hash"), error: "对方无法提供这张图片")
        default:
            break
        }
    }

    // MARK: - 图片按需获取

    func requestImage(hash: String, completion: @escaping (String?) -> Void) {
        guard let c = cipher else { completion("尚未配对"); return }
        let s = onMain { ClipStore.shared.settings }
        waiterLock.lock()
        imageWaiters[hash] = completion
        waiterLock.unlock()
        workQueue.async {
            self.pushOne(Msg("reqimg").addRaw("hash", hash), c, s)
        }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 25) { [weak self] in
            self?.resolveImage(hash: hash, error: "对方没有返回图片（可能离线或已删除）")
        }
    }

    private func resolveImage(hash: String, error: String?) {
        waiterLock.lock()
        let callback = imageWaiters.removeValue(forKey: hash)
        waiterLock.unlock()
        guard let callback = callback else { return }
        DispatchQueue.main.async { callback(error) }
    }

    private func respondImage(hash: String, cipher c: Cipher, s: Settings) {
        let data = onMain { ClipStore.shared.imageData(hash) }
        guard let png = data else {
            pushOne(Msg("imgerr").addRaw("hash", hash).addRaw("reason", "missing"), c, s)
            return
        }
        guard png.count <= 20 * 1024 * 1024 else {
            pushOne(Msg("imgerr").addRaw("hash", hash).addRaw("reason", "toolarge"), c, s)
            return
        }
        pushOne(Msg("img").addRaw("hash", hash).add("data", png.base64EncodedString()), c, s)
    }

    // MARK: - 配对：建房间 / 邀请 / 审批

    func createRoom(completion: @escaping (String?) -> Void) {
        workQueue.async {
            let s = onMain { ClipStore.shared.settings }
            self.client.configure(host: s.serverHost, port: s.serverPort, https: s.useHTTPS)
            let res = self.client.openRoom(deviceId: s.deviceId, name: s.deviceName,
                                           os: Identity.osText, token: s.token)
            if let err = res.error { self.finish(completion, err); return }
            guard !res.roomId.isEmpty, res.code.count == 6 else {
                self.finish(completion, "服务器返回的数据不完整")
                return
            }
            onMain {
                var cur = ClipStore.shared.settings
                cur.roomId = res.roomId
                cur.pairCode = res.code
                cur.pairCodeExpire = Date().addingTimeInterval(Double(res.expireSec))
                cur.isOwner = true
                cur.seq = 0
                cur.masterKeyBase64 = ""
                cur.peerId = ""
                cur.peerName = ""
                ClipStore.shared.settings = cur
                ClipStore.shared.saveSettings()
            }
            self.cipher = nil
            publish {
                self.phase = .ownerWaiting
                self.pairCode = res.code
                self.pendingRequests = []
                self.statusText = "等待对方加入"
            }
            self.finish(completion, nil)
        }
    }

    /// 已配对后：给现有房间再取一个 6 位邀请码，邀请第 3 / 4 台。
    /// 不重建房间、不换 master、不改 phase；新设备拿到的是房间已有的共享密钥。
    func invite(completion: @escaping (String?) -> Void) {
        workQueue.async {
            let s = onMain { ClipStore.shared.settings }
            guard !s.roomId.isEmpty else {
                self.finish(completion, "这台设备还没有加入房间，请先完成一次配对")
                return
            }
            self.client.configure(host: s.serverHost, port: s.serverPort, https: s.useHTTPS)
            let (code, expireSec, err) = self.client.invite(roomId: s.roomId,
                                                            deviceId: s.deviceId, token: s.token)
            if let err = err { self.finish(completion, err); return }
            guard code.count == 6 else {
                self.finish(completion, "服务器返回的数据不完整")
                return
            }
            onMain {
                var cur = ClipStore.shared.settings
                cur.pairCode = code
                cur.pairCodeExpire = Date().addingTimeInterval(Double(expireSec))
                // 发出邀请的这台负责本次审批；服务端允许任何已批准设备 approve。
                cur.isOwner = true
                ClipStore.shared.settings = cur
                ClipStore.shared.saveSettings()
            }
            publish {
                self.pairCode = code
                self.codeSecondsLeft = expireSec
                self.pendingRequests = []
                self.statusText = "等待新设备加入"
            }
            self.finish(completion, nil)
        }
    }

    /// 允许某个待确认申请：把房间已有的 master 用邀请码派生的临时密钥加密后投递给对方。
    /// 首次配对时还没有 master，才新建一把。
    func approve(deviceId: String, name: String, completion: @escaping (String?) -> Void) {
        workQueue.async {
            let s = onMain { ClipStore.shared.settings }
            if let err = self.client.decide(approve: true, roomId: s.roomId,
                                            deviceId: s.deviceId, token: s.token,
                                            target: deviceId) {
                self.finish(completion, err)
                return
            }
            // 复用房间已有的 master：每加一台都换密钥的话，先加入的设备之后全部解不开。
            let master: [UInt8]
            let hadMaster: Bool
            if let d = Data(base64Encoded: s.masterKeyBase64), d.count == 32 {
                master = [UInt8](d)
                hadMaster = true
            } else {
                master = randomBytes(32)
                hadMaster = false
            }
            let byCode = Cipher(master: deriveFromCode(s.pairCode))
            let msg = Msg("pairapprove")
                .addRaw("id", s.deviceId)
                .add("name", s.deviceName)
                .add("os", Identity.osText)
                .add("key", Data(master).base64EncodedString())
            guard let frame = self.sealed(msg, byCode) else {
                self.finish(completion, "加密配对信息失败")
                return
            }
            let (_, pushErr) = self.client.push(roomId: s.roomId, deviceId: s.deviceId,
                                                token: s.token, frames: [frame])
            if let pushErr = pushErr {
                self.finish(completion, "已允许加入，但密钥没能送到对方：\(pushErr)")
                return
            }
            onMain {
                var cur = ClipStore.shared.settings
                cur.masterKeyBase64 = Data(master).base64EncodedString()
                // 已有 master 时房间只是多了一台，别把显示的对端换成新设备
                if !hadMaster {
                    cur.peerId = deviceId
                    cur.peerName = name
                }
                cur.pairCode = ""
                cur.pairCodeExpire = .distantPast
                ClipStore.shared.settings = cur
                ClipStore.shared.saveSettings()
            }
            self.cipher = Cipher(master: master)
            publish {
                self.phase = .paired
                self.pairCode = ""
                self.pendingRequests = []
                if !hadMaster { self.pairedPeerName = name }
                self.statusText = "已配对"
            }
            logLine("已允许 \(name) 加入，共享密钥交换完成")
            self.finish(completion, nil)
        }
    }

    func deny(deviceId: String) {
        workQueue.async {
            let s = onMain { ClipStore.shared.settings }
            _ = self.client.decide(approve: false, roomId: s.roomId, deviceId: s.deviceId,
                                   token: s.token, target: deviceId)
        }
    }

    // MARK: - 配对：第二台（输入配对码）

    func join(code: String, completion: @escaping (String?) -> Void) {
        workQueue.async {
            let trimmed = code.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed.count == 6 else {
                self.finish(completion, "请输入 6 位配对码")
                return
            }
            let s = onMain { ClipStore.shared.settings }
            self.client.configure(host: s.serverHost, port: s.serverPort, https: s.useHTTPS)
            let res = self.client.joinRoom(code: trimmed, deviceId: s.deviceId,
                                           name: s.deviceName, os: Identity.osText,
                                           token: s.token)
            if let err = res.error { self.finish(completion, err); return }
            guard !res.roomId.isEmpty else {
                self.finish(completion, "服务器返回的数据不完整")
                return
            }
            onMain {
                var cur = ClipStore.shared.settings
                cur.roomId = res.roomId
                cur.pairCode = trimmed
                cur.pairCodeExpire = Date().addingTimeInterval(300)
                cur.isOwner = false
                cur.seq = 0
                cur.masterKeyBase64 = ""
                ClipStore.shared.settings = cur
                ClipStore.shared.saveSettings()
            }
            self.cipher = nil
            publish {
                self.phase = .joining
                self.statusText = "等待对方允许加入…"
            }
            if res.state == "approved" {
                self.fetchPairApproval()
            }
            self.finish(completion, nil)
        }
    }

    /// 已配对之后继续接收新设备的加入申请（邀请第 3 / 4 台）。
    /// 这里绝不 clearRoom：已配对状态下 403/404 只当作这次轮询失败，不能把现有配对清掉。
    private func pollInviteRequests(_ s: Settings) {
        guard Date().timeIntervalSince(lastPairPoll) > 2 else { return }
        lastPairPoll = Date()
        let res = client.pending(roomId: s.roomId, deviceId: s.deviceId, token: s.token)
        guard res.1 == 200, res.2 == nil else { return }
        publish {
            self.pendingRequests = res.0
            self.codeSecondsLeft = max(0, Int(s.pairCodeExpire.timeIntervalSinceNow))
        }
    }

    private func handleUnpaired(_ s: Settings) {
        guard !s.roomId.isEmpty else { return }
        if s.isOwner {
            guard Date().timeIntervalSince(lastPairPoll) > 2 else { return }
            lastPairPoll = Date()
            let res = client.pending(roomId: s.roomId, deviceId: s.deviceId, token: s.token)
            if res.1 == 403 || res.1 == 404 {
                clearRoom()
                setStatus("配对已失效，请重新生成配对码")
                return
            }
            if let err = res.2 { setStatus(err); return }
            publish {
                self.pendingRequests = res.0
                self.codeSecondsLeft = max(0, Int(s.pairCodeExpire.timeIntervalSinceNow))
                self.statusText = res.0.isEmpty ? "等待对方加入" : "有待确认的加入申请"
            }
        } else {
            guard Date().timeIntervalSince(lastJoinPoll) > 1.5 else { return }
            lastJoinPoll = Date()
            let (state, status, err) = client.joinState(roomId: s.roomId,
                                                        deviceId: s.deviceId, token: s.token)
            if status == 403 || status == 404 {
                clearRoom()
                setStatus("配对已失效，请重新输入配对码")
                return
            }
            if let err = err { setStatus(err); return }
            if state == "approved" || state == "paired" {
                fetchPairApproval()
            } else {
                setStatus("等待对方允许加入…")
            }
        }
    }

    /// 第二台：用配对码派生的临时密钥解开 pairapprove 帧，取出 master。
    private func fetchPairApproval() {
        let s = onMain { ClipStore.shared.settings }
        guard !s.pairCode.isEmpty else { return }
        let res = client.pull(roomId: s.roomId, deviceId: s.deviceId,
                              token: s.token, since: 0, wait: 6)
        guard res.error == nil else { return }
        let byCode = Cipher(master: deriveFromCode(s.pairCode))
        for frame in res.frames {
            guard let raw = Data(base64Encoded: frame.data),
                  let plain = byCode.open([UInt8](raw)),
                  let msg = Msg.parse(plain),
                  msg.type == "pairapprove" else { continue }
            guard let keyData = Data(base64Encoded: msg.get("key")),
                  keyData.count == 32 else {
                setStatus("配对确认里的密钥长度不对，请重新配对")
                return
            }
            let peerName = msg.get("name")
            let peerId = msg.raw("id")
            let seq = frame.seq
            onMain {
                var cur = ClipStore.shared.settings
                cur.masterKeyBase64 = keyData.base64EncodedString()
                cur.peerId = peerId.isEmpty ? cur.peerId : peerId
                cur.peerName = peerName
                cur.seq = seq
                cur.pairCode = ""
                cur.pairCodeExpire = .distantPast
                ClipStore.shared.settings = cur
                ClipStore.shared.saveSettings()
            }
            client.ack(roomId: s.roomId, deviceId: s.deviceId, token: s.token, upTo: seq)
            cipher = Cipher(master: [UInt8](keyData))
            publish {
                self.phase = .paired
                self.pairCode = ""
                self.pairedPeerName = peerName
                self.statusText = "已配对"
            }
            logLine("配对完成，拿到共享密钥，游标停在 \(seq)")
            return
        }
        setStatus("对方已允许，密钥还在路上…")
    }

    // MARK: - 断开 / 取消

    func revoke(completion: @escaping (String?) -> Void) {
        workQueue.async {
            let s = onMain { ClipStore.shared.settings }
            if !s.peerId.isEmpty, !s.roomId.isEmpty {
                _ = self.client.revoke(roomId: s.roomId, deviceId: s.deviceId,
                                       token: s.token, target: s.peerId)
            }
            self.clearRoom()
            self.finish(completion, nil)
        }
    }

    func cancelPairing() {
        clearRoom()
    }

    private func handleRevoked(_ s: Settings) {
        clearRoom()
        setStatus("已在服务器上被移出配对")
        logLine("设备被移除，保留本地历史 \(s.deviceName)")
    }

    private func clearRoom() {
        onMain {
            var cur = ClipStore.shared.settings
            cur.roomId = ""
            cur.pairCode = ""
            cur.pairCodeExpire = .distantPast
            cur.masterKeyBase64 = ""
            cur.peerId = ""
            cur.peerName = ""
            cur.seq = 0
            cur.isOwner = false
            ClipStore.shared.settings = cur
            ClipStore.shared.saveSettings()
        }
        cipher = nil
        publish {
            self.phase = .idle
            self.pairCode = ""
            self.pendingRequests = []
            self.pairedPeerName = ""
            self.peerOnline = false
            self.statusText = "未配对"
        }
    }

    // MARK: - 交互

    func testConnection(completion: @escaping (Bool, String) -> Void) {
        workQueue.async {
            let s = onMain { ClipStore.shared.settings }
            self.client.configure(host: s.serverHost, port: s.serverPort, https: s.useHTTPS)
            let (ok, msg) = self.client.health()
            DispatchQueue.main.async { completion(ok, msg) }
        }
    }

    private func markFailure(_ message: String) {
        failures += 1
        nextTry = Date().addingTimeInterval(Double(min(30, 2 + failures * 3)))
        publish {
            self.lastError = message
            self.statusText = "连不上服务器，稍后自动重试"
            self.peerOnline = false
        }
    }

    private func setStatus(_ text: String) {
        publish { self.statusText = text }
    }

    private func sealed(_ msg: Msg, _ c: Cipher) -> String? {
        guard let data = c.seal(msg.toBytes()) else { return nil }
        return Data(data).base64EncodedString()
    }

    private func pushOne(_ msg: Msg, _ c: Cipher, _ s: Settings) {
        guard let frame = sealed(msg, c) else { return }
        _ = client.push(roomId: s.roomId, deviceId: s.deviceId, token: s.token, frames: [frame])
    }

    private func finish(_ completion: @escaping (String?) -> Void, _ error: String?) {
        if let error = error {
            publish { self.lastError = error }
            logLine("操作失败：\(error)")
        }
        DispatchQueue.main.async { completion(error) }
    }
}
