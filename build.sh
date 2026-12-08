#!/bin/sh
# Builds Workspaces.app next to this script and installs it to ~/Applications.
set -e
cd "$(dirname "$0")"
rm -rf Workspaces.app
mkdir -p Workspaces.app/Contents/MacOS
swiftc -O main.swift -o Workspaces.app/Contents/MacOS/Workspaces
cat > Workspaces.app/Contents/Info.plist <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleName</key><string>Workspaces</string>
<key>CFBundleIdentifier</key><string>com.vsenderov.workspaces</string>
<key>CFBundleExecutable</key><string>Workspaces</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>1.0</string>
<key>LSMinimumSystemVersion</key><string>13.0</string>
<key>LSUIElement</key><true/>
<key>NSHighResolutionCapable</key><true/>
</dict></plist>
PLIST
codesign --force --sign - Workspaces.app
mkdir -p ~/Applications
rm -rf ~/Applications/Workspaces.app
cp -R Workspaces.app ~/Applications/
echo "Installed ~/Applications/Workspaces.app"
