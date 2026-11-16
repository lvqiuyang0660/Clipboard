# ClipboardHelper · macOS 版

Windows 版剪贴板助手的 macOS 客户端，与同一套 Go 中继（默认 `8.163.124.237:47820`）互通。
端到端加密协议与 Windows 客户端 `src/Sync.cs` / `src/SyncServer.cs` 逐行对齐，**不需要改服务端，也不需要改 Windows 客户端**。

```
ClipboardMac/
├── Package.swift                  SwiftPM 工程，零第三方依赖
├── build.sh                       一键编译 + 组装 .app + ad-hoc 签名
├── Resources/Info.plist           LSUIElement / ATS 例外
└── Sources/ClipboardMac/
    ├── main.swift / AppDelegate.swift       菜单栏、浮层调度、粘贴
    ├── ClipboardMonitor.swift / HotKey.swift / Paste.swift
    ├── OverlayPanel.swift / Views.swift     NSPanel 壳 + SwiftUI 内容
    ├── Models.swift / Store.swift           历史、去重、置顶收藏、图片
    ├── Crypto.swift / Msg.swift             AES-256-CBC + HMAC / 管道帧
    └── RoomClient.swift / SyncEngine.swift  HTTP 契约 / 配对与同步状态机
```

## 1. 环境

- macOS 12 或更新
- **Xcode Command Line Tools**（不需要完整 Xcode、不需要 Apple ID）

```bash
xcode-select --install
xcrun --find swift          # 应输出 /Library/Developer/CommandLineTools/usr/bin/swift
```

若已装过 Xcode 但被删过，可能仍指向旧路径：

```bash
sudo xcode-select --switch /Library/Developer/CommandLineTools
```

把整个 `ClipboardMac/` 目录拷到 Mac（U 盘 / 网盘 / git 均可）。文件已是 LF 行尾；若用 Windows 压缩再传，注意别让编辑器把 `build.sh` 改成 CRLF，否则会报 `bad interpreter`。

## 2. 构建

```bash
cd ClipboardMac
bash build.sh
# 产物：dist/ClipboardHelper.app
```

可选：

```bash
MAKE_DMG=1 bash build.sh        # 额外产出 dist/ClipboardHelper.dmg，方便拷到别的 Mac
UNIVERSAL=1 bash build.sh       # 同时编 arm64 + x86_64（需要 Swift 5.9+）
```

拖进「应用程序」即可。首次打开：

```bash
# 方式一：右键 -> 打开（ad-hoc 签名，Gatekeeper 只提示这一次）
# 方式二：
xattr -cr /Applications/ClipboardHelper.app
```

启动后系统设置里授权：**隐私与安全性 → 辅助功能 → 剪贴板助手**。
全局热键 `⌥V` 和"模拟 ⌘V 粘贴"都需要它，没授权时菜单栏会出现「授权辅助功能…」。

> Info.plist 里的 `NSAllowsArbitraryLoads` 是必需的：macOS 的 ATS 默认拦截明文 HTTP，
> 而自建中继走的是 `http://IP:47820`。内容本身已在客户端 AES-256-CBC + HMAC-SHA256 加密，
> 服务端只存密文；若日后给服务端开了 HTTPS，可关掉这一项。

## 3. 配对

> **房间最多 4 台设备**（服务端 `maxRoomDevices = 4`，版本 1.0.1 起）。
> 服务端给每台设备各建一个收件箱：push 时给除自己外的每台各投一份密文，ack 只删自己那份，
> 所以 4 台可以同时在线互相同步。首次配对仍是「一台生成码、另一台输入」。
> **移除/吊销只断通道，各设备的本地历史都保留。**

两种路径任选，推荐 A（Windows 是已经配好的那一侧）：

| | 第一台（生成 6 位码） | 第二台（输入码） |
|---|---|---|
| **A 推荐** | Windows | Mac |
| B | Mac | Windows |

