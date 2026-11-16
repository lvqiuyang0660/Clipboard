# macOS 客户端设计说明（2026-11-13）

> 状态：已按此实现，代码在 `ClipboardMac/`。本文是决策与协议契约的记录，不是待办清单。

## 1. 目标与范围

把 Windows 版 ClipboardHelper 搬到 macOS，**唯一不可替代的价值是 Mac ↔ Windows 通过已部署的 Go 中继互通**。
因此首发只立这条管道，其余功能按 YAGNI 后置。

已确认的两项输入：
- 范围：与 Windows 互通同步（不是纯本地工具，也不是 1:1 全量移植）。
- 环境：有 Mac、无 Xcode → 交付可编译源码工程，不在 Windows 上编译验证。

服务端 `8.163.124.237:47820` 于 2026-11-13 12:00 部署完成。
首发实现时**服务端与 Windows 客户端均未改动**；当天下午追加「房间最多 4 台」需求后，
三端一起改了（协议本身没变，只补了邀请接口），见第 8 节。

## 2. 技术选型

| 方案 | 结论 |
|---|---|
| **A. CLT + SwiftPM + build.sh** | **采用**。CLT 约 1–3 GB、无需 Apple ID、含 `swiftc`/SwiftPM/`codesign`/`hdiutil`。手写 `Info.plist` + 脚本组装 `.app`，绕开 Xcode IDE 与 `.xcodeproj`。 |
| B. GitHub Actions macOS Runner | 备选，适合分发；调试周期长，不在首发交付（README 给出可直接粘贴的 workflow）。 |
| C. 完整 Xcode 工程 | 否决。40 GB 下载只为菜单栏小工具，且 `.xcodeproj` 无法在 Windows 侧可靠手写。 |

UI 分层：**AppKit 管壳，SwiftUI 管内容**。
`NSStatusItem`（菜单栏）、`NSPanel`（浮层）、`NSEvent`/`CGEvent`（全局热键与模拟 ⌘V）、`NSPasteboard.changeCount` 轮询、
`NSHostingView` 承载 SwiftUI。零 xib、零第三方包、部署目标 macOS 12。

## 3. 协议契约（逐行对齐 Windows 端）

### 3.1 身份
- `deviceId` = 32 位小写 hex（对齐 `Guid.ToString("N")`）；服务端 `sanitizeID` 要求 8–64 位 `[0-9a-f-]`。
- `token` = 64 位小写 hex；服务端要求长度 ≥ 32。
- `os` = `macOS <major>.<minor>.<patch>`；`name` = `Host.current().localizedName`。

### 3.2 加密
```
encKey = SHA256(master || "enc")
macKey = SHA256(master || "mac")
Seal   = IV(16 random) || AES-256-CBC-PKCS7(plain) || HMAC-SHA256(macKey, IV||cipher)(32)
Open   = 先验 MAC（constant-time，Encrypt-then-MAC），再解密
```
- `master` 恰好 32 字节。
- 配对临时密钥：`PBKDF2-HMAC-SHA1(code, "ClipboardHelper-LAN-Pair-v1", 20000, 32)`。
  `.NET Rfc2898DeriveBytes` 默认 PRF 是 **SHA1**；CryptoKit 无 PBKDF2，必须走 `CCKeyDerivationPBKDF`。
- `kCCAlgorithmAES128` 是算法名，密钥长度由 `kCCKeySizeAES256` 决定。

### 3.3 Msg 帧（不是 JSON）
```
Type|key=value|key=value
Add    -> value = Base64(UTF8(value))
AddRaw -> 原样，滤掉 | \r \n
```
- `item` 字段：`id, hash, kind, text(B), app(B), color, created, count, pin, fav, src(B)`；
  图片额外 `w, h, bytes, fmt(B)`。`created` 是 **.NET UTC Ticks**（100ns since 0001-01-01），
  Unix epoch = `621355968000000000` ticks；换算避开大数浮点，整数部分与小数部分分开算。
- `tomb`：`hash, at(Ticks)`。
- `reqimg`：`hash`。`img`：`hash, data(B of Base64(png))` —— 双层 Base64。`imgerr`：`hash, reason`。
- `pairapprove`：`id, name(B), os(B), key(B of Base64(master))` —— key 也是双层 Base64。
- 去重 hash：`"t:" + sha256hex(Normalize(text))`，Normalize = 全角折半角 / 空白归一 / 合并空格 / trim / 小写；
  图片 `"i:" + sha256hex(png)`，小写 hex 对齐 .NET `"x2"`。

### 3.4 HTTP
`/v1/health`、`/v1/room/{open,invite,join,pending,approve,deny,devices,revoke,verify}`、
`/v1/room/invite {roomId,deviceId,token} → {code,expireSec}`（1.0.1 新增，给现有房间再发一个码）、
`/v1/push {roomId,deviceId,token,frames:[base64]}`、
`/v1/pull?...&since=&wait= → {frames:[{seq,data}],next,peerOnline,peerSeenSec,revoked}`、
`/v1/ack {upTo}`。

