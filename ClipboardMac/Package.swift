// swift-tools-version:5.5
import PackageDescription

// 纯源码工程，零第三方依赖。
// 只链系统框架：AppKit / SwiftUI / Foundation / CommonCrypto / Security / ApplicationServices。
// tools version 压到 5.5，让较老的 Command Line Tools 也能直接编。
let package = Package(
    name: "ClipboardMac",
    platforms: [.macOS("12.0")],
    targets: [
        .executableTarget(name: "ClipboardMac")
    ]
)