**路径 A**
1. Mac：菜单栏 → 设置 → 填 `8.163.124.237` / `47820` → 保存地址 → **测试连通**（显示「连接正常」）。
2. Windows：设置 → 同步 → 自建服务器 → 生成配对码。
3. Mac：在「6 位配对码」输入 → **加入**。
4. Windows：在待确认申请里点「允许加入」。
5. Mac 状态变成「已配对」，`pairapprove` 帧送达后自动开始同步。

**路径 B**：Mac 点「生成配对码」，Windows 输入码加入，Mac 在待确认列表点「允许」。

### 3.1 加第 3 / 4 台（服务端必须一起更新）

配对码在 approve 后立刻作废，而 `/v1/room/open` 只会新建房间。所以服务端新增了
`POST /v1/room/invite`：让**任意已配对设备**给现有房间重新发一个 6 位码，不换密钥、不重建房间。

1. 任意一台已配对设备 → **邀请新设备**（Windows 在「服务器上的已配对设备」下方；Mac 在「设备配对」的已配对卡片里）→ 出现新的 6 位码。
2. 新设备填同一个服务器地址 → 输入这 6 位码 → **加入**。
3. 发起邀请的那台在待确认列表点「允许加入」。新设备拿到的就是房间**现有的 master**。
4. 重复 1–3 直到 4 台。满座时服务端返回 `room_full`，先在任一端吊销一台。

几句实话：

- **新设备只从加入时刻起同步**，之前的历史不倒灌。两端在 approve 时都复用 master、不重建 peer，
  否则 Windows 会把 `LastSyncUtc` 归零、把整份历史重推给所有设备并来回回推。
- 4 台共用同一把 master；任何一台被吊销，其余设备继续同步，密钥不变。
- Windows 设置页看得到完整设备列表；Mac 首发版只显示首次配对那台的名字，实际台数以服务端为准。
- 房间是「自建服务器」模式的概念。**局域网直连**仍是点对点、一次只连 1 台，不在本次改动范围内。

## 4. 操作

| 操作 | 快捷键 |
|---|---|
| 呼出 / 收起浮层 | `⌥V`（任意应用中） |
| 上一条 / 下一条 | `↑` / `↓` |
| 粘贴并回到原窗口 | `↵` 或双击条目 |
| 聚焦搜索 | `⌘F` |
| 关闭浮层 | `Esc` |

图片条目只同步元数据，点行上的下载图标才向对端取原图（`reqimg` / `img` 帧）。

## 5. 验收五条

1. Windows 复制一段文字 → Mac 浮层 5 秒内出现（菜单栏状态「已同步」、绿点）。
2. Mac 浮层选中该条 → `↵` → 内容出现在**原来那个应用**的输入框里，且没有被重复记一条。
3. Windows 复制一张截图 → Mac 出现图片条目 → 点下载图标能拿到原图。
4. Mac 断网 30 秒再恢复 → 积压的几条自动补传，不丢也不重复。
5. **多设备**：任一端点「邀请新设备」→ 第 3 台输入码加入并被允许 → 第 4 台照做；
   在任意一台复制文字，另外三台 5 秒内都出现且不重复；`GET /v1/room/devices` 返回 4 台；
   再加第 5 台应被 `room_full` 拒绝。

日志：`~/Library/Application Support/ClipboardHelper/clipboardhelper.log`
历史：`items.json`、图片在 `images/`、设置与配对密钥在 `settings.json`。

## 6. 排错

