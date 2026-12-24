#!/bin/sh
# Builds clot and packs it as build/clot.app, and build/clot.zip to share, with its icon and the licenses of what
# Blood builds in. Signs with the certificate from tools/certificate.sh when there is one.
set -eu
cd "$(dirname "$0")/.."
app=build/clot.app
version=$(sed -n 's/^    version: "\(.*\)"$/\1/p' package.blood)
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources/licenses/blood"
cp LICENSE "$app/Contents/Resources/licenses/"
blood=$(dirname "$(realpath "$(command -v blood)")")
cp "$blood/LICENSE" "$blood/THIRD-PARTY-NOTICES.md" "$blood/UNICODE-LICENSE.txt" "$app/Contents/Resources/licenses/blood/"
icons=build/clot.iconset
mkdir -p "$icons"
for size in 16 32 128 256 512; do
    sips -s format png -z $size $size mac/icon.svg --out "$icons/icon_${size}x$size.png" >/dev/null
    sips -s format png -z $((size * 2)) $((size * 2)) mac/icon.svg --out "$icons/icon_${size}x$size@2x.png" >/dev/null
done
iconutil -c icns "$icons" -o "$app/Contents/Resources/clot.icns"
blood build clot.main -o "$app/Contents/MacOS/clot"
cat > "$app/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleIdentifier</key><string>local.clot</string>
    <key>CFBundleName</key><string>clot</string>
    <key>CFBundleExecutable</key><string>clot</string>
    <key>CFBundleIconFile</key><string>clot</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>$version</string>
    <key>CFBundleVersion</key><string>1</string>
    <key>LSMinimumSystemVersion</key><string>15.2</string>
    <key>LSUIElement</key><true/>
    <key>NSHighResolutionCapable</key><true/>
</dict>
</plist>
PLIST
if security find-identity -p codesigning | grep -q '"clot"'; then identity=clot; else
    identity=-
    echo "No certificate, so macOS asks for Screen Recording again after each build. tools/certificate.sh makes one."
fi
# The hardened runtime keeps other programs from loading code into clot and using its Screen Recording permission.
codesign --force --options runtime --sign "$identity" "$app"
ditto -c -k --keepParent "$app" build/clot.zip
echo "$app"
