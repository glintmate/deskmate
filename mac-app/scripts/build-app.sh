#!/usr/bin/env bash
# 编译并打包 build/我的工具.app，然后签名。
set -euo pipefail
cd "$(dirname "$0")/.."

APP_NAME="Soket"          # 可执行文件名（SwiftPM 产物）
DISPLAY_NAME="我的工具"   # 用户看到的 App 名称
BUNDLE_ID="com.soket.menubar"
VERSION="0.1.0"
BUILD_NUMBER="1"
IDENTITY_NAME="Soket Local Dev"
APP_DIR="build/${DISPLAY_NAME}.app"

# 默认打通用包（Apple 芯片 + Intel）。本机快速调试可用：ARCH=native ./scripts/build-app.sh
# 一次 --arch arm64 --arch x86_64 需要完整 Xcode（XCBuild）；这里分别编译两个架构再用 lipo 合并，只装命令行工具也能用。
ARCH="${ARCH:-universal}"
MIN_MACOS="14.0"
if [[ "$ARCH" == "native" ]]; then
  echo "==> swift build -c release（本机架构）"
  swift build -c release
  BINARY="$(swift build -c release --show-bin-path)/$APP_NAME"
else
  SLICES=()
  for arch in arm64 x86_64; do
    triple="${arch}-apple-macosx${MIN_MACOS}"
    echo "==> swift build -c release --triple ${triple}"
    swift build -c release --triple "$triple"
    SLICES+=("$(swift build -c release --triple "$triple" --show-bin-path)/$APP_NAME")
  done
  BINARY="build/${APP_NAME}-universal"
  mkdir -p build
  lipo -create "${SLICES[@]}" -output "$BINARY"
fi

echo "==> 组装 ${APP_DIR}"
rm -rf "$APP_DIR" "build/${APP_NAME}.app"  # 同时清理改名前的旧包
mkdir -p "$APP_DIR/Contents/MacOS" "$APP_DIR/Contents/Resources"
cp "$BINARY" "$APP_DIR/Contents/MacOS/$APP_NAME"

cat > "$APP_DIR/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>zh_CN</string>
    <key>CFBundleExecutable</key>
    <string>${APP_NAME}</string>
    <key>CFBundleIdentifier</key>
    <string>${BUNDLE_ID}</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>${DISPLAY_NAME}</string>
    <key>CFBundleDisplayName</key>
    <string>${DISPLAY_NAME}</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>${VERSION}</string>
    <key>CFBundleVersion</key>
    <string>${BUILD_NUMBER}</string>
    <key>LSMinimumSystemVersion</key>
    <string>14.0</string>
    <key>LSUIElement</key>
    <true/>
    <key>NSAppTransportSecurity</key>
    <dict>
        <!-- 允许连接本机/局域网的大模型服务（Ollama、LM Studio 等用 http） -->
        <key>NSAllowsLocalNetworking</key>
        <true/>
    </dict>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSSupportsAutomaticGraphicsSwitching</key>
    <true/>
    <key>NSHumanReadableCopyright</key>
    <string>${DISPLAY_NAME}（个人项目）</string>
</dict>
</plist>
PLIST
printf 'APPL????' > "$APP_DIR/Contents/PkgInfo"
plutil -lint "$APP_DIR/Contents/Info.plist" >/dev/null

echo "==> 签名"
if security find-identity -v -p codesigning 2>/dev/null | grep -q "\"${IDENTITY_NAME}\""; then
  codesign --force --deep --timestamp=none --identifier "$BUNDLE_ID" --sign "$IDENTITY_NAME" "$APP_DIR"
  echo "已使用证书「${IDENTITY_NAME}」签名。重新编译后屏幕录制权限会保留。"
else
  codesign --force --deep --timestamp=none --identifier "$BUNDLE_ID" --sign - "$APP_DIR"
  echo ""
  echo "⚠️  警告：没有找到代码签名证书「${IDENTITY_NAME}」，已使用 ad-hoc 签名。"
  echo "   ad-hoc 签名每次编译都会变化，macOS 会把它当成新 App："
  echo "   每次重新编译后都需要在「系统设置 → 隐私与安全性 → 录屏与系统录音」里重新授权。"
  echo "   运行 scripts/create-signing-cert.sh 创建本地证书可避免这个问题。"
fi

codesign --verify --verbose=1 "$APP_DIR"
echo "==> 架构：$(lipo -archs "$APP_DIR/Contents/MacOS/$APP_NAME")"
echo ""
echo "==> 完成：$(pwd)/${APP_DIR}"
echo "   启动：open \"${APP_DIR}\""
