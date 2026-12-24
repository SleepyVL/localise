#!/bin/bash
#Builds the app for Apple silicon and Intel. Only needs the Xcode Command Line Tools

set -euo pipefail
START_FOLDER="$(pwd)"
cd "$(dirname "$0")"

usage()
{
    echo "Usage: ./build.sh [--no-install] [--test] [--native] [--all-macs] [--no-engine] [--bundle-engine <folder>]..."
    echo "  --no-install             leave the app in build/ instead of installing it"
    echo "  --test                   build and run the tests instead of the app"
    echo "  --native                 build for this Mac's processor only, without optimising:"
    echo "                           quicker, for trying a change, not for sharing"
    echo "  --all-macs               put the engines for both Apple silicon and Intel in the app,"
    echo "                           not only the ones for this Mac"
    echo "  --no-engine              do not build an engine that is missing"
    echo "  --bundle-engine <folder> copy an engine folder (engine.json, llama-server and its"
    echo "                           libraries) into the app in place of the one with the"
    echo "                           same id. Can be given more than once."
}

INSTALL=1
TEST=0
NATIVE=0
ENGINE_ARCHS="$(uname -m)"
BUILD_ENGINES=1
BUNDLED_ENGINES=()
while [ $# -gt 0 ]; do
    case "$1" in
        --no-install) INSTALL=0 ;;
        --test) TEST=1 ;;
        --native) NATIVE=1 ;;
        --all-macs) ENGINE_ARCHS="arm64 x86_64" ;;
        --no-engine) BUILD_ENGINES=0 ;;
        --bundle-engine)
            if [ $# -lt 2 ]; then echo "--bundle-engine needs a folder"; exit 1; fi
            #Made absolute, because the script works from its own folder
            BUNDLED_ENGINES+=("$(cd "$START_FOLDER" && cd "$2" 2>/dev/null && pwd || echo "$2")")
            shift
            ;;
        -h|--help) usage; exit 0 ;;
        *) echo "Unknown option: $1"; usage; exit 1 ;;
    esac
    shift
done

#The name, bundle id and version all come from AppInfo.swift
read_info()
{
    sed -n "s/.*static let $1 = \"\(.*\)\".*/\1/p" Sources/Core/AppInfo.swift | head -1
}
APP_NAME="$(read_info name)"
BUNDLE_ID="$(read_info bundleID)"
VERSION="$(read_info version)"
MIN_MACOS="15.0"

#A quick build is only for this Mac, so it does not ask for the key in the keychain
if [ "$NATIVE" -eq 1 ]; then LOCALISE_SIGNER="${LOCALISE_SIGNER:--}"; fi
. Tools/signing.sh

mkdir -p build

if [ "$TEST" -eq 1 ]; then
    #Only Sources/Core is tested here, not the views
    echo "Building the tests"
    swiftc -swift-version 5 -parse-as-library \
        -target "$(uname -m)-apple-macos$MIN_MACOS" \
        $(find Sources/Core Tests -name '*.swift') \
        -o build/${APP_NAME}Tests
    echo "Running the tests"
    echo
    build/${APP_NAME}Tests "$(pwd)/Tests"
    exit $?
fi

BUNDLE="build/$APP_NAME.app"
CONTENTS="$BUNDLE/Contents"

echo "Building $APP_NAME $VERSION"
rm -rf "$BUNDLE"
mkdir -p "$CONTENTS/MacOS" "$CONTENTS/Resources"

#Only drawn again when makeicon.swift has changed
if [ ! -f Resources/AppIcon.icns ] || [ Tools/makeicon.swift -nt Resources/AppIcon.icns ]; then
    echo "  drawing the app icon"
    mkdir -p Resources
    ICONSET="build/$APP_NAME.iconset"
    rm -rf "$ICONSET"
    mkdir -p "$ICONSET"
    swift Tools/makeicon.swift "$ICONSET" >/dev/null
    iconutil -c icns "$ICONSET" -o Resources/AppIcon.icns
    rm -rf "$ICONSET"
fi
cp Resources/AppIcon.icns "$CONTENTS/Resources/AppIcon.icns"
cp CHANGES.md "$CONTENTS/Resources/CHANGES.md"