注意：pull 帧字段名是 **`data`** 不是 `env`；一批 push ≤ 64 条，单帧 ≤ 24 MB；pull 长轮询 `wait ≤ 25`（我们取 5）。
`room_full` / `device_conflict` 来自 HTTP 409；403/404 表示房间失效需清除配对。

### 3.5 配对状态机
1. 第一台 `POST /v1/room/open` → `{roomId, code, expireSec}`，每 2s 轮询 `pending`。
2. 第二台 `POST /v1/room/join {code,...}` → `{roomId, state}`，每 1.5s 查 `GET /v1/room/join` 直到 `approved`。
3. 第一台 `POST /v1/room/approve {target}` 后**首次生成 / 之后复用** master，
   用 **`Cipher(deriveFromCode(code))`** 封 `pairapprove` 帧推出去。
   房间已有设备时必须复用：换密钥会让先加入的设备此后全部解不开（见第 8 节）。
4. 第二台 `GET /v1/pull?since=0&wait=6`，用同一临时 Cipher 解出 master，**把游标停在这一帧的 seq** 并 `ack(seq)`，
   后续历史交给正常同步流程，不跳过。
5. 之后所有帧改用 `Cipher(master)`。

### 3.6 同步循环
`推本地增量（dirty items + tombstones）→ 长轮询拉 → 解密分发 → 更新 seq → ack`。
失败退避 `2 + 3n` 秒、上限 30 秒；`revoked` 或 403 时清除配对但**保留本地历史**。
远端条目合并按 `modified` 较新者胜，`count` 取 max，`pin/fav` 取 OR，接收时 `dirty=false` 防回环。
图片只同步元数据，点「获取」发 `reqimg`，收到 `img` 才落盘。

## 4. macOS 特有约束（Windows 侧没有的坑）

| 坑 | 处理 |
|---|---|
| **ATS 默认拦截明文 HTTP** | `Info.plist` 加 `NSAllowsArbitraryLoads`；内容本身已端到端加密 |
| 全局热键 / 模拟 ⌘V 需要辅助功能权限 | `AXIsProcessTrustedWithOptions` 引导 + 设置页/菜单栏入口 |
| 没有剪贴板变更通知 | `NSPasteboard.changeCount` 0.4s 轮询 |
| 自己写回剪贴板会被当成新内容 | `noteSelfWrite` 记录内容与 2 秒抑制窗口 |
| 粘贴要回到**原来那个应用** | 呼出时记 `frontmostApplication`，粘贴前 `activate` 回去，再写剪贴板 + `CGEvent` 发 ⌘V |
| Mac 截图常见 TIFF | 统一转 PNG 后计算 hash、落盘、外发 |
| ad-hoc 签名被 Gatekeeper 拦 | 右键打开 / `xattr -cr`；正式分发需 Developer ID + 公证 |
| LSUIElement app 不抢焦点 | `NSPanel` 用 `nonactivatingPanel` + `canBecomeKey = true`，兼顾输入与焦点 |

## 5. 错误处理与边界

- 网络错误统一退避，不阻塞 UI；主循环独占 `loopQueue`，配对/测试连通等交互走 `workQueue`，避免被长轮询饿死。
- `cipher` 用 NSLock 保护，两个队列间共享安全。
- 拉取到的帧解密失败直接跳过（可能是别人的帧或旧配对残留），不中断循环。
- 本地保留策略（1000 条 / 90 天）只删本地，不发 tomb，避免两端反复删。
- 疑似密码/验证码内容不落盘、不外发（保守关键词版，可按 Windows 端策略细调）。

## 6. 验收

见 `README.md` 第 5 节五条（第 5 条为 4 台互通）。日志落在 `~/Library/Application Support/ClipboardHelper/clipboardhelper.log`。

**本机是 Windows，没有 `swiftc`，无法做编译验证。** 已完成的静态检查：
`bash -n build.sh` 通过；全部文件 LF；`Info.plist` 经 plistlib 校验；14 个 Swift 文件括号平衡；
协议关键串（PBKDF2 salt/轮数/PRF、帧类型、HTTP 路径、ATS）复核一致。
首次在 Mac 上 `bash build.sh` 的结果，是这条链路唯一还没拿到的证据。

## 7. 后续

日期筛选与按天分组、局域网直连、云盘 WebDAV、完整设置页、Developer ID 签名与公证。
若日后要给服务端开 HTTPS，同步关掉 `NSAllowsArbitraryLoads` 并把客户端 `useHTTPS` 打开即可。

## 8. 房间上限 2 → 4（2026-11-13 追加，v1.0.1）

