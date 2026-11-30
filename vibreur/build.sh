#!/bin/zsh
# Compile Vibreur.app dans ce dossier.
set -e
cd "$(dirname "$0")"
APP=Vibreur.app
rm -rf $APP && mkdir -p $APP/Contents/MacOS
swiftc -O main.swift -o $APP/Contents/MacOS/Vibreur
cat > $APP/Contents/Info.plist <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleName</key><string>Vibreur</string>
  <key>CFBundleIdentifier</key><string>local.vibreur</string>
  <key>CFBundleExecutable</key><string>Vibreur</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>1.0</string>
  <key>LSMinimumSystemVersion</key><string>13.0</string>
  <key>LSUIElement</key><true/>
</dict></plist>
PLIST
codesign --force --sign - $APP
echo "OK -> $(pwd)/$APP"
