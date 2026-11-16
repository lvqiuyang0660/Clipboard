import SwiftUI
import AppKit

final class AppState: ObservableObject {
    @Published var searchText = ""
    @Published var selectionIndex = 0
    @Published var showSettings = false
    @Published var focusSearchTick = 0
    @Published var toast: String?
}

func filteredItems(_ items: [ClipItem], _ query: String) -> [ClipItem] {
    let sorted = items.sorted { a, b in
        if a.pinned != b.pinned { return a.pinned }
        return a.created > b.created
    }
    let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    guard !q.isEmpty else { return sorted }
    return sorted.filter {
        ($0.text ?? "").lowercased().contains(q) || $0.app.lowercased().contains(q)
    }
}

// MARK: - 根容器

struct RootView: View {
    @EnvironmentObject var store: ClipStore
    @EnvironmentObject var sync: SyncEngine
    @EnvironmentObject var state: AppState

    var body: some View {
        VStack(spacing: 0) {
            if state.showSettings {
                SettingsView()
            } else {
                MainContent()
            }
        }
        .frame(width: 720, height: 520)
        .background(.regularMaterial)
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .stroke(Color.primary.opacity(0.10), lineWidth: 1)
        )
    }
}

// MARK: - 主界面

struct MainContent: View {
    @EnvironmentObject var store: ClipStore
    @EnvironmentObject var sync: SyncEngine
    @EnvironmentObject var state: AppState
    @FocusState private var searchFocused: Bool

    private var list: [ClipItem] { filteredItems(store.items, state.searchText) }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.secondary)
                TextField("搜索", text: $state.searchText)
                    .textFieldStyle(.plain)
                    .font(.system(size: 15))
                    .focused($searchFocused)
                    .onChange(of: state.searchText) { _ in state.selectionIndex = 0 }
                if !state.searchText.isEmpty {
                    Button {
                        state.searchText = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .help("清空")
                }
                Button {
                    state.showSettings = true
                } label: {
                    Image(systemName: "gearshape")
                }
                .buttonStyle(.plain)
                .help("设置")
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 13)
            .onChange(of: state.focusSearchTick) { _ in searchFocused = true }
            .onAppear { searchFocused = true }

            Divider()

            if list.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "clipboard")
                        .font(.system(size: 30))
                        .foregroundStyle(.tertiary)
                    Text(state.searchText.isEmpty ? "还没有记录" : "没有匹配的内容")
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(spacing: 2) {
                            ForEach(Array(list.indices), id: \.self) { index in
                                let item = list[index]
                                ItemRow(item: item, selected: index == state.selectionIndex)
                                    .id(item.id)
                                    .onTapGesture { state.selectionIndex = index }
                                    .onTapGesture(count: 2) {
                                        state.selectionIndex = index
                                        NotificationCenter.default.post(name: .pasteRequested, object: nil)
                                    }
                            }
                        }
                        .padding(.vertical, 6)
                        .padding(.horizontal, 8)
                    }
                    .onChange(of: state.selectionIndex) { idx in
                        guard list.indices.contains(idx) else { return }
                        proxy.scrollTo(list[idx].id, anchor: .center)
                    }
                }
            }

            Divider()

            HStack(spacing: 8) {
                Circle()
                    .fill(sync.peerOnline ? Color.green : Color.secondary.opacity(0.45))
                    .frame(width: 6, height: 6)
                Text(sync.statusText)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                if let toast = state.toast {
                    Text(toast)
                        .font(.caption)
                        .foregroundStyle(.orange)
                        .lineLimit(1)
                }
                Spacer()
                Text("↵ 粘贴")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                Text("esc 关闭")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 9)
        }
    }
}

