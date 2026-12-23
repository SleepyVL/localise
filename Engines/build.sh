#!/bin/bash
#Builds the engines from the source in llama.cpp and puts them in their folders here
#Usage: ./build.sh [arm64] [x86_64]   (default: this Mac's processor)

set -euo pipefail
cd "$(dirname "$0")/.."
TOP="$(pwd)"
SOURCE="$TOP/llama.cpp"
WORK="$TOP/build/engines"
JOBS="${JOBS:-$(sysctl -n hw.ncpu)}"
mkdir -p "$WORK/downloads"

fail()
{
    echo "Engines/build.sh: $1" >&2
    exit 1
}

#Downloads a file once and checks it is the right one
fetch()
{
    local file="$WORK/downloads/$1" url="$2" sum="$3"
    if [ ! -f "$file" ]; then
        echo "  downloading $1"
        curl -fL --progress-bar "$url" -o "$file.part" || fail "could not download $url"
        mv "$file.part" "$file"
    fi
    [ "$(shasum -a 256 "$file" | cut -d' ' -f1)" = "$sum" ] || fail "$file is not the file it should be. Delete it and try again"
}

find_cmake()
{
    if [ -n "${CMAKE:-}" ]; then return; fi
    if command -v cmake >/dev/null; then CMAKE="$(command -v cmake)"; return; fi
    fetch cmake-4.5.2-macos-universal.tar.gz \
        https://github.com/Kitware/CMake/releases/download/v4.5.2/cmake-4.5.2-macos-universal.tar.gz \
        55d0cc30ab949dfa074a84cce5b90b45554ed035e032cd6470bc8dae09e86778
    CMAKE="$WORK/cmake-4.5.2-macos-universal/CMake.app/Contents/bin/cmake"
    [ -x "$CMAKE" ] || tar xzf "$WORK/downloads/cmake-4.5.2-macos-universal.tar.gz" -C "$WORK"
}

#build <engine> <processor> <more cmake options>
build()
{
    local id="$1" arch="$2" folder="$WORK/$1" target="$TOP/Engines/$1" log="$WORK/$1.log"
    shift 2
    echo "  building $id, which takes a few minutes the first time"
    "$CMAKE" -S "$SOURCE" -B "$folder" -G "Unix Makefiles" \
        -DCMAKE_BUILD_TYPE=Release -DCMAKE_OSX_ARCHITECTURES="$arch" -DCMAKE_OSX_DEPLOYMENT_TARGET=13.3 \
        -DCMAKE_C_FLAGS="-ffile-prefix-map=$TOP/=" -DCMAKE_CXX_FLAGS="-ffile-prefix-map=$TOP/=" \
        -DCMAKE_OBJC_FLAGS="-ffile-prefix-map=$TOP/=" -DCMAKE_ASM_FLAGS="-ffile-prefix-map=$TOP/=" \
        -DBUILD_SHARED_LIBS=OFF -DGGML_NATIVE=OFF -DGGML_OPENMP=OFF -DGGML_CCACHE=OFF \
        -DLLAMA_BUILD_IS_DEV=OFF -DLLAMA_BUILD_NUMBER=13368 -DLLAMA_BUILD_COMMIT=localise \
        -DLLAMA_OPENSSL=OFF -DLLAMA_BUILD_UI=OFF -DLLAMA_USE_PREBUILT_UI=OFF \
        -DLLAMA_BUILD_TESTS="${TESTS:-OFF}" -DLLAMA_BUILD_EXAMPLES=OFF -DLLAMA_BUILD_APP=OFF \
        "$@" > "$log" 2>&1 || { tail -20 "$log"; fail "could not set up $id. The whole log is $log"; }
    "$CMAKE" --build "$folder" --target llama-server -j "$JOBS" >> "$log" 2>&1 \
        || { grep -m5 "error:" "$log" || tail -20 "$log"; fail "could not build $id. The whole log is $log"; }

    rm -rf "$target/bin" "$target/lib"
    mkdir -p "$target/bin"
    cp "$folder/bin/llama-server" "$target/bin/"
}

METAL="-DGGML_METAL=ON -DGGML_METAL_EMBED_LIBRARY=ON -DGGML_VULKAN=OFF"
INTEL="-DGGML_SSE42=ON -DGGML_AVX=ON -DGGML_AVX2=ON -DGGML_BMI2=ON -DGGML_FMA=ON -DGGML_F16C=ON"

build_arm64()
{
    build macos-arm64-metal arm64 $METAL
    codesign --force --sign - "$TOP/Engines/macos-arm64-metal/bin/llama-server" 2>/dev/null
}

build_x86_64()
{
    build macos-x86_64-metal-tier x86_64 $METAL $INTEL
    codesign --force --sign - "$TOP/Engines/macos-x86_64-metal-tier/bin/llama-server" 2>/dev/null

    fetch MoltenVK-macos.tar \
        https://github.com/KhronosGroup/MoltenVK/releases/download/v1.4.2/MoltenVK-macos.tar \
        f95765a6229cb7b915990a2890ce12ebe36a730b021545d3d52ae69ce4c4024e
    [ -d "$WORK/MoltenVK" ] || tar xf "$WORK/downloads/MoltenVK-macos.tar" -C "$WORK"
    local vulkan="$WORK/MoltenVK/MoltenVK" engine="$TOP/Engines/macos-x86_64-vulkan"
    build macos-x86_64-vulkan x86_64 $INTEL -DGGML_METAL=OFF -DGGML_VULKAN=ON \
        -DVulkan_INCLUDE_DIR="$vulkan/include" -DVulkan_LIBRARY="$vulkan/dynamic/dylib/macOS/libMoltenVK.dylib"

    #MoltenVK travels with the engine, in its lib folder
    mkdir -p "$engine/lib"
    lipo -thin x86_64 "$vulkan/dynamic/dylib/macOS/libMoltenVK.dylib" -output "$engine/lib/libMoltenVK.dylib"
    otool -l "$engine/bin/llama-server" | awk '/LC_RPATH/ { found = 1 } found && $1 == "path" { sub(/^ *path /, ""); sub(/ \(offset.*/, ""); print; found = 0 }' \
        | while IFS= read -r path; do install_name_tool -delete_rpath "$path" "$engine/bin/llama-server" 2>/dev/null; done
    install_name_tool -add_rpath @loader_path/../lib "$engine/bin/llama-server" 2>/dev/null
    codesign --force --sign - "$engine/lib/libMoltenVK.dylib" "$engine/bin/llama-server" 2>/dev/null
}

[ $# -gt 0 ] || set -- "$(uname -m)"
find_cmake
for ARCH in "$@"; do
    case "$ARCH" in
        arm64|x86_64) build_$ARCH ;;
        *) fail "the processor is arm64 or x86_64, not $ARCH" ;;
    esac
done
