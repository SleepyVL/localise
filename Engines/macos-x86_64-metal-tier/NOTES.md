# macos-x86_64-metal-tier engine

llama.cpp `llama-server` for the 2019 16-inch MacBook Pro (AMD Radeon Pro 5500M, 8 GB), using Metal, with one addition: a
tier of the busiest experts of a mixture-of-experts model kept in card memory. In each layer the card works out the
experts it holds while the processor works out the others.

It only runs one layering of `macos-x86_64-vulkan`, "Experts shared", and is never the Mac's main engine
(`onlyForLayouts`). Nothing is inherited from the other engine's file. That layering is experimental, so the app never
picks it by itself and offers the way back to Automatic if it fails.

`Engines/build.sh x86_64` builds it from the source in `llama.cpp`. The tier itself is in `src/llama-moe-tier*` and
`ggml/src/ggml-metal/ggml-metal-tier.*` there.

## How it works

- The busiest experts live in card memory. The processor works out the rest at the same time.
- The model's own drafting block guesses up to three words ahead, and the full model checks every guess.
- The model's weights are not changed.
- It remembers which experts were busy in `${DATA_DIR}/tier`, so the next start is quicker. Those files can be deleted.

## Tested

Only Qwen4-35B-A3B (UD-Q4_K_M), on the 2019 16-inch MacBook Pro with 64 GB of memory: about 20 to 30 tokens a second,
depending on the text. The other kinds of model in `experimental` are offered marked "untested". Models that are not a
mixture of experts gain nothing.

To let another kind be tried, add its name to `experimental` in `engine.json`. The memory figures there were measured
with `llama-server -lv 4`, which prints what it sets aside.