#Adds the engines for the wanted processors, and builds any that are missing or older than their source
for ENGINE_ARCH in $ENGINE_ARCHS; do
    OUTDATED=0
    for ENGINE in Engines/*-"$ENGINE_ARCH"-*; do
        PROGRAM="$ENGINE/bin/llama-server"
        if [ ! -x "$PROGRAM" ] || [ -n "$(find llama.cpp Engines/build.sh -type f -newer "$PROGRAM" -print -quit)" ]; then OUTDATED=1; fi
    done
    if [ "$OUTDATED" -eq 1 ] && [ "$BUILD_ENGINES" -eq 1 ]; then Engines/build.sh "$ENGINE_ARCH"; fi
    for ENGINE in Engines/*-"$ENGINE_ARCH"-*; do
        ENGINE_ID="$(basename "$ENGINE")"
        for OTHER in ${BUNDLED_ENGINES[@]+"${BUNDLED_ENGINES[@]}"}; do
            if [ "$(plutil -extract id raw -o - "$OTHER/engine.json" 2>/dev/null || true)" = "$ENGINE_ID" ]; then continue 2; fi
        done
        if [ -x "$ENGINE/bin/llama-server" ]; then BUNDLED_ENGINES+=("$(pwd)/$ENGINE"); fi
    done
done

#The other engines go in without their programs, so the app can say what they are for
for ENGINE in Engines/*/; do
    TARGET="$CONTENTS/Resources/$ENGINE"
    mkdir -p "$TARGET"
    cp "$ENGINE/engine.json" "$TARGET"
done