### 8.1 为什么不是改一个常量

服务端的数据模型本来就是**每台设备一个收件箱**：`handlePush` 遍历 `room.Devices`，
给「除自己外的每台 Approved 设备」各写一份 `<seq>.env`；`readInbox(roomID, deviceID, since)`
只按自己的 deviceId 读；`handleAck` 只删自己那份。所以协议、帧格式、加密全部不用动，
`maxRoomDevices` 改成 4 之后同步链路天然成立。

但「两台」的假设还埋在四处，只改常量会让第 3 台根本进不来、或进来后把老设备搞乱：

| # | 坑 | 处理 |
|---|---|---|
| 1 | `room.Code` 在 approve 后立即作废，而 `/v1/room/open` 永远新建房间；没有「给现有房间再发一个码」的接口 | 新增 `POST /v1/room/invite`：任意已批准设备校验 `authDevice` 后刷新 `room.Code`/`CodeExpire`，满座返回 `room_full`，同时清空旧 `Pendings` |
| 2 | approve 时 `RandomBytes(32)` / `randomBytes(32)` 每次新建 master，第 3 台进来老设备继续用旧密钥 → 全部乱码 | 两端改为**复用已有 master**（Windows 从 `ProtectedData.Unprotect(peer.Key)` 取，Mac 从 `settings.masterKeyBase64` 取），只有首次配对才新建 |
| 3 | 两端主循环在「已配对」后就不再轮询 pending，第 3 台的申请没人看见 | Windows `RelayLoop` 每轮都调 `PollPairingServer`（自带 2s 节流，条件放宽为 owner 或持有邀请码）；Mac `loop()` 在 `isOwner && 有有效邀请码` 时调 `pollInviteRequests`，且**已配对状态下绝不 `clearRoom()`** |
| 4 | `handlePull` 的 `peerOnline`/`peerSeenSec` 在循环里被反复覆盖，多台时只看最后一台 | 改成「任一对端在线即 true」+ `peerSeenSec` 取最小（最近活跃） |

### 8.2 顺带堵住的副作用

Windows `SavePeer()` 会把 `SyncPeers` 清空重建，并把 `LastSyncUtc` 归零 ——
`BuildDelta(DateTime.MinValue)` 会把**整份历史重推**给房间里所有设备，第 3、4 台加入时反复重演，
还容易触发两端来回回推。既然复用 master 后 peer 内容没变，两端在 `hadMaster == true` 时
**跳过重建 peer / 不改写 `peerId`、`peerName`**。行为因此统一为：
**新设备从加入时刻起同步，历史不倒灌**；其他设备不会收到重复批次。

### 8.3 三端改动清单

- **服务端 `server/main.go`**：`version 1.0.1`、`maxRoomDevices = 4`、两处 `room_full` 文案改由 `fmt.Sprintf` 跟随常量、
  新增 `/v1/room/invite` 路由与 handler、`peerOnline` 修复。`handleDevices` 的 `limit` 自动跟随。
  两份源码（`Clipboard/server/main.go` 与打包上传用的 `deploy/clipsync-deploy/main.go`）已同步为**完全一致**——
  漏改部署副本是这次差点踩到的坑，以后改服务端务必两份一起动。
- **Windows**：`SyncServer.cs` 加 `InviteCode*` 属性与 `InviteServerDevice()`、复用 master、跳过重建 peer、
  已配对后继续轮询审批、放宽 `PollPairingServer` 的 owner 限制；`SettingsWindow.cs` 在已配对设备页加邀请码与待确认列表；
  `Sync.cs` 只把局域网模式的「最多 2 台」文案改成明确口径（LAN 仍是一次只连 1 台）。
- **macOS**：`RoomClient.swift` 加 `invite(...)`；`SyncEngine.swift` 加 `invite()` / `pollInviteRequests()`、
  approve 复用 master 并跳过改写 peer；`Views.swift` 已配对卡片里加邀请码、倒计时与待确认列表。

### 8.4 安全与边界

- 邀请接口要求 `authDevice` 通过（已批准设备 + 正确 token），且满座直接拒绝；码仍是 6 位、5 分钟、一次性。
- `pairapprove` 帧用**当前邀请码**派生的临时 Cipher 加密，服务端 push 时也会投给其他已配对设备；
  它们用 `Cipher(master)` 解不开，两端都是「跳过并推进 seq + ack」，不会卡住同步。
- 4 台共用一把 master：任何一台被吊销，其余继续同步、密钥不变。这是共享密钥模型的固有权衡，
  要逐台隔离就得改成每对设备一把密钥，超出本次范围。
- **局域网直连不是房间**，仍是点对点、一次 1 台；云盘方式同理。只有「自建服务器」模式有 4 台口径。
- 已有房间在服务端升级后原样保留，不需要重新配对；`/v1/health` 的 `version` 用来确认部署生效。

