#!/bin/bash
#Has Apple check the app in build/, packs it as a disk image and has that checked too
#Usage: Tools/notarise.sh [keychain profile]
#Run ./build.sh --all-macs --no-install first. The profile is made once, with: xcrun notarytool store-credentials localise

set -euo pipefail
cd "$(dirname "$0")/.."
. Tools/signing.sh
PROFILE="${1:-localise}"
APP="build/Localise.app"
has_developer_id "$APP" || { echo "$APP is missing or not signed with a Developer ID"; exit 1; }
codesign --verify --deep --strict "$APP"

submit()
{
    echo "Sending $(basename "$1") to Apple. This usually takes a few minutes"
    local answer id
    answer="$(xcrun notarytool submit "$1" --keychain-profile "$PROFILE" --wait --output-format json)" || { echo "$answer"; exit 1; }
    if [ "$(plutil -extract status raw -o - - <<< "$answer")" != "Accepted" ]; then
        echo "$answer"
        id="$(plutil -extract id raw -o - - <<< "$answer")" && xcrun notarytool log "$id" --keychain-profile "$PROFILE"
        exit 1
    fi
}

#The app gets its own ticket, so it opens without the internet and the updater can check it
ZIP="$(mktemp -d build/notarise.XXXXXX)"
trap 'rm -rf "$ZIP"' EXIT
ditto -c -k --keepParent "$APP" "$ZIP/Localise.zip"
submit "$ZIP/Localise.zip"
xcrun stapler staple -q "$APP"
spctl --assess --type execute --verbose=2 "$APP"

Tools/makedmg.sh
IMAGE="build/Localise-$(plutil -extract CFBundleShortVersionString raw -o - "$APP/Contents/Info.plist").dmg"
submit "$IMAGE"
xcrun stapler staple -q "$IMAGE"
spctl --assess --type open --context context:primary-signature --verbose=2 "$IMAGE"
echo "Ready to share: $IMAGE"
shasum -a 256 "$IMAGE"
