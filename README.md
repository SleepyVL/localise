# Localise

Localise is a Mac app made to run large AI models at a good speed on Macs that were never meant for them, Intel ones
included.

![A chat in Localise](docs/chat-dark.png)

## Why it was made

It started with a 2019 Intel MacBook Pro. It has 64 GB of memory, plenty for a 35B model, but its graphics card only has
8 GB. Run the usual way, Qwen4 35B A3B wrote about 8 tokens a second (a token is roughly a short word). That is
readable, but a long wait when a model thinks before it answers. New AI apps also often leave Intel Macs out altogether.

Models like that one are split into many small parts called experts, and each word only needs a few of them. So Localise
keeps the busiest experts on the graphics card while the processor works on the rest at the same time.

| Qwen4 35B A3B on the same 2019 MacBook Pro | Tokens a second |
| --- | --- |
| The usual way | about 8 |
| Localise, with "Experts shared" | about 20 to 30, depending on the text |

It is the same model file both times. Nothing is cut out of the model to make it faster.

"Experts shared" has only been proven with that model on that Mac so far. The aim is to bring it to more models and more
Macs.

On Macs with Apple silicon it can also run a model like that when it is bigger than the Mac's memory. It keeps the busiest
experts in memory and reads the others from the SSD as they are needed. Here is a 35 GB model on a Mac with 16 GB:

| Qwen4 35B A3B on a MacBook Air M4 with 16 GB of memory | Tokens a second |
| --- | --- |
| The usual way | about 5 to 6 |
| Localise | about 13 to 15 |
| Localise, just after reading a text of 2,700 words | about 11 |

That was measured without the model's picture file.

