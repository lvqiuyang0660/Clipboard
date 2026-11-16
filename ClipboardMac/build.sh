#!/bin/bash
# ClipboardHelper macOS 构建脚本
# 只需要 Xcode Command Line Tools，不需要完整 Xcode。
#   bash build.sh                  -> dist/ClipboardHelper.app
#   MAKE_DMG=1 bash build.sh       -> 额外产出 dist/ClipboardHelper.dmg
#   UNIVERSAL=1 bash build.sh      -> 同时编 arm64 + x86_64（Swift 5.9+ 支持）

set -eu
cd "$(dirname "$0")"

echo "==> 检查工具链"
if ! xcrun --find swift >/dev/null 2>&1; then
  echo "找不到 swift。请先安装 Xcode Command Line Tools："
  echo "    xcode-select --install"
  echo "若已安装但仍报此错，执行："
  echo "    sudo xcode-select --switch /Library/Developer/CommandLineTools"
  exit 1
fi

if ! printf 'import CommonCrypto\n' | swiftc -typecheck - >/dev/null 2>&1; then
  echo "CommonCrypto 模块不可用，请确认 CLT 完整安装（xcode-select --install）。"
  exit 1
fi

echo "==> 编译 Release"
if [ "${UNIVERSAL:-0}" = "1" ]; then
  swift build -c release --arch arm64 --arch x86_64
else
  swift build -c release
fi

BIN_DIR="$(swift build -c release --show-bin-path)"
BIN="$BIN_DIR/ClipboardMac"
if [ ! -f "$BIN" ]; then
  echo "编译产物不存在：$BIN"
  exit 1
fi

APP_NAME="ClipboardHelper.app"
APP="$PWD/dist/$APP_NAME"
echo "==> 组装 $APP_NAME"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/ClipboardMac"
cp "$PWD/Resources/Info.plist" "$APP/Contents/Info.plist"
chmod +x "$APP/Contents/MacOS/ClipboardMac"

echo "==> ad-hoc 签名"
codesign --force --deep --sign - "$APP" >/dev/null 2>&1 || {
  echo "签名失败，可尝试：codesign --force --deep --sign - \"$APP\""
  exit 1
}

echo "==> 校验"
codesign -dv "$APP" 2>&1 | head -4 || true
lipo -info "$APP/Contents/MacOS/ClipboardMac" 2>/dev/null || true

if [ "${MAKE_DMG:-0}" = "1" ]; then
  echo "==> 打包 dmg"
  hdiutil create -volname "ClipboardHelper" -srcfolder "$APP" -ov -format UDZO \
    "$PWD/dist/ClipboardHelper.dmg"
fi

echo ""
echo "完成：$APP"
echo "首次打开：右键 -> 打开（ad-hoc 签名，Gatekeeper 会提示一次）"
echo "若被隔离属性拦住：xattr -cr \"$APP\""
echo "运行后需在 系统设置 -> 隐私与安全性 -> 辅助功能 中授权（全局热键与模拟粘贴需要）"
