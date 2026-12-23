# macos-x86_64-vulkan engine

llama.cpp for Intel Macs with an AMD graphics card, through Vulkan and MoltenVK. Made for and measured on the 2019
16-inch MacBook Pro with a Radeon Pro 5500M (8 GB). Other cards have not been tried.

`Engines/build.sh x86_64` builds it and puts it in `bin` and `lib` here.

## Good to know

- Flash attention stays off. The text is right with it, but it is two to three times slower on this card.
- A plain Metal build of llama.cpp stops with a graphics timeout on this card, which is why this one uses Vulkan.
- `GGML_VK_VISIBLE_DEVICES=0` picks the AMD card and leaves the Intel one alone.
- The card's memory must never fill up: it then slows to a crawl with no error. The app keeps to 7,150 MB of the 8 GB.

## How it is built

- MoltenVK 1.4.2 is linked directly, so no Vulkan loader or settings file is needed. It travels in `lib`.
- shaderc and its three libraries are fetched by llama.cpp's own build, which pins and checks each one
  (`ggml/src/ggml-vulkan/cmake/shaderc/sources.json`). The graphics card's programs are compiled when they are first used.
- The processor code needs AVX2, FMA, F16C and BMI2: any Intel Mac from 2013 on.
- There is no web page and no HTTPS in it. The app does both itself.
- With `GGML_VK_DISABLE_TOP_K_MASK` set, the one operation that crashes Metal's compiler on AMD cards runs on the processor.

## Not tested

- Any model family other than Llama 3.x and Qwen4-35B-A3B on the card. Other new architectures may hit the same kind of shader failure.
- Qwen4 with a context filled to 65,536 tokens.
- Embeddings, more than one slot, quantised KV caches, batch sizes other than 512.
- Battery drain and heat with a model left loaded but idle.
- Running the folder on another Intel Mac or another macOS version (deployment target is macOS 13.3).