struct ItemRow: View {
    @EnvironmentObject var store: ClipStore
    @EnvironmentObject var sync: SyncEngine
    @EnvironmentObject var state: AppState
    let item: ClipItem
    let selected: Bool

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: item.isImage ? "photo" : "doc.text")
                .frame(width: 18)
                .foregroundStyle(.secondary)

            VStack(alignment: .leading, spacing: 3) {
                Text(item.title)
                    .font(.system(size: 13))
                    .lineLimit(1)
                HStack(spacing: 8) {
                    if !item.sourceDevice.isEmpty {
                        Text(item.sourceDevice).lineLimit(1)
                    }
                    Text(item.created, style: .relative)
                    if item.count > 1 { Text("×\(item.count)") }
                }
                .font(.caption2)
                .foregroundStyle(.tertiary)
            }

            Spacer(minLength: 6)

            if item.isImage && !store.hasLocalImage(item.hash) {
                Button {
                    state.toast = "正在获取图片…"
                    sync.requestImage(hash: item.hash) { error in
                        state.toast = error
                    }
                } label: {
                    Image(systemName: "arrow.down.circle")
                }
                .buttonStyle(.plain)
                .help("获取原图")
            }
            Button {
                store.toggleFavorite(item.hash)
            } label: {
                Image(systemName: item.favorite ? "star.fill" : "star")
                    .foregroundStyle(item.favorite ? .yellow : .secondary)
            }
            .buttonStyle(.plain)
            .help("收藏")
            Button {
                store.togglePin(item.hash)
            } label: {
                Image(systemName: item.pinned ? "pin.fill" : "pin")
                    .foregroundStyle(item.pinned ? .orange : .secondary)
            }
            .buttonStyle(.plain)
            .help("置顶")
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(
            RoundedRectangle(cornerRadius: 7)
                .fill(selected ? Color.accentColor.opacity(0.14) : Color.clear)
        )
        .contentShape(Rectangle())
    }
}

// MARK: - 设置 / 配对

struct SettingsView: View {
    @EnvironmentObject var store: ClipStore
    @EnvironmentObject var sync: SyncEngine
    @EnvironmentObject var state: AppState