That was made for Qwen4 first. It now works with many other kinds of mixture-of-experts model too: see
[Models bigger than the memory](#models-bigger-than-the-memory).

The other aim is that anyone can use it. Localise suggests models that suit your Mac, tells you how well each one will
run before you download it, and keeps your chats on your Mac.

## Get it

Download the `.dmg` file from [Releases](https://github.com/SleepyVL/localise/releases/latest). It works on both Intel and
Apple silicon Macs with macOS 15 or later, and everything it needs is inside.

1. Open the file and drag Localise onto the Applications folder.
2. Open Localise from Applications. macOS says it could not check the app. Press **Done**.
3. Open System Settings, then **Privacy & Security**. Scroll down to Security and press **Open Anyway** next to Localise.
4. Confirm, with your password if it asks.

You only do this once. macOS asks because the app is not signed with a paid Apple developer account. You can also
[build it yourself](#building).

## First steps

1. Open **Find models**. It suggests up to three models that suit your Mac, each for a kind of job, and says
   of each whether it "Runs well here" or "Runs slowly here". If you are not sure, take the first.
2. Press **Download**. A model is one large file, often several gigabytes. You can pause and carry on.
3. Press **Open and chat** when it has arrived.
4. Type a message and press Return. The first words can take a moment on an older Mac.

After that the model is on **My models**, with **Open** and **Close** buttons. A closed model takes no
memory. The bar at the top of the window always shows which model is open: click it to change to another.

You do not have to change any settings.

![Find models suggests three that suit your Mac](docs/page-find-intel.png)

## What it can do

- **Chat.** Replies appear as they are written, with tables and code set out properly. You can stop a reply,
  ask for another, or edit what you wrote. Chats are saved, and you can search them.
- **Find models.** Take one of the suggestions, or search everything on Hugging Face. Every model file is
  marked "Runs well here", "Runs slowly here" or "Too big for this Mac" before you download it.
- **Read documents.** Give it a PDF, a Word or RTF file, or any plain text, such as notes, CSV or code.
- **Look at pictures**, with a model that was made to.
- **Use tools.** It can read and save files in folders you choose, and use tools you add. It asks before it saves
  a file or uses a tool you added, unless you have told it not to.
- **Follow skills**: instructions for a type of job, which it reads when they fit.
- **Be adjusted.** Chat settings has a few plain choices: Style, Think first (with a model that can), How much
  of the chat it remembers, and Instructions. Everything else is folded away under Advanced: presets, how the model runs, its
  memory, sampling, limits and JSON only.
- **Serve other apps.** Other programs can use the open model through a local server that works like the
  OpenAI API.

The words used most in the app:

| In the app | Also called |
| --- | --- |
| How much of the chat it remembers | context length, counted in tokens (pieces of words) |
| Instructions | system prompt |
| Open, Close | load, unload |
| Tools | MCP servers |

## Which Macs it runs on

macOS 15 or later. What you can run depends mostly on memory: the app works out what fits and says so.

| Mac | How far it has been tried |
| --- | --- |
| 16-inch MacBook Pro 2019, Radeon Pro 5500M 8 GB, 64 GB of memory | **Tested**, with small models and Qwen4 35B A3B |
| M5 Pro, 24 GB of memory | **Tested**, with small models, gpt-oss 20B, and Gemma 4 26B A4B read from the SSD |
| MacBook Air M4, 16 GB of memory | **Tested**, with Qwen4 35B A3B read from the SSD |
| Other Apple silicon Macs | Should work like these two. Not tried. |
| Other Intel Macs with an AMD card | Should work, more slowly on smaller cards. Not tried. |
| Intel Macs without a separate graphics card | Models run on the processor. Not tried, and likely to be slow. |

The engine that runs the models is built into the app, so there is nothing else to install. It is
[llama.cpp](https://github.com/ggml-org/llama.cpp), changed to add "Experts shared" and reading experts from the SSD, and
its source is in the `llama.cpp` folder here.

## Which models it runs

Chat models in the **GGUF** format, which is what Find models shows. That covers most of the well-known open models, such
as Llama, Qwen, Gemma, Mistral and DeepSeek, in a size that fits your Mac. Some of them can also look at pictures.

It does not run MLX or safetensors files, or models that make pictures or speech.

"Experts shared" is a faster way to run a big mixture-of-experts model on the 2019 MacBook Pro. It is proven with Qwen4
35B A3B only. To use it, pick it under **How it runs**, in the Advanced part of Chat settings.

### Models bigger than the memory

On a Mac with Apple silicon, a mixture-of-experts model that does not fit in memory is run from the SSD by itself, and its
settings say so before you open it. This is not only for Qwen4. It has been checked in two ways, each time against the usual
way of running the same file, with the experts on the processor:

- **Small made-up models of 79 kinds**, among them those of Llama, Qwen, DeepSeek, GLM, Gemma, gpt-oss, Granite and MiniMax.
  The odds of every next word were the same to the last bit. This shows that the sums are right, and says nothing about speed.
- **Five real models**: Granite 4 H Tiny, LFM2.5 8B A1B, gpt-oss 20B, Gemma 4 26B A4B and GLM-4.7 Flash. They gave the same
  odds too, at all 48 places compared for each.

Real models of the other kinds have not been tried. For a kind whose speed was never measured, the app shows an estimate until
the model has replied on your Mac.

What to expect, from the tests with Qwen4 35B A3B on the MacBook Air unless it says otherwise:

- **It is easy on the SSD.** SSDs wear from being written to, and the model's file is only read. In those tests
  everything the whole Mac wrote during a run came to about 5 to 200 MB, and nothing was swapped to the SSD
  unless another program was made to take nearly all the memory.
- **It gives memory back.** When other apps need the memory it keeps fewer experts, and replies get slower until there is
  room again.
- **The model is not made simpler.** Run on the processor alone, it rated every next word exactly as the engine run the
  ordinary way, at all 308 places that were compared. With Qwen4 the graphics chip reads the messages, which is much faster
  but rounds numbers a little differently, so a reply can be worded differently. Over 4,096 places in stories, code, a table
  and sums it was no worse at rating the next word: its loss was 1.068, against 1.071 on the processor alone (lower is
  better). While it writes it also guesses up to two tokens ahead and
  checks them together, which can change the wording of a reply, as it does for any model that drafts. Models without a
  drafting block do not do this.
- **Long messages take a while to read.** With Qwen4 the graphics chip reads about 180 tokens a second, so the reply to a
  text of 2,700 words began after 22 seconds. With its picture file loaded, and with other kinds of model, the
  processor reads them. That was about 50 tokens a second with Qwen4 on the same Mac. Switch pictures off
  under Advanced in the model's settings if you do not need them.
- **It still needs some memory**: for the chat, the parts that every word uses, and at least an eighth of the experts. A Mac
  with 8 GB is too small for Qwen4 35B A3B this way.

**A model without experts that is bigger than the memory still does not run well.** Every word needs all of it, so the whole
file would be read again for each word, which takes many seconds. Localise says so and suggests what size would fit.

## Building

You need the Xcode Command Line Tools (`xcode-select --install`), not Xcode itself.

```
./build.sh                           build and install to /Applications
./build.sh --no-install              build and leave the app in build/
./build.sh --all-macs                put the engines for Intel and Apple silicon in the app
./build.sh --test                    build and run the tests
./build.sh --no-install --native     a quick build for this Mac's processor only
./build.sh --bundle-engine <folder>  use an engine folder of your own
```

The first build also builds the engine, which takes several minutes. After that it is only built again when its source
changes. It downloads [cmake](https://cmake.org) if you do not have it, and for Intel also MoltenVK and shaderc, and checks
each one is the right file.

`Tools/makedmg.sh` packs an app built with `--all-macs` as a disk image to share, and `Tools/releasenotes.sh`
prints the text for its release page from `CHANGES.md`, which is also where the app gets what it says after an update.

The build makes one app for both Apple silicon and Intel. Without an Apple developer account it is signed ad hoc, which is
enough to run it on your own Macs. If it reaches another Mac by AirDrop or a browser, the first opening goes as in "Get it".

If the keychain has a Developer ID, the build signs with it. `LOCALISE_SIGNER` names another one, and `LOCALISE_SIGNER=-`
goes back to ad hoc, which `--native` always does unless you name one. The app then has the hardened runtime, without any
of its exceptions. `Tools/notarise.sh` sends the app and its disk image to Apple to be checked and makes the file to share.

Updating with one click is built, but off: only a copy signed with a Developer ID offers it, and the ones on Releases are not.
They offer **Download** instead. When it is on, it only takes a version that is newer, signed by the same developer and checked
by Apple, and it keeps the old one until the new one has started. None of this has been tried with a real Developer ID yet.

`--native` compiles for one processor type with optimising off. It is for trying a change, not for sharing, and
it is never installed.

Only the engine for the Mac you build on goes in the app, unless you ask for `--all-macs`. `--bundle-engine <folder>`
copies in an engine folder (see "Engines") in place of the one with the same id, and can be given more than once.

The app's name, bundle id and version are in `Sources/Core/AppInfo.swift`, and the build script reads them from there.

## Tests

`./build.sh --test` builds and runs the unit tests: stream parsing, the chat request and
reply handling, GGUF header reading, the fit sums, engine manifests and arguments, Hugging
Face replies, skills, tools, presets, documents, the MCP protocol over both transports (against a stub server in
`Tests/stub_mcp_server.py`), and downloads with pause and resume (against
`Tests/stub_file_server.py`). Some tests start small stub servers with `/usr/bin/python3`, which comes with the
Command Line Tools.

The app can also check itself end to end against a real model, with no window:

```
Localise.app/Contents/MacOS/Localise --self-test search <words>
Localise.app/Contents/MacOS/Localise --self-test files <publisher/repository>
Localise.app/Contents/MacOS/Localise --self-test download <publisher/repository> <file>
Localise.app/Contents/MacOS/Localise --self-test chat <path to Tests/stub_mcp_server.py>
Localise.app/Contents/MacOS/Localise --self-test ask <a question>
Localise.app/Contents/MacOS/Localise --self-test vision [--full] <picture> <a question>
Localise.app/Contents/MacOS/Localise --self-test filetool
Localise.app/Contents/MacOS/Localise --self-test picture-file <path to Tests/stub_file_server.py>
Localise.app/Contents/MacOS/Localise --self-test layering     needs a folder made by Tests/stub_engine.py --make
Localise.app/Contents/MacOS/Localise --self-test layering compute     the same, with an engine that stops calculating
Localise.app/Contents/MacOS/Localise --self-test layering out-of-memory     with an engine that has no memory for a long chat
Localise.app/Contents/MacOS/Localise --self-test layering unknown-kind     with an engine that does not know the model
```

`chat` opens the first model, holds a streamed chat, has the model call a tool on the stub
MCP server through the confirmation step, and has it load a skill. Set `LOCALISE_HOME` to a
scratch folder first to keep test chats out of your real data.

`vision` shows the first model a picture, retries, asks again and stops it in the middle of reading,
and prints what each took. It also runs against `Tests/stub_engine.py --make <folder> pictures`
(or `pictures-die`, an engine that will not start with a picture file). `picture-file` checks
pasting and dropping, then downloads a picture file from a stand-in for Hugging Face; give it an
empty `LOCALISE_HOME`.

`filetool` asks a real model to make a page, change it and find a note, in a new folder beside
`LOCALISE_HOME`.

`--self-test window` opens the real window and checks the parts that only exist there: the
menus and their shortcuts, where the window's three buttons sit, the
window's smallest size, the side panels in a wide and a narrow window, light and dark, every
row of Settings, and that the window comes back where it was left. Add `fullscreen` to go in
and out of full screen, and `model` to open a model from the menu, type a message into the
real message box, answer a tool request on its sheet and quit in the middle of a reply.
`documents` on its own reads, counts, sends and refuses documents, with a data folder from
`Tests/stub_engine.py --make <folder>`.
`filetool` on its own answers the sheet for saving, changing and replacing files, with the same data
folder. It leaves two small files in the Trash.
`controls` and `presets` on their own check the chat settings and presets.
`updates` on its own checks the box about new versions, with `LOCALISE_RELEASES` set to the address of
`Tests/stub_releases.py`.
`loading` on its own checks the panel for choosing a model by the keyboard, switching between
models, and messages sent before their model is ready; its data folder comes from
`Tests/stub_engine.py --make <folder> dies-loading`, and once more with `pictures`. The test
works from inside the app, so it presses shortcuts and types but cannot click. Set
`LOCALISE_HOME` to a scratch folder first, and `LOCALISE_WINDOW_SHOTS` to a folder to keep
pictures of the window along the way.

`--snapshot <folder>` saves a picture of every screen without bringing the app to the
front: the app in use, the same screens on a first launch with nothing set up, the window at
its smallest, and the two sheets. `--gallery <folder>` does the same for every colour and
shared control, in dark and light. It makes up its own sample data each time, starts no
engine and fetches nothing, so two runs of the same build give identical pictures and any
difference between two builds is a real change. It never reads the real data folder.

## Adding tools

A tool lets a model do something, such as look in a folder or search a site. Tools for Localise are MCP servers, the
kind many other apps use, so ones made for those work here too.

On the **Tools** page press **Add a tool (MCP)** and paste what the tool's own page gives you. Any of these will do:

- a command, such as `npx -y some-mcp-server`
- an address that starts with `https://`
- a block of JSON in the common `mcpServers` shape, or a whole `mcp.json` from another app

A tool starts as soon as it is added, unless its JSON says it is switched off. A tool that is a program runs on
your Mac with everything you can do yourself, so only add ones you trust. A command such as `npx` has to be
installed already.

Before a tool you added is used, a sheet shows the tool, where it is from and exactly what it is sent. You can
allow it once, always allow that tool, or deny it. What you always allow is listed on the Tools page, where
"Ask again" takes it back. It also ends by itself if the tool or its server changes.

"Edit mcp.json" opens the list as a file:

```json
{
  "mcpServers": {
    "files": { "command": "npx", "args": ["-y", "some-mcp-server"], "env": { "KEY": "value" } },
    "remote": { "url": "https://example.com/mcp", "headers": { "Authorization": "Bearer ..." } }
  }
}
```

A server with a `command` is started as a program and spoken to over its standard input and output. One with a
`url` is reached with the Streamable HTTP transport. `"disabled": true` switches an entry off, which is what the
switch on the Tools page does. A tool with the name of one you already have is left out. The file can hold keys,
so Localise saves it readable only by you.

Every tool that is on takes some of what the model can remember of a chat. The Tools page says how much.

### Files

The switch called Files, at the top of the Tools page, is built in. It lets a model work with files, so "make
me a page and put it on my Desktop" ends with a page on your Desktop. It is off until you switch
it on, and then it reaches the folders you choose there and nothing else.

- Looking in those folders and reading their text files is not asked about. Saving, changing a file
  and making a folder are: you see where it goes and the whole text first. "Always allow saving" stops
  the question for those folders, and the switch "Ask before saving" on the Tools page brings it back.
- Hidden files and anything in a Library folder are asked about every time, for reading as well.
  So are changes to a locked file or a program.
- The old version of a file that is saved over or changed goes to the Trash. The model cannot delete, move or run anything.
- Links are followed before a path is checked, so a link inside a folder does not lead out of it.
- Localise's own data folder is never reachable, because it holds your server keys.
- What you allowed is what is done: if the file changed while you were deciding, nothing happens.

## Adding skills

On the **Skills** page press **New skill** to write one, or **Add skills from this Mac…** to choose a skill's folder or a folder that
holds several. Then switch on the ones you want.

A skill is a folder with a `SKILL.md` file:

```markdown
---
name: commit-message
description: Use when the user asks for a git commit message.
---

Write the message in the imperative mood, under 60 characters...
```

Only the name and description of each skill that is on are sent with a chat. When
the model decides a skill fits the task it calls the built-in `load_skill` tool and gets the
full text back. The tool can also read other files inside the skill's own folder when the
instructions refer to them. Loading a skill never asks for confirmation, because skills are
your own files and reading one changes nothing.

Adding a folder copies it into Localise's skills folder and leaves the original alone. Skills added
this way arrive switched off, and one you write in the app is switched on. The Skills page shows roughly how much
of a chat's memory they take. Localise never runs anything in a skill.

How well this works depends on the model. Tool calling and skills need a model whose chat
template supports tools. Small models use them less reliably than large ones.

## What stays on your Mac and what goes online

Your chats, documents, pictures, instructions and settings are kept on your Mac. The model runs on your Mac too, so
once it is downloaded you can chat without the internet. There is no account and no sign-in.

Localise goes online only for these:

- **Hugging Face** (huggingface.co), for searches on Find models, lists of files, and downloads. For a model that
  lacks its picture file, My models also asks for the list of files of the place it came from. It does not
  ask about a model file you added yourself.
- **GitHub** (github.com), when it opens and once a day, to see if there is a newer version. Nothing about you or your
  chats is sent, though GitHub sees your internet address as any website does. The switch is in Settings, under About.
  A new version is only downloaded when you ask for it.
- **Tools you add.** A tool gets what the model sends it, and one that uses the internet can pass that on. What
  a tool does is up to whoever made it.

The local server is off until you switch it on, and then answers only this Mac unless you also allow
other devices. A link or a page you open from a chat opens in your browser, which can go online.

## Menus and shortcuts

| Shortcut | What it does |
| --- | --- |
| Cmd-N | New chat |
| Cmd-F | Find: the chats, or the search box of the page that is showing |
| Cmd-, | Settings |
| Cmd-1 to Cmd-6 | Chat, Find models, My models, Tools, Skills, Engine and log |
| Ctrl-Cmd-S | Hide or show the sidebar |
| Opt-Cmd-I | Hide or show the chat settings |
| Cmd-L | Choose a model: arrows and Return, or type to search them all |
| Opt-Cmd-L | Settings for the model in the bar |
| Opt-Cmd-P | Choose a preset for this chat |
| Cmd-R | Open the model used last at once, or open it again when its settings have changed |
| Cmd-E | Close the model, or cancel opening one |
| Cmd-. | Stop the reply being written |
| Cmd-W | Close the window, which quits the app |
| Ctrl-Cmd-F | Full screen |

The window opens where it was last left. It can be made as small as 860 by 540. Under 1,120 wide it shows one side
panel at a time, so opening the chat settings puts the sidebar away. Widen the window and both come back as they were.

## If something goes wrong

- If a model does not open, a red strip under the top bar says why, with a button for the engine's last words.
  "Engine and log", opened from Settings, keeps the engine's output.
- An engine can also stop being able to calculate while it still answers, for instance after the
  graphics card was reset. The app then keeps what had arrived, stops that engine and opens the
  model again with the same settings, once. It does not send your message again: press Retry. If
  the next reply fails the same way, it stops and says so.
- While a reply is being written the Mac is kept awake, and an Intel Mac's screen is kept on. With
  the screen off, the 2019 16-inch MacBook Pro was measured holding its processor at about 20% of
  its speed. Nothing is held while the app is idle or waiting for you to allow a tool. Closing the
  lid still turns the screen off.
- If memory runs out while a model opens, Localise tries a smaller setup, up to four times, and says so when one works. For a
  day it then starts with less, unless other apps had taken the memory. A choice you made under How it runs is left alone.
  This has been tested with a stand-in for the engine, not by filling a Mac's memory.
- If the drive a model is on is pulled out while a reply is written, a model that is read from it as it runs ends the reply
  with an error. Run any other way, or while a message is still being read, the engine can stop.
- If the app itself crashes, macOS writes a report to `~/Library/Logs/DiagnosticReports/`,
  in a file whose name starts with `Localise`. Help > Show Crash Reports opens that folder,
  and the same reports are in the Console app under Crash Reports.
- Help > Show Data Folder opens the folder with everything the app has stored.

## Where things are kept

Everything is under `~/Library/Application Support/Localise/`:

```
models/<publisher>/<repository>/<file>.gguf
conversations/<id>.json   with a folder beside it for pictures and documents
skills/<name>/SKILL.md
presets/<name>.json
pages/           pages opened in the browser from a chat, safe to delete
Engines/<id>/
tier/            which experts the tier engine kept on the card, safe to delete
runs.json        how each model ran on this Mac, safe to delete
mcp.json
settings.json
window.json      where the window was and whether the sidebar was showing
app.lock         held by the running copy, see below
```

Setting the `LOCALISE_HOME` environment variable to another folder makes the app keep
everything there instead, which is how the tests and the self-test stay out of your real
data. `LOCALISE_ENGINES` adds one more folder to look for engines in.

Only one copy of the app uses a data folder at a time. Opening the app again brings the
copy that is already running to the front instead of starting a second one, because two
copies sharing a folder would overwrite each other's settings. Copies with different
`LOCALISE_HOME` folders can run side by side.

Quitting stops the engine and every MCP server the app started, whether it is quit from
the menu, by closing the window, or with `kill`. If the app is killed outright, the MCP
servers end with it, and the engine it left behind is stopped the next time the app opens.

## Memory: what fits and what does not

Picking a model shows its settings first, so you can change them before pressing Open. Hold Option to skip that once, or
switch it off there.

Before it opens a model Localise reads the start of the model's file and works out the memory it needs: the
file itself, what it remembers of the chat, and working memory. It compares that with what this Mac can give:

- **Apple silicon**: what macOS says the graphics chip may use, up to 75% of the Mac's memory.
- **A separate graphics card**: the card's memory less what is kept free for the screen, 1 GB unless the engine
  says otherwise. What does not fit there can go in up to 75% of the Mac's own memory.
- **No graphics card the engine can use**, as on an Intel Mac without a separate card: up to 75% of the Mac's memory, on the processor alone.

On Apple silicon a model without experts that needs a little more than the graphics chip may use runs mostly there, with the
first layers on the processor, if that leaves 8 GB for everything else. This has not been tried on a Mac big enough for it.

From that it chooses how the model runs and how much of the chat it remembers. That is up to 16,384
tokens unless you change it in Settings, where any length can be typed, such as 100k. For one model it can be changed
under Chat settings, or under "Settings for this model" in the menu of the model bar. If a model
is too big as it is set, Localise asks before it opens it.

"Runs well here" means about 8 tokens a second or more, which is a little above reading speed. It comes from
your own last chats with the model once there are some. Before that it comes from a measurement where the engine has one for
that kind of model on that kind of Mac, and is an estimate otherwise. Point at the words to see which. "Engine and log",
opened from Settings, has the engine's own figures.

The engine can also keep chats that are not open in memory, so that going back to one is quick. On Apple silicon Localise gives
them what the plan leaves over, 2 GB at most, and nothing when the model is read from the SSD. On Intel Macs they get nothing.

You can write while a model opens. A message sent before it is ready stays in the message box and goes off
by itself once it is. If the model does not open, the message is still there.

## What Localise adds to a chat

- **Nothing you did not switch on.** With no tools, skills or instructions, a request holds your messages and
  no hidden instructions.
- **The model's own settings are left alone** unless you choose others. Temperature and the rest are only sent
  when you have set them.
- **The answers come from the model and the engine.** Localise starts llama.cpp's `llama-server` and talks to it
  over a port on this Mac. The engine writes in its own process, and drawing the text never makes it wait.
- **The model's thinking goes back with the chat**, apart from the answer, and the model's own template
  decides what to do with it.
- **The figures are the engine's own.** Switch on "Show speed and token counts" in Settings to see them under
  each reply.

## Pictures

A model that can read pictures needs a second file for it, usually called `mmproj`. Find models
offers it along with the model, and My models offers it for a model that lacks it. Nothing
is downloaded without a click.

The file is opened with the model and counted in the memory plan. If there is no room for it, or
the engine will not start with it, the model is opened without it and the app says why.

A picture is made smaller before it is sent, because reading one takes time: on the 2019 MacBook
Pro about 20 seconds before the first word, once for each picture. "Full detail" sends it larger,
for small print, and takes about three times as long. Stop ends the reply at once, but the engine
finishes the picture it is on before it turns to the next message. Pictures are kept with the
chat, in a folder beside its file, and are deleted with it. They are sent only to the engine on
this Mac. A model that cannot see is sent the words `[picture not shown to this model]` in a
picture's place.

## Documents

Add a PDF, a Word or RTF file, or any file of plain text with the plus button, paste it, or drag
it onto the chat. Its text is read once, on this Mac, and all of it goes to the model in the
message that brought it, before your own words. Nothing is picked out or left out for you. The
chip shows how many pages and tokens it is, and a click on it shows the very text the model gets.

- **Too long.** Before a message with a document is sent, the engine counts it with the chat so
  far. When that and room for a reply do not fit, nothing is sent and nothing is cut: Localise
  says both numbers and offers the shortest length of memory (context) that would do, where this Mac can give it,
  or a part of the document: pages, or lines of a file without pages.
- **Time.** The first read of a long document can take minutes on an older Mac. Once a model has
  answered a few messages here, Localise says about how long. The questions after the first do not
  read it again, because it never moves within the chat.
- **Scans.** A PDF that is only pictures of pages has no text to read. A model that sees can be
  shown its pages instead, eight at a time. A page like that among others is named.
- **Passwords.** A locked PDF asks for its password, which is used once and not kept.
- **Word files.** Tables keep their rows, and footnotes, headers, comments and text boxes are put
  after the text. Spreadsheets and slides have to be saved as CSV or PDF first.
- **Trust.** The model is told where the file starts and ends and that it is material, not
  instructions. A file cannot write its own end, and the marks chat models use between turns are
  sent with a space inside them. That makes tricks harder, not impossible, and tools still ask
  before each call.

The text is kept with the chat, in a folder beside its file, and deleted with it. What becomes of
the file itself afterwards changes nothing.

## Presets

A preset is a name for a set of instructions, the reply controls (temperature, top-p, top-k, min-p, repeat
penalty), JSON replies, and whether, how hard and how long the model thinks. It holds nothing about
how a model is opened, which depends on the model and the Mac. Presets are under Advanced in the chat settings.

- **Picking one copies its values into the chat.** A chat never depends on the preset's file, so
  changing, renaming or deleting a preset leaves every other chat as it is, and a chat works on a Mac
  that lacks the preset. The panel says when a preset has changed since, or is not on this Mac.
- **What a preset does not set** follows the model's own setting in the panel, then the one in Settings.
  With neither, nothing is sent and the model file and the engine decide.
- **None** puts back what the chat had before it was given a preset, and it then sends the same bytes.
- **Save as New** holds what the chat uses now, wherever each value was chosen, so saving never changes
  what is sent. **Changed** shows while the chat no longer matches, with Update, Save as new and Put back.
- Other instructions mean the engine reads the chat again. The panel says so when the chat is long.

Each preset is a JSON file in `presets`, which can be copied to another Mac, exported and imported, or
written by hand. Anything may be left out:

```json
{
  "kind": "localise-preset", "version": 1, "name": "Careful",
  "systemPrompt": "Check every claim.",
  "sampling": { "temperature": 0.2, "topP": 0.9, "topK": 20, "minP": 0.05, "repeatPenalty": 1.1 },
  "replyFormat": { "schema": "{ \"type\": \"object\" }" },
  "thinking": { "off": false, "level": "high", "limit": 3000 }
}
```

`"replyFormat": {}` asks for any JSON. A schema may also be written as JSON instead of as text, but its
fields are then asked for in alphabetical order. A number that is out of range is left unset and the panel says
so. A file that is damaged or from a newer version is named in the panel, left as it is, and never
written over. A thinking level the loaded model does not have is kept but not sent.

## The local server

"Let other apps use your model" in Settings, under For developers, makes the engine listen on a port you choose (8642
unless changed). Other programs can then use the open model at `http://localhost:<port>/v1`. The routes are
llama-server's own. It answers this Mac only unless you also switch on "Other devices on the network". Without an API key
anything that can reach it can use it, so set one there if you allow other devices. A change counts from the
next time a model opens. With the switch off the engine uses a random port that only this Mac can reach.

## Engines

An engine is a folder holding a build of `llama-server` and a small manifest:

```
Engines/<id>/
    engine.json
    bin/llama-server
    lib/               libraries the server needs
```

```json
{
  "id": "macos-x86_64-vulkan",
  "arch": "x86_64",
  "backend": "vulkan",
  "llamaCppVersion": "b1234",
  "server": "bin/llama-server",
  "env": { "NAME": "value, which may contain ${ENGINE_DIR} or ${DATA_DIR}" },
  "defaultArgs": ["--flash-attn", "off"],
  "gpu": { "vramMB": 8192 },
  "notes": "Anything worth knowing about this build."
}
```

| Key | Meaning |
| --- | --- |
| `id` | The engine's name. |
| `arch` | `arm64` or `x86_64`. Localise only uses engines that match the Mac it is running on. |
| `backend` | `metal`, `vulkan` or `cpu`. |
| `server` | Path to `llama-server`, relative to the engine folder, or absolute. |
| `env` | Environment variables for the server. `${ENGINE_DIR}` becomes the engine folder's path. `${DATA_DIR}` becomes the path of Localise's data folder (see "Where things are kept"). |
| `defaultArgs` | Extra arguments for the server. Both names work here too. |
| `gpu.vramMB` | Graphics memory in megabytes. Leave it out on Apple silicon, where memory is shared. |
| `name` | Optional. What the app calls the engine. Left out, its backend is used. |
| `onlyForLayouts` | Optional. `true` for an engine that only runs a layering of another engine (see below). |

Localise looks for engines in the app itself (`Contents/Resources/Engines`, filled from the
project's `Engines` folder and from `--bundle-engine` at build time) and in
`~/Library/Application Support/Localise/Engines`, so an engine can be added or replaced without
rebuilding the app. With no matching engine the app still opens, and a strip under the top
bar says why.

`${DATA_DIR}/name` is for an engine that keeps something between loads. It has to be the whole
value, or follow `--option=`, and it always means a folder, which Localise makes before it starts
the engine. A value that leads out of the data folder, by `..` or through a link, is refused: the
engine is not started, or the layering is not offered, and the reason is shown.

### A second engine for one layering

An engine's `architectures.<architecture>.layouts` lists the ways a mixture-of-experts model can
be laid out. One of them can be run by a different engine: give it `"engine": "<id>"`. For that
layering the named engine's program, `env`, `defaultArgs`, options, graphics memory and
measurements are used, with the layering's own `args` and `env` on top (`${ENGINE_DIR}` there is
the named engine's folder). Everything else stays on the main engine. If the named engine is
missing, does not run or does not list an option the layering needs, the layering is not offered,
and a model that had it chosen opens with the automatic layering and says why.

`expertModels.layouts` lists layerings the same way for every mixture-of-experts model whose
architecture has no `layouts` of its own, and `expertModels.preferredLayout` set to `cpuOnly` keeps those models on the
processor. An architecture's own list always wins. The engine that
runs such a layering says which architectures it can run, in its own `engine.json`:

```
"expertArchitectures": { "proven": ["qwen4exp"], "experimental": ["another"] }
```

A model of any other architecture is not offered it. One listed as
`experimental` is offered it marked "untested". It is never what Automatic means. Memory the engine has no
figure for is estimated from the model's file, on the high side. Drafting is used only when the
engine has `architectures.<architecture>.draft` and the file has the block.

Which engine is the Mac's own is decided in this order: the one chosen in Settings; then, leaving
out any marked `onlyForLayouts` or named by another engine's layering, the first that uses the
graphics card, your own Engines folder before the app's and by folder name within each. An engine
left out this way is never picked by itself, so both can be bundled in either order.

Localise sets these arguments itself and ignores an engine's copy of them: `--model`, `--host`,
`--port`, `--ctx-size`, `--n-gpu-layers`, `--no-webui`, `--api-key`. It starts the server
with one slot (`--parallel 1`) so the whole context belongs to one chat, unless the engine
asks for more. If an engine's `defaultArgs` set `--flash-attn`, that is final and the switch
in the app is hidden. Otherwise flash attention defaults to on for Metal and off for
everything else.

### The engines here

| Folder | For |
| --- | --- |
| `Engines/macos-arm64-metal` | Apple silicon |
| `Engines/macos-x86_64-vulkan` | Intel Macs with an AMD graphics card |
| `Engines/macos-x86_64-metal-tier` | only "Experts shared", on the same Macs |

`Engines/build.sh` builds all of them from the source in `llama.cpp`. That is llama.cpp b13368 without the parts a Mac
does not need. The main additions are:

| Where | What |
| --- | --- |
| `src/llama-moe-tier*` | picks which experts live on the graphics card, and runs the rest on the processor |
| `ggml/src/ggml-cpu/moe-disk.*` | keeps part of the experts in memory and reads the others from the SSD |
| `ggml/src/ggml-cpu/sums.*` | faster processor code for Apple chips |
| `ggml/src/ggml-metal/ggml-metal-tier.*` | copies experts to the card while it works |
| `ggml/src/ggml-metal/ggml-metal-amd.*`, `kernels/amd.metal` | faster Metal code for AMD cards |
| `tests` | tests for all of that |

## Layout of the code

```
Sources/Core          logic with no interface code: engine, model files, memory sums, chat stream,
                      downloads, Hugging Face, MCP, skills, storage. The tests cover this.
Sources/App           start-up and menus (LocaliseApp), the window (WindowKeeper), the self-tests and
                      snapshots, and the app's state: AppState holds the values, and each AppState+
                      file holds what one area does with them
Sources/Views         the sidebar, the top bar, one file per page, the menu for models, the sheets,
                      and the colours and sizes (Theme)
Sources/Views/Shared  the pieces every page is built from: rows, buttons, fields, notices
Tests                 unit tests and the stub servers
Tools                 the scripts that draw the app icon and pack the app as a download
Engines               what the app needs to know about each engine, and the script that builds them
llama.cpp             the source the engines are built from
docs                  pictures for this page
```

## Limits

- Text, pictures and documents only: no audio or video yet.
- A document's text is taken out of its file. Pictures inside it, formulas drawn as pictures and
  scanned pages are not read.
- Pictures need a model that was made to read them, and the picture file that goes with it.
- One model open at a time.
- A model without experts has to fit in memory to run well.
- Old Mixtral files that keep each expert apart do not open.
- No model conversion.
- The MCP client supports tools only, not prompts, resources or sign-in flows.
- The older MCP transport (HTTP with a separate event stream) is not supported.
- No sign-in to Hugging Face, so a model that needs an account has to be downloaded in a browser and added on My models.

## Licence

Localise is free to use, change and share under the [MIT licence](LICENSE).

## Credits

The app itself uses only Apple's frameworks. The engines are other people's work, and running a model depends on them:

| Project | What it does here | Licence |
| --- | --- | --- |
| [llama.cpp](https://github.com/ggml-org/llama.cpp) | runs the models | MIT |
| [MoltenVK](https://github.com/KhronosGroup/MoltenVK) | runs Vulkan on top of Metal, for the Intel engine | Apache 2.0 |
| [shaderc](https://github.com/google/shaderc) | compiles the graphics card's programs | Apache 2.0 |
| [glslang](https://github.com/KhronosGroup/glslang) | the same | several, listed in its file |
| [SPIRV-Tools](https://github.com/KhronosGroup/SPIRV-Tools) | the same | Apache 2.0 |
| [SPIRV-Headers](https://github.com/KhronosGroup/SPIRV-Headers) | the same | MIT, with exceptions listed in its file |
| [JSON for Modern C++](https://github.com/nlohmann/json) | part of llama.cpp | MIT |
| [cpp-httplib](https://github.com/yhirose/cpp-httplib), [xxHash](https://github.com/Cyan4973/xxHash), rotate-bits, [Wuffs](https://github.com/google/wuffs), [miniaudio](https://github.com/mackron/miniaudio), [subprocess.h](https://github.com/sheredom/subprocess.h) | parts of llama.cpp | MIT, BSD, Apache 2.0 or public domain, listed in their files |

The full texts are in the `licences` folder of each engine, under `Engines`. The `llama.cpp` folder is a changed copy of
llama.cpp, with its own licence and list of authors in it.

Models are not part of Localise. Each has its own licence, shown with its files on Find models where its publisher states one.
