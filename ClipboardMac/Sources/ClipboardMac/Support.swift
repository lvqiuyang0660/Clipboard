import Foundation
import CommonCrypto
import Security

// MARK: - 路径

enum AppPaths {
    static let base: URL = {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("ClipboardHelper", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }()

    static let images: URL = {
        let dir = base.appendingPathComponent("images", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }()

    static var itemsFile: URL { base.appendingPathComponent("items.json") }
    static var settingsFile: URL { base.appendingPathComponent("settings.json") }
    static var logFile: URL { base.appendingPathComponent("clipboardhelper.log") }

    static func imageFile(_ hash: String) -> URL {
        images.appendingPathComponent(hash.replacingOccurrences(of: ":", with: "_") + ".png")
    }
}

// MARK: - 日志

func logLine(_ message: String) {
    NSLog("[ClipHelper] %@", message)
    let line = "[\(Date())] \(message)\n"
    guard let data = line.data(using: .utf8) else { return }
    let path = AppPaths.logFile.path
    if FileManager.default.fileExists(atPath: path), let fh = FileHandle(forWritingAtPath: path) {
        fh.seekToEndOfFile()
        fh.write(data)
        fh.closeFile()
    } else {
        try? data.write(to: AppPaths.logFile, options: .atomic)
    }
}

// MARK: - 主线程同步调用（同步引擎在后台线程访问 Store 时用）

func onMain<T>(_ block: () -> T) -> T {
    if Thread.isMainThread { return block() }
    return DispatchQueue.main.sync(execute: block)
}

func publish(_ block: @escaping () -> Void) {
    if Thread.isMainThread { block() } else { DispatchQueue.main.async(execute: block) }
}

// MARK: - .NET DateTime.Ticks <-> Date
// .NET Ticks = 100ns since 0001-01-01；Unix epoch = 621355968000000000 ticks。
// Windows 端 item 帧的 created / tomb 帧的 at 都用 UTC Ticks，必须精确换算。

let dotnetEpochTicks: Int64 = 621_355_968_000_000_000
let ticksPerSecond: Int64 = 10_000_000

func dateFromTicks(_ ticks: Int64) -> Date {
    guard ticks > 0 else { return Date() }
    let whole = (ticks - dotnetEpochTicks) / ticksPerSecond
    let frac = (ticks - dotnetEpochTicks) % ticksPerSecond
    return Date(timeIntervalSince1970: Double(whole) + Double(frac) / Double(ticksPerSecond))
}

func ticksFromDate(_ date: Date) -> Int64 {
    let interval = date.timeIntervalSince1970
    let whole = Int64(interval)
    let frac = interval - Double(whole)
    return dotnetEpochTicks + whole * ticksPerSecond + Int64(frac * Double(ticksPerSecond))
}

// MARK: - SHA256（小写 hex，与 .NET TextUtil.Sha256 的 "x2" 输出一致）

func sha256Bytes(_ data: [UInt8]) -> [UInt8] {
    var digest = [UInt8](repeating: 0, count: Int(CC_SHA256_DIGEST_LENGTH))
    data.withUnsafeBufferPointer { input in
        digest.withUnsafeMutableBufferPointer { out in
            _ = CC_SHA256(input.baseAddress, CC_LONG(data.count), out.baseAddress)
        }
    }
    return digest
}

func sha256Hex(_ data: Data) -> String {
    sha256Bytes([UInt8](data)).map { String(format: "%02x", $0) }.joined()
}

// MARK: - Base64（Msg.Add / Msg.Get 的取值口径）

func b64Encode(_ text: String) -> String {
    Data(text.utf8).base64EncodedString()
}

func b64Decode(_ text: String) -> String {
    guard let data = Data(base64Encoded: text),
          let value = String(data: data, encoding: .utf8) else { return "" }
    return value
}

// MARK: - 随机数

func randomBytes(_ count: Int) -> [UInt8] {
    var bytes = [UInt8](repeating: 0, count: count)
    _ = SecRandomCopyBytes(kSecRandomDefault, count, &bytes)
    return bytes
}

func randomHex(_ byteCount: Int) -> String {
    randomBytes(byteCount).map { String(format: "%02x", $0) }.joined()
}

// MARK: - 文本归一化（与 Windows TextUtil.Normalize 对齐，用于跨端去重 hash）

func normalizeText(_ text: String) -> String {
    var out = ""
    for scalar in text.unicodeScalars {
        var v = scalar.value
        if v == 0x3000 { v = 0x20 }                       // 全角空格
        else if v >= 0xFF01 && v <= 0xFF5E { v -= 0xFEE0 } // 全角 ASCII
        guard let s = Unicode.Scalar(v) else { continue }
        if CharacterSet.whitespacesAndNewlines.contains(s) {
            out.unicodeScalars.append(Unicode.Scalar(0x20)!)
        } else {
            out.unicodeScalars.append(s)
        }
    }
    return out.lowercased()
        .split(separator: " ", omittingEmptySubsequences: true)
        .joined(separator: " ")
}

func textHash(_ text: String) -> String {
    "t:" + sha256Hex(Data(normalizeText(text).utf8))
}

func imageHash(_ png: Data) -> String {
    "i:" + sha256Hex(png)
}

// 保守版敏感内容识别：命中即不落盘、也不外发。可按需要扩展。
func looksSensitive(_ text: String) -> Bool {
    let s = text.trimmingCharacters(in: .whitespacesAndNewlines)
    if s.isEmpty || s.count > 128 { return false }
    let lower = s.lowercased()
    let keywords = ["密码", "口令", "验证码", "password", "passwd", "secret", "otp", "private key"]
    return keywords.contains { lower.contains($0) }
}
