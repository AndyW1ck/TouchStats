#!/bin/zsh
# Builds TouchStats.app (Intel + Apple Silicon) into build/.
#
#   ./build.sh            — build only
#   ./build.sh --install  — build, install to /Applications and relaunch
set -e
cd "$(dirname "$0")"

VERSION="1.11.1"
APP="build/TouchStats.app"
FRAMEWORKS=(-framework Cocoa -framework IOKit -framework ServiceManagement -framework SystemConfiguration -framework CoreWLAN)

rm -rf build && mkdir -p build
swiftc -O main.swift -target x86_64-apple-macos13 -o build/TouchStats-x86_64 $FRAMEWORKS
swiftc -O main.swift -target arm64-apple-macos13  -o build/TouchStats-arm64  $FRAMEWORKS

mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources" "$APP/Contents/Library/LaunchAgents"
lipo -create build/TouchStats-x86_64 build/TouchStats-arm64 -output "$APP/Contents/MacOS/TouchStats"
rm build/TouchStats-x86_64 build/TouchStats-arm64

# The icon is drawn by the same code the app uses
"$APP/Contents/MacOS/TouchStats" --make-iconset build/AppIcon.iconset
iconutil -c icns build/AppIcon.iconset -o "$APP/Contents/Resources/AppIcon.icns"
rm -rf build/AppIcon.iconset

cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleIdentifier</key>         <string>app.touchstats</string>
    <key>CFBundleName</key>               <string>TouchStats</string>
    <key>CFBundleDisplayName</key>        <string>TouchStats</string>
    <key>CFBundleExecutable</key>         <string>TouchStats</string>
    <key>CFBundleIconFile</key>           <string>AppIcon</string>
    <key>CFBundlePackageType</key>        <string>APPL</string>
    <key>CFBundleShortVersionString</key> <string>$VERSION</string>
    <key>CFBundleVersion</key>            <string>$VERSION</string>
    <key>LSMinimumSystemVersion</key>     <string>13.0</string>
    <key>LSUIElement</key>                <true/>
    <key>NSHumanReadableCopyright</key>   <string>TouchStats</string>
</dict>
</plist>
PLIST

# Launch at login: toggled from the app's menu ("Launch at Login")
cat > "$APP/Contents/Library/LaunchAgents/app.touchstats.agent.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>                  <string>app.touchstats.agent</string>
    <key>BundleProgram</key>          <string>Contents/MacOS/TouchStats</string>
    <key>RunAtLoad</key>              <true/>
    <key>KeepAlive</key>              <dict><key>SuccessfulExit</key><false/></dict>
    <key>ThrottleInterval</key>       <integer>10</integer>
    <key>LimitLoadToSessionType</key> <string>Aqua</string>
    <key>ProcessType</key>            <string>Interactive</string>
</dict>
</plist>
PLIST

codesign --force --deep --sign - "$APP"
echo "Built: $APP"

if [ "$1" = "--install" ]; then
    pkill -x TouchStats 2>/dev/null || true
    sleep 1
    rm -rf /Applications/TouchStats.app
    ditto "$APP" /Applications/TouchStats.app
    open /Applications/TouchStats.app
    echo "Installed and launched: /Applications/TouchStats.app"
fi
