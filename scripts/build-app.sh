#!/bin/zsh
# Builds "Mac Mirror.app" with its own copy of Node.
set -e
cd "${0:A:h}/.."
[[ -d node_modules/ws ]] || npm ci
app="Mac Mirror.app"; new=$(mktemp -d)/"$app"; r="$new/Contents/Resources/mirror"
mkdir -p "$new/Contents/MacOS" "$r/node_modules"
swiftc -O -parse-as-library mac/MacMirror.swift -o "$new/Contents/MacOS/Mac Mirror"
swiftc -O -parse-as-library -import-objc-header mac/VirtualDisplay.h mac/LiveCapture.swift -o "$r/live-capture"
cp bridge/*.mjs tv/receiver.js "$r/"
cp mac/AppIcon.icns "$new/Contents/Resources/"
cp -R node_modules/ws "$r/node_modules/"
cp "$(node -p process.execPath)" "$r/node"
cat > "$new/Contents/Info.plist" <<'P'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>io.github.msulemans.macmirror</string>
<key>CFBundleName</key><string>Mac Mirror</string>
<key>CFBundleExecutable</key><string>Mac Mirror</string>
<key>CFBundleIconFile</key><string>AppIcon</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>1.4</string>
<key>LSMinimumSystemVersion</key><string>14.0</string>
<key>NSLocalNetworkUsageDescription</key><string>Sends your screen to the TV on your Wi-Fi.</string>
<key>NSScreenCaptureUsageDescription</key><string>Shows your screen on the TV.</string>
</dict></plist>
P
# Sign with a local identity when there is one, so permissions survive a rebuild.
id=$(security find-identity -v -p codesigning | awk '/[0-9]\)/{print $2; exit}')
for f in "$r/node" "$r/live-capture" "$new"; do
  codesign --force -s "${id:--}" "$f" 2>/dev/null || codesign --force -s - "$f"
done
codesign --verify --deep "$new"
"$r/node" --version >/dev/null || { echo "This Node cannot be bundled. Install it from nodejs.org."; exit 1; }
rm -rf "$app"; mv "$new" "$app"
echo "Built $app"
