#!/bin/bash
# 编译并打包 DisplayMover.app
# 用法：
#   ./build.sh            只打包到 ./build/DisplayMover.app
#   ./build.sh --install  打包并安装到 /Applications
set -euo pipefail
cd "$(dirname "$0")"

APP_NAME="DisplayMover"
BUILD_DIR="build"
APP="$BUILD_DIR/$APP_NAME.app"

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS"

echo "==> 编译 $APP_NAME"
swiftc -O -o "$APP/Contents/MacOS/$APP_NAME" "Sources/$APP_NAME.swift"

cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>CFBundleDevelopmentRegion</key>
	<string>zh_CN</string>
	<key>CFBundleExecutable</key>
	<string>DisplayMover</string>
	<key>CFBundleIdentifier</key>
	<string>local.tanchang.DisplayMover</string>
	<key>CFBundleInfoDictionaryVersion</key>
	<string>6.0</string>
	<key>CFBundleName</key>
	<string>DisplayMover</string>
	<key>CFBundleDisplayName</key>
	<string>DisplayMover</string>
	<key>CFBundlePackageType</key>
	<string>APPL</string>
	<key>CFBundleShortVersionString</key>
	<string>1.0</string>
	<key>CFBundleVersion</key>
	<string>1</string>
	<key>LSMinimumSystemVersion</key>
	<string>13.0</string>
	<key>LSUIElement</key>
	<true/>
	<key>NSHighResolutionCapable</key>
	<true/>
</dict>
</plist>
PLIST

codesign --force --deep --sign - "$APP"
echo "==> 已生成 $APP"

if [[ "${1:-}" == "--install" ]]; then
    rm -rf "/Applications/$APP_NAME.app"
    cp -R "$APP" "/Applications/$APP_NAME.app"
    echo "==> 已安装到 /Applications/$APP_NAME.app"
    echo "    运行：open /Applications/$APP_NAME.app"
fi
