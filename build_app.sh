#!/bin/bash
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")"

APP_NAME="FloPiP"
# Keep the existing macOS app identity so preferences and permission records are not intentionally reset.
BUNDLE_ID="com.openfloatmac.demo"
MINIMUM_MACOS="15.0"
BUILD_NUMBER="${FLOPIP_BUILD_NUMBER:-13}"
if [[ ! "$BUILD_NUMBER" =~ ^[1-9][0-9]*$ ]]; then
    echo "FLOPIP_BUILD_NUMBER must be a positive integer." >&2
    exit 2
fi
OUTPUT_BUNDLE="$(pwd)/${APP_NAME}.app"
# Do not expose an incomplete .app to Finder or replace the last successful build on failure.
STAGING_DIR="$(mktemp -d "$(pwd)/.flopip-build.XXXXXX")"
trap 'rm -rf "$STAGING_DIR"' EXIT
BUNDLE_DIR="${STAGING_DIR}/${APP_NAME}.app"
CONTENTS_DIR="${BUNDLE_DIR}/Contents"
MACOS_DIR="${CONTENTS_DIR}/MacOS"
RESOURCES_DIR="${CONTENTS_DIR}/Resources"

echo "📦 [1/3] 正在准备 macOS 应用 Bundle 和图标..."
mkdir -p "${MACOS_DIR}" "${RESOURCES_DIR}"
bash scripts/build_app_icon.sh "$(pwd)/Sources/FloPiP/Resources" \
    "$RESOURCES_DIR" "$STAGING_DIR/icons" "$MINIMUM_MACOS"

echo "🔨 [2/3] 正在使用 Swift 编译器构建 ${APP_NAME} (arm64 Release)..."
SWIFT_SOURCES=$(find Sources/FloPiP -name "*.swift")

BRIDGE_DIR="Sources/VirtualDisplayBridge"
xcrun clang -fobjc-arc -arch arm64 -mmacosx-version-min="${MINIMUM_MACOS}" \
    -isysroot "$(xcrun --show-sdk-path)" -I "${BRIDGE_DIR}/include" \
    -c "${BRIDGE_DIR}/VirtualDisplayBridge.m" -o "${STAGING_DIR}/VirtualDisplayBridge.o"

xcrun swiftc \
    -O \
    -parse-as-library \
    -target "arm64-apple-macosx${MINIMUM_MACOS}" \
    -sdk "$(xcrun --show-sdk-path)" \
    -framework AppKit \
    -framework SwiftUI \
    -framework ScreenCaptureKit \
    -framework AVFoundation \
    -framework CoreMedia \
    -framework CoreVideo \
    -framework ApplicationServices \
    -framework Vision \
    -framework Network \
    -framework Security \
    -lz \
    -I "${BRIDGE_DIR}/include" \
    ${SWIFT_SOURCES} "${STAGING_DIR}/VirtualDisplayBridge.o" \
    -o "${MACOS_DIR}/${APP_NAME}"

chmod +x "${MACOS_DIR}/${APP_NAME}"

cat > "${CONTENTS_DIR}/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleExecutable</key>
    <string>${APP_NAME}</string>
    <key>CFBundleIdentifier</key>
    <string>${BUNDLE_ID}</string>
    <key>CFBundleName</key>
    <string>${APP_NAME}</string>
    <key>CFBundleDisplayName</key>
    <string>${APP_NAME}</string>
    <key>CFBundleDevelopmentRegion</key>
    <string>zh_CN</string>
    <key>CFBundleIconName</key>
    <string>AppIcon</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>1.4.0</string>
    <key>CFBundleVersion</key>
    <string>${BUILD_NUMBER}</string>
    <key>LSMinimumSystemVersion</key>
    <string>${MINIMUM_MACOS}</string>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSScreenCaptureUsageDescription</key>
    <string>${APP_NAME} 需要屏幕录制权限以捕获指定窗口、屏幕或自定义框选区域并渲染为悬浮画中画窗口。</string>
</dict>
</plist>
EOF

echo "🔏 [3/3] 正在执行本地签名并写入固定 Designated Requirement (${BUNDLE_ID})..."
codesign --force --deep --identifier "${BUNDLE_ID}" -r="designated => identifier \"${BUNDLE_ID}\"" --sign - "${BUNDLE_DIR}"

/usr/bin/plutil -lint "${CONTENTS_DIR}/Info.plist"
codesign --verify --strict "${BUNDLE_DIR}"

previous="${STAGING_DIR}/previous.app"
if [[ -e "$OUTPUT_BUNDLE" || -L "$OUTPUT_BUNDLE" ]]; then
    mv "$OUTPUT_BUNDLE" "$previous"
fi
if ! mv "$BUNDLE_DIR" "$OUTPUT_BUNDLE"; then
    if [[ -e "$previous" || -L "$previous" ]]; then
        if ! mv "$previous" "$OUTPUT_BUNDLE"; then
            trap - EXIT
            echo "上一个可用包已保留：$previous" >&2
        fi
    fi
    exit 1
fi

echo "✅ 打包完成！产物路径: ${OUTPUT_BUNDLE}"