#Everything copied has to be signed, or Apple silicon refuses to run it
for ENGINE in ${BUNDLED_ENGINES[@]+"${BUNDLED_ENGINES[@]}"}; do
    if [ ! -f "$ENGINE/engine.json" ]; then
        echo "No engine.json in $ENGINE"
        exit 1
    fi
    ENGINE_ID="$(plutil -extract id raw -o - "$ENGINE/engine.json" 2>/dev/null || true)"
    case "$ENGINE_ID" in
        ""|*/*|.*) echo "The engine.json in $ENGINE has no usable \"id\""; exit 1 ;;
    esac
    SERVER="$(plutil -extract server raw -o - "$ENGINE/engine.json" 2>/dev/null || true)"
    case "$SERVER" in
        "") echo "The engine.json in $ENGINE does not say where its server is"; exit 1 ;;
        /*) echo "  warning: engine $ENGINE_ID points at $SERVER, which is outside its folder and will not travel with the app" ;;
        *)
            if [ ! -x "$ENGINE/$SERVER" ]; then
                echo "Engine $ENGINE_ID says its server is $SERVER, but $ENGINE/$SERVER is not a program"
                exit 1
            fi
            ;;
    esac
    echo "  bundling engine $ENGINE_ID"
    TARGET="$CONTENTS/Resources/Engines/$ENGINE_ID"
    rm -rf "$TARGET"
    mkdir -p "$CONTENTS/Resources/Engines"
    cp -R "$ENGINE" "$TARGET"
    SIGNED=0
    while IFS= read -r -d '' FILE; do
        if file -b "$FILE" | grep -q "Mach-O"; then
            sign "$FILE"
            SIGNED=$((SIGNED + 1))
        fi
    done < <(find "$TARGET" -type f -print0)
    echo "    signed $SIGNED programs and libraries"
done

#Warns if two engines could both be the main one, as the app would just pick by folder name
MAINS=""
for ENGINE in ${BUNDLED_ENGINES[@]+"${BUNDLED_ENGINES[@]}"}; do
    ENGINE_ID="$(plutil -extract id raw -o - "$ENGINE/engine.json")"
    if [ "$(plutil -extract onlyForLayouts raw -o - "$ENGINE/engine.json" 2>/dev/null || true)" = "true" ]; then
        echo "  engine $ENGINE_ID only runs layerings that name it"
        continue
    fi
    NAMED=0
    for OTHER in "${BUNDLED_ENGINES[@]}"; do
        if [ "$OTHER" != "$ENGINE" ] && plutil -convert json -o - "$OTHER/engine.json" 2>/dev/null | grep -qF "\"engine\":\"$ENGINE_ID\""; then NAMED=1; fi
    done
    if [ "$NAMED" -eq 1 ]; then
        echo "  engine $ENGINE_ID only runs layerings that name it"
        continue
    fi
    ENGINE_ARCH="$(plutil -extract arch raw -o - "$ENGINE/engine.json" 2>/dev/null || true)"
    case "$MAINS" in
        *"|$ENGINE_ARCH="*) echo "  warning: more than one main engine for $ENGINE_ARCH. The app would pick by folder name. Add \"onlyForLayouts\": true to the engine.json of the one that only runs a layering." ;;
        *) echo "  engine for $ENGINE_ARCH: $ENGINE_ID" ;;
    esac
    MAINS="$MAINS|$ENGINE_ARCH=$ENGINE_ID"
done

cat > "$CONTENTS/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleName</key><string>$APP_NAME</string>
    <key>CFBundleDisplayName</key><string>$APP_NAME</string>
    <key>CFBundleIdentifier</key><string>$BUNDLE_ID</string>
    <key>CFBundleExecutable</key><string>$APP_NAME</string>
    <key>CFBundleIconFile</key><string>AppIcon</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleVersion</key><string>$VERSION</string>
    <key>CFBundleShortVersionString</key><string>$VERSION</string>
    <key>LSMinimumSystemVersion</key><string>$MIN_MACOS</string>
    <key>LSApplicationCategoryType</key><string>public.app-category.developer-tools</string>
    <key>NSHighResolutionCapable</key><true/>
    <key>NSSupportsAutomaticTermination</key><false/>
    <!-- The app talks to its own engine over plain HTTP on this Mac, and to MCP servers the user adds. -->
    <key>NSAppTransportSecurity</key>
    <dict>
        <key>NSAllowsLocalNetworking</key><true/>
    </dict>
</dict>
</plist>
PLIST

SOURCES=$(find Sources -name '*.swift')
if [ "$NATIVE" -eq 1 ]; then
    #Quick build for trying a change, not for sharing
    ARCH="$(uname -m)"
    echo "  compiling for $ARCH only"
    swiftc -Onone -swift-version 5 -parse-as-library \
        -target "$ARCH-apple-macos$MIN_MACOS" \
        -framework SwiftUI -framework AppKit \
        $SOURCES \
        -o "$CONTENTS/MacOS/$APP_NAME"
else
    for ARCH in arm64 x86_64; do
        echo "  compiling for $ARCH"
        swiftc -O -swift-version 5 -parse-as-library \
            -target "$ARCH-apple-macos$MIN_MACOS" \
            -framework SwiftUI -framework AppKit \
            $SOURCES \
            -o "build/$APP_NAME-$ARCH"
    done
    lipo -create "build/$APP_NAME-arm64" "build/$APP_NAME-x86_64" -output "$CONTENTS/MacOS/$APP_NAME"
    rm -f "build/$APP_NAME-arm64" "build/$APP_NAME-x86_64"
fi

#The app comes last, as its signature covers everything inside
echo "  signing $([ "$SIGNER" = "-" ] && echo "ad hoc, as there is no Developer ID" || echo "with a Developer ID")"
sign "$BUNDLE"

if [ "$NATIVE" -eq 1 ] && [ "$INSTALL" -eq 1 ]; then
    echo
    echo "A --native build is not installed. It is at $BUNDLE"
    exit 0
fi

if [ "$INSTALL" -eq 0 ]; then
    echo
    echo "Built $BUNDLE"
    echo "Open it with:  open '$BUNDLE'"
    exit 0
fi

INSTALLED="/Applications/$APP_NAME.app"
if [ ! -w /Applications ]; then
    echo
    echo "Cannot write to /Applications. The app is at $BUNDLE;"
    echo "drag it across yourself, or run ./build.sh --no-install."
    exit 1
fi

#A running copy must quit first, or its files change underneath it
if pgrep -f "$APP_NAME.app/Contents/MacOS/$APP_NAME" >/dev/null 2>&1; then
    echo "  quitting the running copy"
    osascript -e "tell application id \"$BUNDLE_ID\" to quit" >/dev/null 2>&1 || true
    for _ in $(seq 1 20); do
        pgrep -f "$APP_NAME.app/Contents/MacOS/$APP_NAME" >/dev/null 2>&1 || break
        sleep 0.25
    done
fi

echo "  installing to /Applications"
rm -rf "$INSTALLED"
mv "$BUNDLE" "$INSTALLED"
sign "$INSTALLED"

echo
echo "Installed $INSTALLED"
echo "Open it with:  open -a $APP_NAME"
