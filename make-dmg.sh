#!/bin/zsh
# Builds the installer build/TouchStats-<version>.dmg: the app plus an Applications shortcut.
# Upload this file to GitHub Releases.
set -e
cd "$(dirname "$0")"

./build.sh
VERSION=$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" build/TouchStats.app/Contents/Info.plist)
DMG="build/TouchStats-$VERSION.dmg"
STAGE="build/dmg"

rm -rf "$STAGE" "$DMG"
mkdir -p "$STAGE"
ditto build/TouchStats.app "$STAGE/TouchStats.app"
ln -s /Applications "$STAGE/Applications"
cat > "$STAGE/How to install.txt" <<'TXT'
1. Drag TouchStats into the Applications folder.
2. Open Applications, right-click TouchStats → Open → Open.
   (The app isn't signed with a paid Apple certificate, so macOS asks once.)
3. A button appears on the right side of the Touch Bar, and an icon in the menu bar.
TXT

hdiutil create -volname "TouchStats" -srcfolder "$STAGE" -ov -format UDZO "$DMG" >/dev/null
rm -rf "$STAGE"
echo "Installer ready: $DMG"
