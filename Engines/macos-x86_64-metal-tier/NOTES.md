# macos-x86_64-metal-tier engine

llama.cpp `llama-server` for the 2019 16-inch MacBook Pro (AMD Radeon Pro 5500M, 8 GB), using Metal, with one addition: a
tier of the busiest experts of a mixture-of-experts model kept in card memory. In each layer the card works out the
experts it holds while the processor works out the others.

It only runs one layering of `macos-x86_64-vulkan`, "Experts shared", and is never the Mac's main engine
(`onlyForLayouts`). Nothing is inherited from the other engine's file. That layering is experimental, so the app never
picks it by itself and offers the way back to Automatic if it fails.

## Contents

| Path | What | In the repository |
| --- | --- | --- |
| `engine.json` | contract with the app | yes |
| `update.sh` | copies in a built engine and checks it | yes |
| `bin/llama-server` | the server the app launches | no, put there by `update.sh` |
| `lib/` | libraries it needs, if any. The build so far is one program with none | no, the same |
| `SOURCE.txt` | the commit, version and checksums of what is in `bin` and `lib` | yes, written by `update.sh` |
| `licences/` | llama.cpp and the code bundled in it | yes |

## Putting a new build in

```
Engines/macos-x86_64-metal-tier/update.sh <the engine's checkout>/build-x86
git add Engines/macos-x86_64-metal-tier/SOURCE.txt
```

It refuses a build that is not x86_64, loads anything from Homebrew or a build folder, has its Metal code in a separate
file, or whose `--help` lacks an option the layering passes. The copy already here is left alone when that happens.
`update.sh --check` checks the copy that is here.

The changed llama.cpp it is built from is not published yet, so for now you cannot build this engine yourself.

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
