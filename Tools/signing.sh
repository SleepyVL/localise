#For build.sh and the scripts here to include. SIGNER becomes a Developer ID from the keychain, or - for ad hoc
#LOCALISE_SIGNER names another one, and LOCALISE_SIGNER=- asks for ad hoc

SIGNER="${LOCALISE_SIGNER:-$(security find-identity -v -p codesigning 2>/dev/null | awk '/"Developer ID Application: / && !found { print $2; found = 1 }' || true)}"
SIGNER="${SIGNER:--}"

#Apple only checks programs with the hardened runtime and a secure timestamp
#No entitlements: nothing in the app makes code while it runs, and MoltenVK loads because it has the same signer as the engine
sign()
{
    local options=()
    if [ "$SIGNER" != "-" ]; then options=(--options runtime --timestamp); fi
    codesign --force --sign "$SIGNER" ${options[@]+"${options[@]}"} "$1" 2> >(grep -v "replacing existing signature" >&2)
}

has_developer_id()
{
    codesign --verify -R='anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.6] exists and certificate leaf[field.1.2.840.113635.100.6.1.13] exists' "$1" 2>/dev/null
}
