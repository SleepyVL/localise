#!/bin/bash
#Puts a built engine into this folder and checks it
#Usage: ./update.sh <build folder>   or   ./update.sh --check

set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
MAIN="$HERE/../macos-x86_64-vulkan/engine.json" #The engine whose layering this one runs
ARCH="x86_64"

fail()
{
    echo "update.sh: $1" >&2
    exit 1
}

loads()
{
    otool -L "$1" | tail -n +2 | sed -E 's/^[[:space:]]*(.*) \(compatibility version.*$/\1/'
}

rpaths()
{
    otool -l "$1" | awk '/cmd LC_RPATH/ { found = 1 } found && $1 == "path" { sub(/^ *path /, ""); sub(/ \(offset [0-9]+\)$/, ""); print; found = 0 }'
}

#Copies the libraries a file needs into lib
gather()
{
    local file="$1" path name found
    while IFS= read -r path; do
        case "$path" in
            /usr/lib/*|/System/*) continue ;;
            @rpath/*|@loader_path/*|@executable_path/*) ;;
            *) fail "$(basename "$file") loads $path, which only exists on the Mac that built it" ;;
        esac
        name="$(basename "$path")"
        [ -e "$STAGE/lib/$name" ] && continue
        found="$(find -L "$BUILD" -name "$name" -type f -print -quit)"
        [ -n "$found" ] || fail "$(basename "$file") needs $name, which is not in $BUILD"
        mkdir -p "$STAGE/lib"
        cp -L "$found" "$STAGE/lib/$name"
        chmod u+w "$STAGE/lib/$name"
        gather "$STAGE/lib/$name"
    done < <(loads "$file")
}

#Makes a file look for its libraries in lib only
point()
{
    local file="$1" where="$2" path
    while IFS= read -r path; do
        [ -n "$path" ] && install_name_tool -delete_rpath "$path" "$file" 2>/dev/null
    done < <(rpaths "$file")
    while IFS= read -r path; do
        case "$path" in
            @*) install_name_tool -change "$path" "@rpath/$(basename "$path")" "$file" 2>/dev/null ;;
        esac
    done < <(loads "$file")
    if [ -n "$(loads "$file" | sed -n '/^@/p')" ]; then install_name_tool -add_rpath "$where" "$file" 2>/dev/null; fi
}

#Checks the finished folder
check()
{
    local folder="$1" file path help listed option missing=""
    [ -x "$folder/bin/llama-server" ] || fail "there is no bin/llama-server in $folder"
    while IFS= read -r -d '' file; do
        [ "$(lipo -archs "$file")" = "$ARCH" ] || fail "$(basename "$file") is for $(lipo -archs "$file"), not $ARCH"
        while IFS= read -r path; do
            case "$path" in
                /usr/lib/*|/System/*) ;;
                @rpath/*) [ -f "$folder/lib/$(basename "$path")" ] || fail "$(basename "$file") needs $(basename "$path"), which is not in lib" ;;
                *) fail "$(basename "$file") loads $path" ;;
            esac
        done < <(loads "$file")
        while IFS= read -r path; do
            case "$path" in
                ""|@loader_path|@loader_path/*) ;;
                *) fail "$(basename "$file") looks for libraries in $path" ;;
            esac
        done < <(rpaths "$file")
        codesign --verify "$file" 2>/dev/null || fail "$(basename "$file") is not signed properly"
    done < <(find "$folder/bin" "$folder/lib" -type f -print0 2>/dev/null)
    grep -qE "_ggml_metallib_([a-z0-9_]+_)?start" <(find "$folder/bin" "$folder/lib" -type f -exec nm {} + 2>/dev/null) \
        || fail "the Metal code is not inside the program: build it with GGML_METAL_EMBED_LIBRARY=ON"

    if ! arch -$ARCH /usr/bin/true 2>/dev/null; then
        echo "  this Mac cannot run $ARCH programs, so the options were not checked"
        return
    fi
    help="$(cd "$folder" && arch -$ARCH bin/llama-server --help 2>&1)" || fail "llama-server --help failed: $(tail -3 <<< "$help")"
    #Only the spellings at the start of a help line count
    listed="$(awk '/^-/ { for (i = 1; i <= NF && $i ~ /^-/; i++) { word = $i; sub(/,$/, "", word); print word } }' <<< "$help")"
    while IFS= read -r option; do
        grep -qxF -- "$option" <<< "$listed" || missing="$missing $option"
    done < <(options)
    [ -z "$missing" ] || fail "llama-server --help does not list:$missing"
    grep -qE '^--spec-type .*draft-mtp' <<< "$help" || fail "llama-server has no draft-mtp drafting"
    echo "  every option the app passes is listed: $(options | tr '\n' ' ')"
}

#Options the layering passes, from both engine.json files
options()
{
    /usr/bin/python3 - "$MAIN" "$HERE/engine.json" <<'PYTHON'
import json, sys
main, own = (json.load(open(path)) for path in sys.argv[1:3])
words = list(own.get("defaultArgs", []))
for entry in own["architectures"].values():
    words += entry.get("draft", {}).get("args", [])
for entry in main["architectures"].values():
    for layout in entry.get("layouts", []):
        if layout.get("engine") == own["id"]:
            words += layout["args"]
print("\n".join(dict.fromkeys(word for word in words if word.startswith("-"))))
PYTHON
}

[ $# -eq 1 ] || { sed -n '3,5p' "$0" | cut -c2-; exit 2; }
if [ "$1" = "--check" ]; then
    check "$HERE"
    echo "The engine in $HERE is in order"
    exit 0
fi

BUILD="$(cd "$1" 2>/dev/null && pwd)" || fail "there is no folder $1"
if [ -f "$BUILD/bin/llama-server" ]; then SERVER="$BUILD/bin/llama-server"; else SERVER="$BUILD/llama-server"; fi
[ -f "$SERVER" ] || fail "there is no llama-server in $BUILD or $BUILD/bin"

STAGE="$(mktemp -d "$HERE/.update.XXXXXX")"
trap 'rm -rf "$STAGE"' EXIT
mkdir "$STAGE/bin"
cp -L "$SERVER" "$STAGE/bin/llama-server"
chmod 755 "$STAGE/bin/llama-server"
gather "$STAGE/bin/llama-server"
point "$STAGE/bin/llama-server" "@loader_path/../lib"
for FILE in "$STAGE"/lib/*; do
    [ -f "$FILE" ] || continue
    install_name_tool -id "@rpath/$(basename "$FILE")" "$FILE" 2>/dev/null
    point "$FILE" "@loader_path"
done
#Signed last, because every change above breaks a signature
find "$STAGE" -type f -exec codesign --force --sign - {} + 2>/dev/null
check "$STAGE"

#Commit the program was built from
VERSION="$(arch -$ARCH "$STAGE/bin/llama-server" --version 2>&1 | grep '^version:' || true)"
BUILT="$(echo "$VERSION" | sed -nE 's/.*commit ([0-9a-f]+).*/\1/p')"
COMMIT="$BUILT"
STATE=""
if TOP="$(git -C "$BUILD" rev-parse --show-toplevel 2>/dev/null)" && [ -f "$TOP/tiered/build.sh" ]; then
    HEAD="$(git -C "$TOP" rev-parse HEAD)"
    if [ -n "$BUILT" ]; then COMMIT="$(git -C "$TOP" rev-parse --verify --quiet "$BUILT^{commit}" || echo "$BUILT")"; fi
    if [ -z "$BUILT" ]; then STATE="not stated by the program. The checkout was at $HEAD"
    elif [ "$COMMIT" != "$HEAD" ]; then STATE="older or newer than the checkout, which was at $HEAD"; fi
    if [ -n "$(git -C "$TOP" --no-optional-locks status --porcelain --untracked-files=no)" ]; then STATE="${STATE:+$STATE. }The checkout had changes that were not committed"; fi
fi
[ -n "$STATE" ] && echo "  warning: commit ${COMMIT:-unknown}: $STATE"

rm -rf "$HERE/bin" "$HERE/lib"
mv "$STAGE/bin" "$HERE/bin"
[ -d "$STAGE/lib" ] && mv "$STAGE/lib" "$HERE/lib"
{
    echo "commit   ${COMMIT:-unknown}"
    [ -n "$STATE" ] && echo "note     $STATE"
    echo "version  ${VERSION#version: }"
    echo "copied   $(date '+%Y-%m-%d %H:%M')"
    (cd "$HERE" && find bin $([ -d lib ] && echo lib) -type f | sort | while IFS= read -r FILE; do echo "sha256   $(shasum -a 256 "$FILE")"; done)
} > "$HERE/SOURCE.txt"
echo "Copied into $HERE:"
sed 's/^/  /' "$HERE/SOURCE.txt"
