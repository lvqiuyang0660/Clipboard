import Foundation
import SwiftUI

/// 本地历史库。纯 JSON 落盘 + 图片单独存 PNG，零第三方依赖。
/// 所有变更方法由主线程调用（同步引擎通过 onMain 进入），@Published 才能正确驱动界面。
final class ClipStore: ObservableObject {
    static let shared = ClipStore()

    @Published private(set) var items: [ClipItem] = []
    @Published var settings: Settings = Settings()
    @Published private(set) var tombstones: [Tombstone] = []
    @Published var lastLocalHash: String = ""

    private init() {
        if let data = try? Data(contentsOf: AppPaths.settingsFile),
           let loaded = try? JSONDecoder().decode(Settings.self, from: data) {
            settings = loaded
        }
        var s = settings
        Identity.ensure(&s)
        settings = s
        saveSettings()

        if let data = try? Data(contentsOf: AppPaths.itemsFile),
           let loaded = try? JSONDecoder().decode([ClipItem].self, from: data) {
            items = loaded
        }
        logLine("历史库就绪，共 \(items.count) 条，设备 \(settings.deviceId)")
    }

    // MARK: - 落盘

    func saveSettings() {
        let snapshot = settings
        DispatchQueue.global(qos: .utility).async {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            do {
                try encoder.encode(snapshot).write(to: AppPaths.settingsFile, options: .atomic)
            } catch {
                logLine("保存设置失败: \(error)")
            }
        }
    }

    private func saveItems() {
        let snapshot = items
        DispatchQueue.global(qos: .utility).async {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            do {
                try encoder.encode(snapshot).write(to: AppPaths.itemsFile, options: .atomic)
            } catch {
                logLine("保存历史失败: \(error)")
            }
        }
    }

    private func saveTombstones() {
        let snapshot = tombstones
        DispatchQueue.global(qos: .utility).async {
            let encoder = JSONEncoder()
            do {
                try encoder.encode(snapshot).write(to: AppPaths.base.appendingPathComponent("tombstones.json"), options: .atomic)
            } catch {
                logLine("保存墓碑失败: \(error)")
            }
        }
    }

    // MARK: - 本地记录

    @discardableResult
    func addText(_ text: String, app: String) -> ClipItem? {
        if settings.paused { return nil }
        if looksSensitive(text) { return nil }
        let norm = normalizeText(text)
        if norm.isEmpty { return nil }
        let hash = textHash(text)
        if hash == lastLocalHash { return nil }

        if settings.dedup, let idx = items.firstIndex(where: { $0.hash == hash }) {
            var existing = items[idx]
            if Date().timeIntervalSince(existing.created) < 1.2 { return existing }
            existing.created = Date()
            existing.modified = Date()
            existing.count += 1
            existing.app = app
            existing.dirty = true
            items.remove(at: idx)
            items.insert(existing, at: 0)
        } else {
            var it = ClipItem()
            it.hash = hash
            it.kind = "text"
            it.text = text
            it.app = app
            it.count = 1
            it.sourceDevice = settings.deviceName
            it.dirty = true
            items.insert(it, at: 0)
        }
        lastLocalHash = hash
        enforce()
        saveItems()
        return items.first
    }

    @discardableResult
    func addImage(png: Data, width: Int, height: Int, app: String) -> ClipItem? {
        if settings.paused { return nil }
        let hash = imageHash(png)
        if hash == lastLocalHash { return nil }
        saveImage(hash: hash, data: png)

        if settings.dedup, let idx = items.firstIndex(where: { $0.hash == hash }) {
            var existing = items[idx]
            if Date().timeIntervalSince(existing.created) < 1.2 { return existing }
            existing.created = Date()
            existing.modified = Date()
            existing.count += 1
            existing.dirty = true
            items.remove(at: idx)
            items.insert(existing, at: 0)
        } else {
            var it = ClipItem()
            it.hash = hash
            it.kind = "image"
            it.width = width
            it.height = height
            it.bytes = Int64(png.count)
            it.format = "png"
            it.app = app
            it.sourceDevice = settings.deviceName
            it.dirty = true
            items.insert(it, at: 0)
        }
        lastLocalHash = hash
        enforce()
        saveItems()
        return items.first
    }

    // MARK: - 远端合并

