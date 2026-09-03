#!/bin/bash
# Builds BreakTime.app (menu-bar app, no dock icon, starts at login).
set -euo pipefail
cd "$(dirname "$0")"

APP=BreakTime.app
RES="$APP/Contents/Resources"
mkdir -p "$APP/Contents/MacOS" "$RES"

swiftc -O BreakTime.swift -o "$APP/Contents/MacOS/BreakTime" \
    -framework Cocoa -framework Metal -framework MetalKit \
    -framework ScreenCaptureKit -framework ServiceManagement

# App icon: render a PNG, then pack an .icns.
if [ ! -f "$RES/AppIcon.icns" ] || [ icon.swift -nt "$RES/AppIcon.icns" ]; then
    TMP=$(mktemp -d)
    swiftc -O icon.swift -o "$TMP/icon" -framework Cocoa
    "$TMP/icon" "$TMP/icon_1024.png"
    mkdir "$TMP/AppIcon.iconset"
    for s in 16 32 128 256 512; do
        sips -z $s $s "$TMP/icon_1024.png" --out "$TMP/AppIcon.iconset/icon_${s}x${s}.png" >/dev/null
        sips -z $((s*2)) $((s*2)) "$TMP/icon_1024.png" --out "$TMP/AppIcon.iconset/icon_${s}x${s}@2x.png" >/dev/null
    done
    iconutil -c icns "$TMP/AppIcon.iconset" -o "$RES/AppIcon.icns"
    rm -rf "$TMP"
fi

cat > "$APP/Contents/Info.plist" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
    <key>CFBundleIdentifier</key>      <string>local.breaktime</string>
    <key>CFBundleName</key>            <string>BreakTime</string>
    <key>CFBundleDisplayName</key>     <string>BreakTime</string>
    <key>CFBundleExecutable</key>      <string>BreakTime</string>
    <key>CFBundleIconFile</key>        <string>AppIcon</string>
    <key>CFBundlePackageType</key>     <string>APPL</string>
    <key>CFBundleShortVersionString</key> <string>1.1</string>
    <key>LSMinimumSystemVersion</key>  <string>13.0</string>
    <key>LSUIElement</key>             <true/>
    <key>NSHighResolutionCapable</key> <true/>
</dict></plist>
EOF

# Sign with the local "BreakTime Local" certificate when it exists: a stable identity
# keeps the Screen Recording grant across rebuilds. Ad-hoc otherwise (grant resets per build).
IDENTITY="BreakTime Local"
if security find-identity -v -p codesigning 2>/dev/null | grep -q "$IDENTITY"; then
    codesign --force --sign "$IDENTITY" --identifier local.breaktime "$APP" 2>/dev/null
    echo "Signed with '$IDENTITY'"
else
    codesign --force --sign - "$APP" 2>/dev/null
    echo "Signed ad-hoc (Screen Recording grant will reset on each rebuild)"
fi

# Install.
rm -rf /Applications/BreakTime.app && cp -R "$APP" /Applications/

echo "Built $APP"
echo "  run:        open $APP"
echo "  test mode:  open $APP --args --test"