| 现象 | 先看这里 |
|---|---|
| `xcode-select --install` 后仍找不到 swift | `sudo xcode-select --switch /Library/Developer/CommandLineTools` |
| 编译报 `no such module 'CommonCrypto'` | CLT 不完整，重装；`build.sh` 开头会预检这一项 |
| `⌥V` 没反应 | 辅助功能未授权，或授权后需重启 App |
| 「连不上服务器」 | `curl http://8.163.124.237:47820/v1/health`；确认阿里云防火墙放行 TCP 47820 |
| 配对码输错被限流 | 同 IP 10 分钟内失败 6 次封 10 分钟，等一会儿 |
| 提示 `room_full` | 房间已有 4 台；若只连了 2 台就报满，说明服务端还是旧版，先按第 9 节更新 |
| 「邀请新设备」报 404 | 服务端没有 `/v1/room/invite`，先按第 9 节更新到 1.0.1 |
| 能配上但内容乱码 | 九成是 PBKDF2 的 PRF 用错了：必须是 **HMAC-SHA1**、20000 轮、salt `ClipboardHelper-LAN-Pair-v1` |

## 7. 首发边界

已做：文字/图片历史、去重、置顶收藏、搜索、`⌥V` 浮层、回车粘贴、server 模式配对与互通同步、图片按需、离线补传、断线退避重连、暂停记录。

**未做**（留给下一版）：v1.7 的日期筛选与按天分组、局域网直连、云盘/WebDAV 中转、完整设置页、匿名统计、开机自启向导、Developer ID 签名与公证。

## 8. 不想装 CLT：云端打包

在仓库根加 `.github/workflows/macos.yml`，push 后由 macOS Runner 产出 `.dmg`，本机只需下载：

```yaml
name: build-macos
on: [workflow_dispatch]
jobs:
  build:
    runs-on: macos-14
    steps:
      - uses: actions/checkout@v4
      - run: MAKE_DMG=1 bash build.sh
        working-directory: ClipboardMac
      - uses: actions/upload-artifact@v4
        with:
          name: ClipboardHelper-mac
          path: ClipboardMac/dist/ClipboardHelper.dmg
```

CI 里若要正式分发，还能补 Developer ID 签名 + 公证；ad-hoc 签名只适合自己和同事用。

## 9. 服务端必须一起更新到 1.0.1

客户端的「邀请新设备」会打 `POST /v1/room/invite`，**旧版服务端没有这个路由，会返回 404**。
三端是配套的：服务端放开上限，Windows 和 Mac 客户端才有入口去邀请第 3 / 4 台。
本机是 Windows、没有 Go，按之前的方式在服务器上编译（先备份房间数据，里面只有密文）：

```bash
sudo -i
cd clipsync-deploy        # deploy/clipsync-deploy/，打包上传用的那份 main.go
cp -a /var/lib/clipsync /var/lib/clipsync.bak.$(date +%Y%m%d%H%M)   # 保护现有房间
# server/ 下没有 go.mod，用 GO111MODULE=off 单文件编译；若服务器上有 go.mod 可去掉这一项
GO111MODULE=off CGO_ENABLED=0 GOOS=linux GOARCH=amd64 \
  go build -trimpath -ldflags "-s -w" -o clipsync-server.new main.go
chmod +x clipsync-server.new
systemctl stop clipsync
mv clipsync-server.new /usr/local/bin/clipsync-server
systemctl start clipsync
curl -s http://127.0.0.1:47820/v1/health        # "version":"1.0.1" 才算生效
journalctl -u clipsync -n 20 --no-pager
```

要点：

- 服务端源码有**两份**：`Clipboard/server/main.go` 与打包上传用的 `deploy/clipsync-deploy/main.go`，
  本次已同步成完全一致；以后改服务端记得两份一起改，否则部署上去还是旧逻辑。
- `version` 是服务端自身版本（1.0.1），与客户端的 `AppVersion`（1.1.0）不是一回事。
- **已经配好对的房间原样保留**，只是上限从 2 变 4，不需要重新配对、密钥也不变。
- `/v1/room/devices` 的 `limit` 字段会跟着返回 4；`room_full` 文案也由常量生成。
- 回滚：把备份的二进制换回去再 `systemctl restart clipsync` 即可，房间数据没被改动。
- 客户端没更新的那台仍能正常同步（老流程不受影响），但**它不能发起邀请**。