    func applyRemote(_ remote: ClipItem) {
        if let idx = items.firstIndex(where: { $0.hash == remote.hash }) {
            var local = items[idx]
            if remote.modified > local.modified {
                local.count = max(local.count, remote.count)
                local.pinned = local.pinned || remote.pinned
                local.favorite = local.favorite || remote.favorite
                if local.isImage {
                    local.width = remote.width
                    local.height = remote.height
                    local.bytes = remote.bytes
                    local.format = remote.format
                }
                local.sourceDevice = remote.sourceDevice
                local.remoteId = remote.remoteId
                local.modified = remote.modified
                local.dirty = false
            } else {
                local.dirty = true
            }
            items.remove(at: idx)
            items.insert(local, at: 0)
        } else {
            items.insert(remote, at: 0)
        }
        enforce()
        saveItems()
    }

    func applyTombstone(hash: String, ticks: Int64) {
        guard let idx = items.firstIndex(where: { $0.hash == hash }) else { return }
        items.remove(at: idx)
        try? FileManager.default.removeItem(at: AppPaths.imageFile(hash))
        saveItems()
    }

    // MARK: - 本地操作

    func togglePin(_ hash: String) {
        guard let idx = items.firstIndex(where: { $0.hash == hash }) else { return }
        items[idx].pinned.toggle()
        items[idx].modified = Date()
        items[idx].dirty = true
        saveItems()
    }

    func toggleFavorite(_ hash: String) {
        guard let idx = items.firstIndex(where: { $0.hash == hash }) else { return }
        items[idx].favorite.toggle()
        items[idx].modified = Date()
        items[idx].dirty = true
        saveItems()
    }

    func remove(_ hash: String) {
        guard let idx = items.firstIndex(where: { $0.hash == hash }) else { return }
        items.remove(at: idx)
        try? FileManager.default.removeItem(at: AppPaths.imageFile(hash))
        tombstones.append(Tombstone(hash: hash, ticks: ticksFromDate(Date())))
        if tombstones.count > 500 { tombstones.removeFirst(tombstones.count - 500) }
        saveItems()
        saveTombstones()
    }

    func increment(_ hash: String) {
        guard let idx = items.firstIndex(where: { $0.hash == hash }) else { return }
        items[idx].count += 1
        items[idx].modified = Date()
        items[idx].dirty = true
        saveItems()
    }

    // MARK: - 同步增量

    func drainDirty() -> [ClipItem] {
        var out: [ClipItem] = []
        for i in items.indices where items[i].dirty {
            guard out.count < 64 else { break }
            out.append(items[i])
            items[i].dirty = false
        }
        if !out.isEmpty { saveItems() }
        return out
    }

    func drainTombstones() -> [Tombstone] {
        let out = Array(tombstones.prefix(64))
        if !out.isEmpty {
            tombstones.removeFirst(out.count)
            saveTombstones()
        }
        return out
    }

    /// push 失败时把增量放回队列，保证断网恢复后能补传。
    func restoreDirty(_ restored: [ClipItem]) {
        guard !restored.isEmpty else { return }
        for item in restored {
            if let idx = items.firstIndex(where: { $0.hash == item.hash }) {
                items[idx].dirty = true
            }
        }
        saveItems()
    }

    func restoreTombstones(_ restored: [Tombstone]) {
        guard !restored.isEmpty else { return }
        tombstones.append(contentsOf: restored)
        if tombstones.count > 500 { tombstones.removeFirst(tombstones.count - 500) }
        saveTombstones()
    }

    // MARK: - 图片文件

    func hasLocalImage(_ hash: String) -> Bool {
        FileManager.default.fileExists(atPath: AppPaths.imageFile(hash).path)
    }

    func imageData(_ hash: String) -> Data? {
        try? Data(contentsOf: AppPaths.imageFile(hash))
    }

    func saveImage(hash: String, data: Data) {
        try? data.write(to: AppPaths.imageFile(hash), options: .atomic)
    }

    // MARK: - 保留策略（本地清理不通知对端，避免两边反复删）

    private func enforce() {
        let maxCount = max(100, settings.maxItems)
        let cutoff = Date().addingTimeInterval(-Double(max(1, settings.retentionDays)) * 86400)
        var kept: [ClipItem] = []
        for it in items {
            let protected = it.pinned || it.favorite
            if !protected && (it.created < cutoff || kept.count >= maxCount) { continue }
            kept.append(it)
        }
        if kept.count != items.count { items = kept }
    }
}
