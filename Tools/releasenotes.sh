#!/bin/bash
#Prints the text for a release page: this version's part of CHANGES.md, then how to install it

set -euo pipefail
cd "$(dirname "$0")/.."
VERSION="$(sed -n 's/.*static let version = "\(.*\)".*/\1/p' Sources/Core/AppInfo.swift)"
NOTES="$(awk -v heading="## $VERSION" '$0 == heading { found = 1; next } /^## / { found = 0 } found' CHANGES.md)"
[ -n "$NOTES" ] || { echo "CHANGES.md says nothing about $VERSION" >&2; exit 1; }
echo "$NOTES" | sed '1{/^$/d;}'
. Tools/signing.sh
if has_developer_id build/Localise.app; then OPENING="2. Open Localise from Applications. macOS asks whether you are sure, as it came from the internet. Press **Open**."
else OPENING="2. Open Localise from Applications. macOS says it could not check the app. Press **Done**.
3. Open System Settings, then **Privacy & Security**. Scroll down to Security and press **Open Anyway** next to Localise.
4. Confirm, with your password if it asks."
fi
cat <<TEXT

## Installing

For Intel and Apple silicon Macs with macOS 15 or later. Everything it needs is inside.

1. Open the file and drag Localise onto the Applications folder. Quit Localise first if you have an older one.
$OPENING
TEXT
