#!/bin/sh
# MicMonitor.app を作る。マイク許可ダイアログに Info.plist が必要なので .app にする
set -e
cd "$(dirname "$0")"
APP=MicMonitor.app
mkdir -p $APP/Contents/MacOS
swiftc -O main.swift -o $APP/Contents/MacOS/MicMonitor
cat > $APP/Contents/Info.plist <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleIdentifier</key><string>local.tgfjt.micmonitor</string>
  <key>CFBundleName</key><string>MicMonitor</string>
  <key>CFBundleExecutable</key><string>MicMonitor</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>LSUIElement</key><true/>
  <key>NSMicrophoneUsageDescription</key><string>マイク入力のレベルを表示するために使います。音声は保存・送信しません。</string>
</dict></plist>
EOF
codesign --force --sign - $APP
echo "built $APP  (起動: open $APP)"