    @State private var host: String = ""
    @State private var port: String = "47820"
    @State private var https: Bool = false
    @State private var codeInput: String = ""
    @State private var testResult: String = ""
    @State private var busy: Bool = false
    @State private var revokeConfirm: Bool = false

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Button {
                    state.showSettings = false
                } label: {
                    Image(systemName: "chevron.left")
                }
                .buttonStyle(.plain)
                .help("返回")
                Text("设置").font(.headline)
                Spacer()
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 12)

            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    serverSection
                    Divider()
                    pairingSection
                    Divider()
                    generalSection
                }
                .padding(18)
            }
        }
        .onAppear(perform: loadSettings)
        .alert("移除配对？", isPresented: $revokeConfirm) {
            Button("取消", role: .cancel) {}
            Button("移除", role: .destructive) {
                busy = true
                sync.revoke { _ in busy = false }
            }
        } message: {
            Text("各设备的本地历史都会保留，移除后需要重新配对才能继续同步。")
        }
    }

    private func loadSettings() {
        let s = store.settings
        host = s.serverHost
        port = String(s.serverPort)
        https = s.useHTTPS
    }

    private var serverSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("服务器").font(.subheadline.weight(.semibold))
            HStack(spacing: 8) {
                TextField("8.163.124.237", text: $host)
                    .textFieldStyle(.roundedBorder)
                TextField("47820", text: $port)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 78)
                Toggle("HTTPS", isOn: $https)
                    .toggleStyle(.checkbox)
            }
            HStack(spacing: 10) {
                Button("保存地址") {
                    sync.updateServer(host: host, port: Int(port) ?? 47820, https: https)
                    testResult = "已保存"
                }
                Button("测试连通") {
                    busy = true
                    sync.testConnection { ok, message in
                        busy = false
                        testResult = ok ? "连接正常" : message
                    }
                }
                .disabled(host.isEmpty)
                if !testResult.isEmpty {
                    Text(testResult)
                        .font(.caption)
                        .foregroundStyle(testResult == "连接正常" || testResult == "已保存" ? .green : .orange)
                        .lineLimit(1)
                }
            }
        }
    }

    @ViewBuilder
    private var pairingSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("设备配对").font(.subheadline.weight(.semibold))
                Spacer()
                Text(sync.phase.rawValue)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            switch sync.phase {
            case .paired:
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                        Text(sync.pairedPeerName.isEmpty ? store.settings.peerName : sync.pairedPeerName)
                        Spacer()
                        Button("移除配对", role: .destructive) { revokeConfirm = true }
                    }
                    if !sync.pairCode.isEmpty {
                        HStack(spacing: 12) {
                            Text("邀请码").font(.caption).foregroundStyle(.secondary)
                            Text(sync.pairCode)
                                .font(.system(size: 22, weight: .medium, design: .monospaced))
                            Text("\(sync.codeSecondsLeft)s")
                                .font(.caption).foregroundStyle(.secondary)
                            Spacer()
                        }
                    }
                    HStack(spacing: 10) {
                        Button(sync.pairCode.isEmpty ? "邀请新设备" : "换一个邀请码") {
                            busy = true
                            sync.invite { error in
                                busy = false
                                if let error = error { testResult = error }
                            }
                        }
                        .disabled(busy || host.isEmpty)
                        Text("房间最多 4 台设备").font(.caption).foregroundStyle(.tertiary)
                    }
                    if !sync.pendingRequests.isEmpty {
                        ForEach(Array(sync.pendingRequests.indices), id: \.self) { i in
                            let request = sync.pendingRequests[i]
                            let deviceId = request["deviceId"] as? String ?? ""
                            let name = request["name"] as? String ?? "另一台设备"
                            HStack {
                                Text("请求加入：\(name)")
                                Spacer()
                                Button("拒绝") { sync.deny(deviceId: deviceId) }
                                Button("允许") {
                                    busy = true
                                    sync.approve(deviceId: deviceId, name: name) { _ in busy = false }
                                }
                            }
                        }
                    }
                }
            case .ownerWaiting:
                HStack(spacing: 14) {
                    Text(sync.pairCode)
                        .font(.system(size: 28, weight: .medium, design: .monospaced))
                    Text("\(sync.codeSecondsLeft)s")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("取消") { sync.cancelPairing() }
                }
                if !sync.pendingRequests.isEmpty {
                    ForEach(Array(sync.pendingRequests.indices), id: \.self) { i in
                        let request = sync.pendingRequests[i]
                        let deviceId = request["deviceId"] as? String ?? ""
                        let name = request["name"] as? String ?? "另一台设备"
                        HStack {
                            Text(name)
                            Spacer()
                            Button("拒绝") { sync.deny(deviceId: deviceId) }
                            Button("允许") {
                                busy = true
                                sync.approve(deviceId: deviceId, name: name) { _ in busy = false }
                            }
                        }
                    }
                }
            case .joining:
                HStack {
                    ProgressView().controlSize(.small)
                    Text("等待对方允许加入…").foregroundStyle(.secondary)
                    Spacer()
                    Button("取消") { sync.cancelPairing() }
                }
            case .idle, .unconfigured:
                HStack(spacing: 8) {
                    TextField("6 位配对码", text: $codeInput)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 160)
                    Button("加入") {
                        busy = true
                        sync.join(code: codeInput) { error in
                            busy = false
                            if let error = error { testResult = error }
                        }
                    }
                    .disabled(codeInput.count != 6 || host.isEmpty)
                }
                HStack {
                    Button("生成配对码") {
                        busy = true
                        sync.createRoom { error in
                            busy = false
                            if let error = error { testResult = error }
                        }
                    }
                    .disabled(host.isEmpty)
                    Text("房间最多 4 台设备")
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                }
            }

            if !sync.lastError.isEmpty {
                Text(sync.lastError)
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
        }
    }

    private var generalSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("常规").font(.subheadline.weight(.semibold))
            Toggle("暂停记录", isOn: Binding(
                get: { store.settings.paused },
                set: { value in
                    store.settings.paused = value
                    store.saveSettings()
                }
            ))
            Toggle("重复内容去重", isOn: Binding(
                get: { store.settings.dedup },
                set: { value in
                    store.settings.dedup = value
                    store.saveSettings()
                }
            ))
            HStack {
                Image(systemName: HotKey.isTrusted ? "checkmark.circle.fill" : "exclamationmark.triangle")
                    .foregroundStyle(HotKey.isTrusted ? .green : .orange)
                Text(HotKey.isTrusted ? "辅助功能已授权" : "辅助功能未授权")
                    .font(.caption)
                Spacer()
                if !HotKey.isTrusted {
                    Button("授权") { HotKey.requestTrust() }
                }
            }
        }
    }
}

extension Notification.Name {
    static let pasteRequested = Notification.Name("cn.cliphelper.pasteRequested")
}
