# macos-x86_64-vulkan engine

llama.cpp for Intel Macs with an AMD graphics card, through Vulkan and MoltenVK. Made for and measured on the 2019
16-inch MacBook Pro with a Radeon Pro 5500M (8 GB). Other cards have not been tried.

The programs are not in the repository. Build them as below, and they go in `bin` and `lib` here.

## Good to know

- Flash attention stays off. The text is right with it, but it is two to three times slower on this card.
- A plain Metal build of llama.cpp stops with a graphics timeout on this card, which is why this one uses Vulkan.
- `GGML_VK_VISIBLE_DEVICES=0` picks the AMD card and leaves the Intel one alone.
- The card's memory must never fill up: it then slows to a crawl with no error. The app keeps to 7,150 MB of the 8 GB.

## How it was built

Built on an Apple silicon Mac with `-arch x86_64`. It takes about two minutes. An Intel Mac can build it the same way.

Sources, all checked against published SHA-256 values:

| What | Source | SHA-256 |
| --- | --- | --- |
| llama.cpp | `git clone --depth 1 --branch b13368 https://github.com/ggml-org/llama.cpp` (tag b13368 is release v1.2.0, commit `7b923e60af99239b876f33c192b736623ab573cf`) | git commit |
| MoltenVK 1.4.2 | `https://github.com/KhronosGroup/MoltenVK/releases/download/v1.4.2/MoltenVK-macos.tar` | `f95765a6229cb7b915990a2890ce12ebe36a730b021545d3d52ae69ce4c4024e` |
| cmake 4.5.2 | `https://github.com/Kitware/CMake/releases/download/v4.5.2/cmake-4.5.2-macos-universal.tar.gz` | `55d0cc30ab949dfa074a84cce5b90b45554ed035e032cd6470bc8dae09e86778` |
| shaderc | `https://codeload.github.com/google/shaderc/tar.gz/b64fd42c4a2a9d501c47aca5d3571f7673a5e9cc` | `b0f73c2f50df5f24e78fae6d04f1e95131c65ea3ea13fd8998a317a5d632a51f` |
| glslang | `https://codeload.github.com/KhronosGroup/glslang/tar.gz/e1b562a8bed273a02f30b59b66a5d499793cede5` | `907174a24713c6202c146f164bf81783f1fbc79c8cb821a30f18f159eb980312` |
| SPIRV-Tools | `https://codeload.github.com/KhronosGroup/SPIRV-Tools/tar.gz/ef96ed763b43b59b33b31b362f09a02b729fa1c9` | `82c62146083fd558735a3171cf97cfc47903ca7d368482e87f94bd44883c0f00` |
| SPIRV-Headers | `https://codeload.github.com/KhronosGroup/SPIRV-Headers/tar.gz/04fd3caa1e8267e4d95c806cad901181728e1006` | `392f4801409aad9c4f1b77745f179952fd6264e4c8bd0fc1bc45dfa6807bf6d0` |

The last four are fetched by llama.cpp's own build (`ggml/src/ggml-vulkan/cmake/shaderc/sources.json` pins each commit and hash, and CMake refuses a mismatch). This release compiles its Vulkan shaders at run time, so shaderc 2026.4 is linked statically into `libggml-vulkan.1.dylib`. The hashes were also checked by hand against the downloaded archives.

Vulkan headers are the ones shipped inside the MoltenVK archive (1.4.357).

The one source change is applied before configuring. It adds five lines to `ggml_backend_vk_device_supports_op` in `ggml/src/ggml-vulkan/ggml-vulkan.cpp`: with `GGML_VK_DISABLE_TOP_K_MASK` set, the Vulkan backend declines `GGML_OP_TOP_K_MASK` and the scheduler runs it on the processor.

```sh
git -C $W/src/llama.cpp apply $E/patches/top-k-mask-cpu-fallback.patch
```

`$W` is a work folder and `$E` is this folder.

