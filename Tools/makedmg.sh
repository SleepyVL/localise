#!/bin/bash
#Packs the app in build/ as a disk image to share. Run ./build.sh --all-macs --no-install first

set -euo pipefail
cd "$(dirname "$0")/.."
. Tools/signing.sh
APP="build/Localise.app"
[ -d "$APP" ] || { echo "There is no $APP. Run ./build.sh --all-macs --no-install first"; exit 1; }
for ENGINE in macos-arm64-metal macos-x86_64-metal-tier macos-x86_64-vulkan; do
    [ -x "$APP/Contents/Resources/Engines/$ENGINE/bin/llama-server" ] || { echo "The engine $ENGINE is not in the app. Build it with --all-macs"; exit 1; }
done
[ "$(lipo -archs "$APP/Contents/MacOS/Localise" | wc -w)" -eq 2 ] || { echo "The app is for one kind of Mac only. Build it without --native"; exit 1; }
codesign --verify --deep --strict "$APP"

VERSION="$(plutil -extract CFBundleShortVersionString raw -o - "$APP/Contents/Info.plist")"
IMAGE="build/Localise-$VERSION.dmg"
FOLDER="$(mktemp -d build/dmg.XXXXXX)"
trap 'rm -rf "$FOLDER"' EXIT
cp -R "$APP" "$FOLDER/"
cp LICENSE "$FOLDER/Licence.txt"
ln -s /Applications "$FOLDER/Applications"
SIGNED=0
if has_developer_id "$APP"; then SIGNED=1; fi
if [ "$SIGNED" -eq 0 ]; then
    cat > "$FOLDER/Opening it the first time.txt" <<'TEXT'
1. Drag Localise onto the Applications folder.
2. Open it from Applications. macOS says it could not check the app. Press Done.
3. Open System Settings, then Privacy & Security. Scroll down to Security and press Open Anyway next to Localise.
4. Confirm, with your password if it asks.

You only do this once. macOS asks because the app is not signed with a paid Apple developer account.
TEXT
fi
hdiutil create -quiet -ov -volname "Localise $VERSION" -srcfolder "$FOLDER" -fs HFS+ -format UDZO "$IMAGE"
if [ "$SIGNED" -eq 1 ]; then
    [ "$SIGNER" != "-" ] || { echo "The app has a Developer ID signature, but there is no Developer ID here to sign the disk image with"; exit 1; }
    sign "$IMAGE"
fi
echo "Made $IMAGE ($(du -h "$IMAGE" | cut -f1 | tr -d ' '))"
shasum -a 256 "$IMAGE"