```sh
CM=$W/tools/cmake-4.5.2-macos-universal/CMake.app/Contents/bin/cmake
MVK=$W/mvk/MoltenVK/MoltenVK

$CM -S $W/src/llama.cpp -B $W/build -G "Unix Makefiles" \
  -DCMAKE_BUILD_TYPE=Release -DCMAKE_OSX_ARCHITECTURES=x86_64 -DCMAKE_OSX_DEPLOYMENT_TARGET=13.3 \
  -DCMAKE_C_FLAGS="-ffile-prefix-map=$W=." -DCMAKE_CXX_FLAGS="-ffile-prefix-map=$W=." \
  -DBUILD_SHARED_LIBS=ON \
  -DGGML_NATIVE=OFF -DGGML_SSE42=ON -DGGML_AVX=ON -DGGML_AVX2=ON -DGGML_BMI2=ON -DGGML_FMA=ON -DGGML_F16C=ON \
  -DGGML_METAL=OFF -DGGML_VULKAN=ON -DGGML_OPENMP=OFF -DGGML_CCACHE=OFF \
  -DVulkan_INCLUDE_DIR=$MVK/include -DVulkan_LIBRARY=$MVK/dynamic/dylib/macOS/libMoltenVK.dylib \
  -DLLAMA_BUILD_IS_DEV=OFF -DLLAMA_BUILD_NUMBER=13368 \
  -DLLAMA_OPENSSL=OFF -DLLAMA_BUILD_UI=OFF -DLLAMA_USE_PREBUILT_UI=OFF \
  -DLLAMA_BUILD_TESTS=OFF -DLLAMA_BUILD_EXAMPLES=OFF -DLLAMA_BUILD_APP=OFF
$CM --build $W/build --target llama-server llama-bench -j 10
```

Then the folder is put together:

```sh
B=$W/build/bin
cp $B/llama-server $B/llama-bench $E/bin/
for l in libllama-server-impl.dylib libllama-bench-impl.dylib libllama-common.1.dylib libmtmd.1.dylib \
         libllama.1.dylib libggml.1.dylib libggml-cpu.1.dylib libggml-blas.1.dylib \
         libggml-vulkan.1.dylib libggml-base.1.dylib; do cp -L $B/$l $E/lib/$l; done
lipo -thin x86_64 $MVK/dynamic/dylib/macOS/libMoltenVK.dylib -output $E/lib/libMoltenVK.dylib
# every file: remove the build-folder rpath
install_name_tool -delete_rpath $B <file>
# bin/*:  install_name_tool -add_rpath @loader_path/../lib <file>
# lib/*:  install_name_tool -add_rpath @loader_path <file>
codesign --force -s - $E/lib/*.dylib $E/bin/*
```

Notes on the choices:

- MoltenVK is linked directly as the Vulkan library. `llama-server` creates its Vulkan instance straight from `libMoltenVK.dylib`, so there is no loader and no ICD JSON file.
- The processor code is built for AVX2, FMA, F16C and BMI2 (any Intel Mac from 2013 on), not for the build machine.
- No web interface is embedded and there is no HTTPS client (`-hf` model downloads will not work). The app does both itself.
- `-ffile-prefix-map` keeps build-folder paths out of the binaries.
- `llama-server --version` prints `version: 1.2.0 (build 13368, commit 7b923e6)`. The line `built with AppleClang ... for Darwin arm64` names the build machine, not the target.

## Not tested

- Any model family other than Llama 3.x and Qwen4-35B-A3B on the card. Other new architectures may hit the same kind of shader failure.
- Qwen4 with a context filled to 65,536 tokens, and what causes its slow spells of generation with the card (see that section).
- Vision (`mmproj`) models, embeddings, more than one slot, quantised KV caches, batch sizes other than 512.
- Battery drain and heat with a model left loaded but idle.
- The 3B and 8B headline numbers on a 96 W adapter (the Qwen4 reasoning runs after 05:56 on 22 December were on 96 W).
- Running the folder on another Intel Mac or another macOS version (deployment target is macOS 13.3).
