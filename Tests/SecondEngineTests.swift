import Foundation

private let MIB: UInt64 = 1024 * 1024
private let GIB: UInt64 = 1024 * 1024 * 1024
private let SECOND = "macos-x86_64-metal-tier"

private func bigModel() -> GGUFInfo
{
    var info = GGUFInfo()
    info.architecture = "qwen4exp"
    info.blockCount = 40
    info.contextLength = 1_048_576
    info.embeddingLength = 2048
    info.headCount = 16
    info.headCountKV = 2
    info.keyLength = 128
    info.valueLength = 128
    info.expertCount = 256
    info.expertUsedCount = 8
    var layout = GGUFLayout()
    layout.blockBytes = Array(repeating: 800 * MIB, count: 40)
    layout.expertBytes = Array(repeating: 750 * MIB, count: 40)
    layout.inputBytes = 600 * MIB
    layout.outputBytes = 400 * MIB
    layout.tensorCount = 1
    info.layout = layout
    info.fileBytes = layout.totalBytes
    info.metadata["qwen4exp.nextn_predict_layers"] = .unsigned(1)
    info.layout?.hasDraftBlock = true
    return info
}

//The shipped Intel engine, with its tiered layering changed by the test
private func intel(tiered change: (inout [String: Any]) -> Void = { _ in }) throws -> Engine
{
    let file = URL(fileURLWithPath: TestRun.testsFolder).deletingLastPathComponent().appendingPathComponent("Engines/macos-x86_64-vulkan/engine.json")
    var json = try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as! [String: Any]
    json["expertModels"] = nil //Covered in ExpertLayeringTests
    var architectures = json["architectures"] as! [String: Any]
    var entry = architectures["qwen4exp"] as! [String: Any]
    entry["layouts"] = (entry["layouts"] as! [[String: Any]]).map
    { layout -> [String: Any] in
        var layout = layout
        if layout["id"] as? String == "tiered"
        {
            layout["name"] = "Tiered"
            change(&layout)
        }
        return layout
    }
    architectures["qwen4exp"] = entry
    json["architectures"] = architectures
    let manifest = try JSONDecoder().decode(EngineManifest.self, from: JSONSerialization.data(withJSONObject: json))
    return Engine(manifest: manifest, folder: file.deletingLastPathComponent())
}

@discardableResult
private func writeEngine(_ root: URL, folder: String, _ json: String, script: String = "exit 0", runnable: Bool = true) throws -> URL
{
    let home = root.appendingPathComponent(folder)
    try FileManager.default.createDirectory(at: home.appendingPathComponent("bin"), withIntermediateDirectories: true)
    try Data(json.utf8).write(to: home.appendingPathComponent("engine.json"))
    let server = home.appendingPathComponent("bin/llama-server")
    try ("#!/bin/sh\n" + script + "\n").write(to: server, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: runnable ? 0o755 : 0o644], ofItemAtPath: server.path)
    return home
}

//A second engine with its own card figures, arguments and environment
private let SECOND_JSON = """
{"id":"\(SECOND)","arch":"x86_64","backend":"metal","llamaCppVersion":"b1","name":"Metal tier","onlyForLayouts":true,"server":"bin/llama-server",
 "env":{"TIER_LIB":"${ENGINE_DIR}/lib","SHARED":"second"},"defaultArgs":["--cache-ram","0","--tier-readers","4"],
 "flashAttention":"on","threads":6,"gpu":{"vramMB":8176,"safeBudgetMB":7600},
 "architectures":{"qwen4exp":{"kvBytesPerContextToken":25600,"contextFixedMB":63,"computeMBByContext":{"8192":200},
   "draft":{"type":"draft-mtp","args":["--spec-type","draft-mtp"],"requiresMetadata":"qwen4exp.nextn_predict_layers"},
   "defaultLayout":"own","layouts":[{"id":"own","args":["--x"],"strategy":"processor"}]}}}
"""

private let SECOND_HELP = """
-t,    --threads N                      threads
-c,    --ctx-size N                     context
-fa,   --flash-attn [on|off|auto]       flash attention
-ngl,  --gpu-layers, --n-gpu-layers N   layers
--tier-mib N                            card memory for experts
--tier-readers N                        reading threads
-np,   --parallel N                     slots
--jinja, --no-jinja                     template
--cache-ram N                           cache
--spec-type none,draft-mtp              drafting
"""

private let NEW_ARGS = ["--gpu-layers", "99", "--tier-mib", "${TIER_MB}"]

//Copied from the tier engine's real --help
private let TIER_HELP = """
-t,    --threads N                      number of CPU threads to use during generation (default: -1)
-c,    --ctx-size N                     size of the prompt context (default: 0, 0 = loaded from model)
-fa,   --flash-attn [on|off|auto]       set Flash Attention use ('on', 'off', or 'auto', default: 'auto')
--repack, -nr, --no-repack              whether to enable weight repacking (default: enabled)
-lm,   --load-mode MODE                 model loading mode (default: auto)
-dev,  --device <dev1,dev2,..>          comma-separated list of devices to use for offloading (none = don't
-cmoe, --cpu-moe                        keep all Mixture of Experts (MoE) weights in the CPU
--moe-tier-mib N                        card memory in MiB for the tiered expert block: each expert layer is
-ngl,  --gpu-layers, --n-gpu-layers N   max. number of layers to store in VRAM, either an exact number,
-lv,   --verbosity, --log-verbosity N   Set the verbosity threshold. Messages with a higher verbosity will be
--spec-type none,draft-simple,draft-eagle3,draft-mtp,draft-dflash,ngram-simple
--spec-draft-n-vocab N                  draft from the first N tokens of the vocabulary only (default: 0 = all)
-cram, --cache-ram N                    set the maximum cache size in MiB (default: 8192, 0 for decision
--context-shift, --no-context-shift     whether to use context shift on infinite text generation (default:
-np,   --parallel N                     number of server slots (default: -1, -1 = auto)
--ui,  --webui, --no-ui, --no-webui     whether to enable Llama Chat, the built-in chat app (default: enabled)
--jinja, --no-jinja                     whether to use jinja template engine for chat (default: enabled)
"""

func runSecondEngineTests() async
{
    func start(_ main: Engine, pool: EnginePool, layering: String?, flash: Bool? = nil, drafting: Bool = true)
        -> (plan: LoadEstimate, engine: Engine, options: EngineArguments.Options, arguments: [String])
    {
        let info = bigModel()
        let budget = main.budget(ramBytes: 64 * GIB, cards: [], pool: pool)
        var choices = LoadChoices(layering: layering)
        choices.flashAttention = main.flashAttention(choice: flash)
        choices.flashChoice = flash
        choices.draftingWanted = drafting
        choices.drafting = drafting
        let plan = FitCalculator.plan(info: info, budget: budget, choices: choices)
        let engine = plan.companion?.engine ?? main
        var options = EngineArguments.Options(modelPath: "/m.gguf", port: 4000, contextLength: plan.contextLength, gpuLayers: plan.gpuLayers)
        options.flashAttention = EngineArguments.flashAttentionArgument(engine: engine, choice: flash)
        options.threads = EngineTuning.threads(user: nil, engine: engine, capped: engine.capsThreads(for: info), fast: 8, physical: 8)
        options.cpuExpertLayers = plan.cpuExpertLayers
        options.blockCount = info.blockCount
        EngineArguments.follow(plan, options: &options)
        if plan.companion?.drafts(info, wanted: drafting) ?? drafting, let draft = engine.draft(for: info)
        {
            options.draftType = draft.type
            options.draftArgs = draft.args ?? []
        }
        return (plan, engine, options, EngineArguments.build(engine: engine, options: options, capabilities: plan.companion?.capabilities ?? .unknown))
    }

    test("Second engine: a layering that names one is planned, started and given the environment of that engine")
    {
        let root = temporaryFolder("second")
        let home = try writeEngine(root, folder: SECOND, SECOND_JSON)
        let main = try intel
        {
            $0["engine"] = SECOND
            $0["args"] = NEW_ARGS
            $0["env"] = ["TIER_HOME": "${ENGINE_DIR}/tier", "SHARED": "layering"]
        }
        let found = EngineCatalogue.discover(in: [root])
        expectEqual(found.map(\.id), [SECOND])
        expectEqual(found.first?.label, "Metal tier")
        expectEqual(main.companionIDs, [SECOND])
        let pool = EnginePool(engines: [main] + found, help: [SECOND: .parse(help: SECOND_HELP)], arch: "x86_64")
        expectEqual(pool.companions(of: main).map(\.id), [SECOND])

        let tiered = start(main, pool: pool, layering: "tiered")
        expectEqual(tiered.engine.id, SECOND)
        expectEqual(tiered.plan.layoutID, "tiered")
        expectEqual(tiered.plan.strategy, .tiered)
        //The second engine's own figures, not the main engine's
        expectEqual(tiered.plan.budget(main: main.budget(ramBytes: 64 * GIB, cards: [])).gpuBytes, 7600 * MIB)
        expectEqual(tiered.plan.gpuWorkingBytes, 200 * MIB)
        expectEqual(tiered.plan.gpuBytes, (7600 - 256) * MIB)
        expect(tiered.plan.flashAttention)
        expect(tiered.plan.notes.first?.contains("Runs on its own engine, \(SECOND).") == true, "\(tiered.plan.notes)")
        let tier = tiered.plan.tierBytes / MIB
        expect(tier > 3000, "\(tier)")
        expectEqual(tiered.engine.serverURL.path, home.path + "/bin/llama-server")
        expectEqual(tiered.arguments, ["--model", "/m.gguf", "--host", "127.0.0.1", "--port", "4000", "--ctx-size", "8192",
                                       "--gpu-layers", "99", "--tier-mib", "\(tier)", "--spec-type", "draft-mtp", "--threads", "6", "--jinja",
                                       "--flash-attn", "on", "--parallel", "1", "--cache-ram", "0", "--tier-readers", "4"])
        //${ENGINE_DIR} is the second engine's folder, and nothing comes from the main engine
        let environment = EngineProcess.environment(engine: tiered.engine, options: tiered.options, base: ["PATH": "/bin"])
        expectEqual(environment, ["PATH": "/bin", "TIER_LIB": home.path + "/lib", "SHARED": "layering", "TIER_HOME": home.path + "/tier"])
        let chosen = start(main, pool: pool, layering: "tiered", flash: false, drafting: false)
        expect(!chosen.plan.flashAttention && chosen.arguments.contains("off") && !chosen.arguments.contains("--spec-type"))

        let alone = try intel()
        for layering in [nil, "processor-draft", "card-shared"] as [String?]
        {
            let with = start(main, pool: pool, layering: layering)
            let without = start(alone, pool: EnginePool(), layering: layering)
            expectEqual(with.engine.id, "macos-x86_64-vulkan")
            expectEqual(with.arguments, without.arguments)
            expectEqual(with.plan, without.plan)
        }
        expect(tiered.options != start(main, pool: pool, layering: "card-shared").options)
    }

    //Figures come from the shipped engine.json files, so changing one there does not break this
    test("The two shipped Intel engines: the tiered layering's command line, and the card's memory at three contexts")
    {
        let engines = URL(fileURLWithPath: TestRun.testsFolder).deletingLastPathComponent().appendingPathComponent("Engines")
        func shipped(_ id: String) throws -> Engine
        {
            let file = engines.appendingPathComponent(id + "/engine.json")
            return Engine(manifest: try JSONDecoder().decode(EngineManifest.self, from: Data(contentsOf: file)), folder: file.deletingLastPathComponent())
        }
        let main = try shipped("macos-x86_64-vulkan")
        //The program is not in the repository, so use a stand-in
        let root = temporaryFolder("shipped")
        try writeEngine(root, folder: SECOND, String(contentsOf: engines.appendingPathComponent(SECOND + "/engine.json"), encoding: .utf8))
        let found = EngineCatalogue.discover(in: [root])
        guard let second = found.first else { expect(false, "the tier engine's engine.json cannot be read"); return }
        expect(second.id == SECOND && second.manifest.onlyForLayouts?.value == true && second.manifest.arch == "x86_64" && second.backend == "metal")
        expectEqual(main.companionIDs, [SECOND])
        for order in [[main, second], [second, main]] { expectEqual(EngineCatalogue.helpers(among: order, arch: "x86_64"), [SECOND]) }
        expect(second.locksFlashAttention && !second.flashAttention(choice: true), "flash attention is off whatever the user chose")
        var info = expertModel()
        info.metadata["qwen4exp.nextn_predict_layers"] = .unsigned(1)
        info.layout?.hasDraftBlock = true
        expect(second.capsThreads(for: info))
        expectEqual(second.manifest.reasoning, main.manifest.reasoning, "both are driven the same way")

        let pool = EnginePool(engines: [main, second], help: [SECOND: .parse(help: TIER_HELP)], arch: "x86_64")
        let budget = main.budget(ramBytes: 64 * GIB, cards: [], pool: pool)
        expectEqual(budget.tuning["qwen4exp"]?.withheld, [], "every option it is given is in its help")
        let layering = budget.tuning["qwen4exp"]?.layouts.first { $0.id == "tiered" }
        expect(layering?.experimental == true && layering?.name.isEmpty == false && layering?.summary.isEmpty == false)
        let own = second.tuning["qwen4exp"]

        var tiers: [UInt64] = []
        for context in [8192, 16384, 32768]
        {
            var choices = LoadChoices(layering: "tiered")
            choices.contextLength = context
            choices.flashAttention = false
            choices.drafting = true
            let plan = FitCalculator.plan(info: info, budget: budget, choices: choices)
            expectEqual(plan.companion?.engine.id, SECOND)
            expectEqual(plan.contextLength, context)
            expectEqual(plan.verdict, .partlyOnCPU, "\(plan.notes)")

            var options = EngineArguments.Options(modelPath: "/m.gguf", port: 4000, contextLength: plan.contextLength, gpuLayers: plan.gpuLayers)
            options.flashAttention = EngineArguments.flashAttentionArgument(engine: second, choice: nil)
            options.threads = EngineTuning.threads(user: nil, engine: second, capped: true, fast: 8, physical: 8)
            EngineArguments.follow(plan, options: &options)
            options.draftType = second.draft(for: info)?.type
            options.draftArgs = second.draft(for: info)?.args ?? []
            let arguments = EngineArguments.build(engine: second, options: options, capabilities: .parse(help: TIER_HELP))
            let given = arguments.firstIndex(of: "--moe-tier-mib").flatMap { UInt64(arguments[$0 + 1]) } ?? 0
            expectEqual(arguments, ["--model", "/m.gguf", "--host", "127.0.0.1", "--port", "4000", "--ctx-size", "\(context)",
                                    "--device", "MTL0", "-ngl", "99", "--cpu-moe", "--no-repack", "--load-mode", "none", "-fa", "off", "--moe-tier-mib", "\(given)",
                                    "--spec-type", "draft-mtp", "--spec-draft-n-vocab", "100000", "--threads", "8", "--no-webui", "--jinja", "--no-context-shift", "--parallel", "1", "-lv", "4", "--cache-ram", "0"])

            //2,480 MiB of weights measured on the card
            let cache = (own?.cacheBytesPerToken ?? 0) * UInt64(context) + (own?.cacheFixedBytes ?? 0)
            let working = own?.workingBytesByContext[context] ?? 0
            expect(cache > 0 && working > 0, "engine.json has a figure of its own for a context of \(context)")
            let used = 2480 * MIB + cache + working + (own?.draftCardBytes ?? 0) + given * MIB
            expect(used <= 7150 * MIB, "\(used / MIB) MiB at a context of \(context)")
            expect(used >= (7150 - 256 - 2) * MIB, "and no more is left over than the margin: \(used / MIB) MiB at \(context)")
            expect(plan.gpuBytes <= 7150 * MIB && given >= 256, "\(given) MiB of experts at \(context)")
            tiers.append(given)
            let environment = EngineProcess.environment(engine: second, options: options, base: [:])
            expect(!environment.keys.contains { $0.hasPrefix("GGML_VK") || $0.hasPrefix("MVK") }, "nothing comes from the main engine")
            expect(!environment.values.contains { $0.contains("${") }, "no placeholder is left for the engine to trip over")
            expectEqual(environment["LLAMA_MOE_TIER_WARM"], AppInfo.dataFolder.path + "/tier", "it starts with the experts that were busy last time")
        }
        expectEqual(tiers, tiers.sorted(by: >), "a longer context leaves a smaller tier")

        var choices = LoadChoices(layering: "tiered")
        choices.contextLength = 196608
        expectEqual(FitCalculator.plan(info: info, budget: budget, choices: choices).verdict, .tooBig)
        expectEqual(FitCalculator.plan(info: info, budget: budget).layoutID, "processor-draft")
    }

    test("Engine folders: ${DATA_DIR} is the app's data folder, wherever that is, and never leads out of it")
    {
        let before = getenv("LOCALISE_HOME").map { String(cString: $0) }
        defer { if let before { setenv("LOCALISE_HOME", before, 1) } else { unsetenv("LOCALISE_HOME") } }
        let home = temporaryFolder("data home")
        setenv("LOCALISE_HOME", home.path, 1)
        let engine = URL(fileURLWithPath: "/engines/e")
        func fill(_ text: String) -> String { EnginePaths.fill(text, engine: engine) }
        expectEqual(fill("${DATA_DIR}/tier"), home.path + "/tier")
        expectEqual(fill("${DATA_DIR}"), home.path)
        expectEqual(fill("--store=${DATA_DIR}/a/b"), "--store=" + home.path + "/a/b")
        expectEqual(fill("${ENGINE_DIR}/lib"), "/engines/e/lib")
        expectEqual(fill("plain"), "plain")
        let other = temporaryFolder("data-other")
        setenv("LOCALISE_HOME", other.path, 1)
        expectEqual(fill("${DATA_DIR}/tier"), other.path + "/tier")

        //A path that leads outside the data folder is left as written and nothing is made
        let outside = ["${DATA_DIR}/../x", "${DATA_DIR}/a/../../x", "${DATA_DIR}/..", "${DATA_DIR}-other/x", "${DATA_DIR}..", "/tmp${DATA_DIR}", "../${DATA_DIR}/x",
                       "${DATA_DIR}/a:${DATA_DIR}/b", "--store=${DATA_DIR}/../x", "${ENGINE_DIR}${DATA_DIR}"]
        for value in outside
        {
            expect(EnginePaths.isRefused(value), value)
            expect(fill(value).contains("${DATA_DIR}"), value)
            var said = ""
            do { try EnginePaths.prepareFolders(namedIn: [value]) } catch { said = error.localizedDescription }
            expect(said.contains("outside the app's data folder"), "\(value): \(said)")
        }
        expectEqual(try FileManager.default.contentsOfDirectory(atPath: other.path), [])

        try EnginePaths.prepareFolders(namedIn: ["${DATA_DIR}/tier", "--store=${DATA_DIR}/a/b", "${DATA_DIR}", "/elsewhere", "${ENGINE_DIR}/x"])
        try Data("kept".utf8).write(to: other.appendingPathComponent("tier/file"))
        try EnginePaths.prepareFolders(namedIn: ["${DATA_DIR}/tier"])
        expectEqual(try String(contentsOf: other.appendingPathComponent("tier/file"), encoding: .utf8), "kept")
        expect(FileManager.default.fileExists(atPath: other.path + "/a/b"))
        //A link cannot lead outside either
        let away = temporaryFolder("away")
        try FileManager.default.createSymbolicLink(at: other.appendingPathComponent("link"), withDestinationURL: away)
        for value in ["${DATA_DIR}/link", "${DATA_DIR}/link/deeper"]
        {
            do { try EnginePaths.prepareFolders(namedIn: [value]); expect(false, value) } catch { }
        }
        expectEqual(try FileManager.default.contentsOfDirectory(atPath: away.path), [], "nothing was made through the link")
        //The data folder itself can be reached through a link
        let through = temporaryFolder("through").appendingPathComponent("home")
        try FileManager.default.createSymbolicLink(at: through, withDestinationURL: other)
        setenv("LOCALISE_HOME", through.path, 1)
        try EnginePaths.prepareFolders(namedIn: ["${DATA_DIR}/new"])
        expect(FileManager.default.fileExists(atPath: other.path + "/new"))
        try Data().write(to: other.appendingPathComponent("file"))
        do { try EnginePaths.prepareFolders(namedIn: ["${DATA_DIR}/file"]); expect(false, "a file is no folder") }
        catch { expect(error.localizedDescription.contains("could not be made"), error.localizedDescription) }
    }

    test("Engine folders: the folder is there before the engine starts, and one that leads out stops it from starting")
    {
        let before = getenv("LOCALISE_HOME").map { String(cString: $0) }
        defer { if let before { setenv("LOCALISE_HOME", before, 1) } else { unsetenv("LOCALISE_HOME") } }
        let home = temporaryFolder("data-start")
        setenv("LOCALISE_HOME", home.path, 1)
        let root = temporaryFolder("starts")
        //The stand-in writes to both folders, like the real engine's warm start file
        let script = "echo engine > \"$OWN/made\"; echo layering > \"$LAYERING/made\"; echo ran > '\(root.path)/ran'"
        func engine(_ own: String) throws -> Engine
        {
            try writeEngine(root, folder: "e", "{\"id\":\"e\",\"arch\":\"x86_64\",\"backend\":\"metal\",\"server\":\"bin/llama-server\",\"env\":{\"OWN\":\"\(own)\"}}", script: script)
            return EngineCatalogue.discover(in: [root])[0]
        }
        let main = try intel { $0["engine"] = nil; $0["env"] = ["LAYERING": "${DATA_DIR}/for/layering"] }
        let plan = start(main, pool: EnginePool(), layering: "tiered").plan
        var options = EngineArguments.Options(modelPath: "/m.gguf", port: 1, contextLength: 8192, gpuLayers: 41)
        EngineArguments.follow(plan, options: &options)
        let good = EngineProcess(engine: try engine("${DATA_DIR}/tier"), options: options, pidFile: root.appendingPathComponent("engine.pid"))
        expect(!FileManager.default.fileExists(atPath: home.path + "/tier"), "not before it is needed")
        try good.start()
        for _ in 0..<100 where good.isRunning { usleep(50_000) }
        good.cleanUpAfterExit()
        expectEqual(try? String(contentsOfFile: home.path + "/tier/made", encoding: .utf8), "engine\n")
        expectEqual(try? String(contentsOfFile: home.path + "/for/layering/made", encoding: .utf8), "layering\n")

        try FileManager.default.removeItem(at: root.appendingPathComponent("ran"))
        let bad = EngineProcess(engine: try engine("${DATA_DIR}/../tier"), options: options, pidFile: root.appendingPathComponent("engine.pid"))
        do { try bad.start(); expect(false, "it was started") }
        catch { expect(error.localizedDescription.contains("outside the app's data folder"), error.localizedDescription) }
        expect(!bad.isRunning && !FileManager.default.fileExists(atPath: root.path + "/ran"))

        //A layering that leads outside the data folder is not offered
        for change in [{ $0["env"] = ["A": "${DATA_DIR}/../x"] }, { $0["args"] = ["--moe-tier-mib", "${TIER_MB}", "--store", "${DATA_DIR}/../x"] }] as [(inout [String: Any]) -> Void]
        {
            let saved = start(try intel { $0["engine"] = nil; change(&$0) }, pool: EnginePool(), layering: "tiered")
            expectEqual(saved.plan.layoutID, "processor-draft")
            expectEqual(saved.plan.notes.last, "Automatic is used, because Tiered names a folder outside the app's data folder.")
        }
        let stored = start(try intel { $0["engine"] = nil; $0["args"] = ["--moe-tier-mib", "${TIER_MB}", "--store", "${DATA_DIR}/s"] }, pool: EnginePool(), layering: "tiered")
        expect(stored.arguments.contains(home.path + "/s"), "\(stored.arguments)")
    }

    test("Second engine: until it has been asked for its options it is taken on trust")
    {
        let root = temporaryFolder("trust")
        try writeEngine(root, folder: "x", SECOND_JSON)
        let main = try intel { $0["engine"] = SECOND; $0["args"] = NEW_ARGS }
        let pool = EnginePool(engines: EngineCatalogue.discover(in: [root]), arch: "x86_64")
        let early = start(main, pool: pool, layering: "tiered")
        expectEqual(early.engine.id, SECOND)
        expectEqual(early.plan.companion?.capabilities, .unknown)
    }

    test("Second engine: one that is missing or no good is not offered, and a saved choice says why it is Automatic")
    {
        let root = temporaryFolder("no-good")
        try writeEngine(root, folder: "good", SECOND_JSON)
        let good = EngineCatalogue.discover(in: [root])
        let main = try intel { $0["engine"] = SECOND; $0["args"] = NEW_ARGS }
        let automatic = start(try intel(), pool: EnginePool(), layering: nil)

        func check(_ pool: EnginePool, _ reason: String, main: Engine, line: Int = #line)
        {
            let entry = main.budget(ramBytes: 64 * GIB, cards: [], pool: pool).tuning["qwen4exp"]
            expectEqual(entry?.layouts.map(\.id), ["processor-draft", "card-shared"], "not offered", line: line)
            let saved = start(main, pool: pool, layering: "tiered")
            expectEqual(saved.arguments, automatic.arguments, "falls back to Automatic", line: line)
            expectEqual(saved.engine.id, "macos-x86_64-vulkan", line: line)
            expectEqual(saved.plan.notes.last, "Automatic is used, because \(reason).", line: line)
            expectEqual(saved.plan.notes.count, 2, "said once", line: line)
            expectEqual(start(main, pool: pool, layering: nil).plan.notes.count, 1, "nothing to say when it was not chosen", line: line)
        }
        let needs = "Tiered needs the engine \"\(SECOND)\", "
        check(EnginePool(engines: [], arch: "x86_64"), needs + "which is not installed", main: main)
        check(EnginePool(engines: good, arch: "arm64"), needs + "which is for another kind of Mac", main: main)
        let broken = temporaryFolder("broken-second")
        try writeEngine(broken, folder: "x", SECOND_JSON, runnable: false)
        check(EnginePool(engines: EngineCatalogue.discover(in: [broken]), arch: "x86_64"), needs + "whose program is missing or cannot be run", main: main)
        //The help lacks the option, cannot be read, or never came
        let old = EngineCapabilities.parse(help: SECOND_HELP.replacingOccurrences(of: "--tier-mib", with: "--tier-size"))
        check(EnginePool(engines: good, help: [SECOND: old], arch: "x86_64"), needs + "which does not have the option --tier-mib", main: main)
        check(EnginePool(engines: good, help: [SECOND: .parse(help: "hello")], arch: "x86_64"), needs + "which does not list its options", main: main)
        check(EnginePool(engines: good, help: [SECOND: EngineCapabilities(failure: "It crashed.")], arch: "x86_64"), needs + "which does not run on this Mac", main: main)
        let pool = EnginePool(engines: good, arch: "x86_64")
        for wrong in [7, "", ["a"], true] as [Any]
        {
            check(pool, "Tiered does not say properly which engine it needs", main: try intel { $0["engine"] = wrong; $0["args"] = NEW_ARGS })
        }
        let budget = main.budget(ramBytes: 64 * GIB, cards: [], pool: EnginePool(arch: "x86_64"))
        let byHand = FitCalculator.plan(info: bigModel(), budget: budget, choices: LoadChoices(gpuLayers: 0, layering: "tiered"))
        expect(!byHand.notes.contains { $0.contains("Automatic is used") })
    }

    test("Second engine: no key, a null key or the engine's own id leaves everything as it was")
    {
        let plain = start(try intel { $0["engine"] = nil }, pool: EnginePool(), layering: "tiered")
        expect(plain.plan.companion == nil && plain.plan.layoutID == "tiered")
        for same in [NSNull(), "macos-x86_64-vulkan"] as [Any]
        {
            let main = try intel { $0["engine"] = same }
            expect(main.companionIDs.isEmpty)
            let again = start(main, pool: EnginePool(engines: [main], arch: "x86_64"), layering: "tiered")
            expectEqual(again.arguments, plain.arguments)
            expectEqual(again.plan, plain.plan)
        }
        let json = "{\"id\":\"odd\",\"arch\":\"arm64\",\"backend\":\"vulkan\",\"server\":\"s\",\"name\":5,\"onlyForLayouts\":\"yes\"}"
        let odd = Engine(manifest: try JSONDecoder().decode(EngineManifest.self, from: Data(json.utf8)), folder: URL(fileURLWithPath: "/tmp"))
        expect(odd.label == "Vulkan" && odd.manifest.onlyForLayouts?.value == nil)
    }

    test("Second engine: Automatic never means an experimental layering on another engine, but may mean a settled one")
    {
        let root = temporaryFolder("default")
        try writeEngine(root, folder: "x", SECOND_JSON)
        let pool = EnginePool(engines: EngineCatalogue.discover(in: [root]), arch: "x86_64")
        func usual(experimental: Bool, pool: EnginePool) throws -> LoadEstimate
        {
            var main = try intel { $0["engine"] = SECOND; $0["args"] = NEW_ARGS; $0["experimental"] = experimental }
            main.manifest.architectures?.value?["qwen4exp"]?.value?.defaultLayout = Lenient("tiered")
            return start(main, pool: pool, layering: nil).plan
        }
        expectEqual(try usual(experimental: true, pool: pool).strategy, .processorPreferred)
        expectEqual(try usual(experimental: false, pool: pool).companion?.engine.id, SECOND)
        expectEqual(try usual(experimental: false, pool: EnginePool(arch: "x86_64")).strategy, .processorPreferred, "and the processor again once that engine is gone")
    }

    test("Two engines for one Mac: the one that only runs a layering is never the Mac's engine")
    {
        //The second engine is listed first on purpose, order must not decide
        func engines(flagged: Bool, named: Bool) throws -> [Engine]
        {
            let root = temporaryFolder("two")
            let layouts = named ? ",\"architectures\":{\"m\":{\"layouts\":[{\"id\":\"t\",\"args\":[\"--x\"],\"strategy\":\"tiered\",\"engine\":\"second\"}]}}" : ""
            try writeEngine(root, folder: "z-main", "{\"id\":\"main\",\"arch\":\"x86_64\",\"backend\":\"vulkan\",\"server\":\"bin/llama-server\"\(layouts)}")
            try writeEngine(root, folder: "a-second", "{\"id\":\"second\",\"arch\":\"x86_64\",\"backend\":\"metal\",\"server\":\"bin/llama-server\"\(flagged ? ",\"onlyForLayouts\":true" : "")}")
            return EngineCatalogue.discover(in: [root])
        }
        let flagged = try engines(flagged: true, named: false)
        expectEqual(flagged.map(\.id), ["second", "main"])
        expectEqual(EngineCatalogue.choose(from: flagged, arch: "x86_64")?.id, "main")
        expectEqual(EngineCatalogue.choose(from: flagged, preferredID: "second", arch: "x86_64")?.id, "main", "nor can a setting make it so")
        expectEqual(EngineCatalogue.selectable(flagged, arch: "x86_64").map(\.id), ["main"], "Settings does not list it")
        let named = try engines(flagged: false, named: true)
        expectEqual(EngineCatalogue.choose(from: named, arch: "x86_64")?.id, "main")
        expectEqual(EngineCatalogue.choose(from: named, preferredID: "second", arch: "x86_64")?.id, "second", "an ordinary engine may still be picked by hand")
        expectEqual(EngineCatalogue.choose(from: try engines(flagged: false, named: false), arch: "x86_64")?.id, "second", "with nothing said, the first by folder name, as before")
        let alone = flagged.filter { $0.id == "second" }
        expect(EngineCatalogue.choose(from: alone, arch: "x86_64") == nil)
        expect(EngineCatalogue.whyNone(among: alone, arch: "x86_64").contains("only runs one layering"), EngineCatalogue.whyNone(among: alone, arch: "x86_64"))
        //The second engine must not step in when the main one is missing
        let gone = flagged.map { engine -> Engine in var engine = engine; if engine.id == "main" { engine.manifest.server = "gone" }; return engine }
        expect(EngineCatalogue.choose(from: gone, arch: "x86_64") == nil && EngineCatalogue.whyNone(among: gone, arch: "x86_64").contains("\"main\""))
        //Two that name each other are both kept, so the Mac still has an engine
        let circle = named.map
        { engine -> Engine in
            var engine = engine
            if engine.id == "second" { engine.manifest.architectures = named.first { $0.id == "main" }?.manifest.architectures
                engine.manifest.architectures?.value?["m"]?.value?.layouts?.value?[0].value?.engine = Lenient("main") }
            return engine
        }
        expect(EngineCatalogue.choose(from: circle, arch: "x86_64") != nil)
    }

    await asyncTest("Second engine: an experimental one that dies during a reply keeps the text and offers Automatic")
    {
        let root = temporaryFolder("dies")
        let stub = TestRun.testsFolder + "/stub_engine.py"
        let make = Process()
        make.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        make.arguments = [stub, "--make", root.path]
        try make.run()
        make.waitUntilExit()
        let engines = EngineCatalogue.discover(in: [root.appendingPathComponent("Engines")])
        guard let main = EngineCatalogue.choose(from: engines), let second = engines.first(where: { $0.id == "fast-second" }) else
        {
            expect(false, "the pretend engines were not made: \(engines.map(\.id))")
            return
        }
        expectEqual(main.id, "main")
        let help = EngineProcess.probe(second)
        expect(help.supports("--tier-mib") && help.failure == nil && !EngineProcess.probe(main).supports("--tier-mib"))
        let model = root.appendingPathComponent("models/stub/Stub-MoE-GGUF/Stub-MoE-Q4_K_M.gguf")
        let info = try GGUF.read(url: model)
        expect(info.loadBlocker == nil && info.isMixtureOfExperts, info.loadBlocker ?? "")
        let pool = EnginePool(engines: engines, help: [second.id: help])
        let budget = main.budget(ramBytes: 64 * GIB, cards: [], capabilities: EngineProcess.probe(main), pool: pool)
        let plan = FitCalculator.plan(info: info, budget: budget, choices: LoadChoices(layering: "tiered"))
        guard let companion = plan.companion else { expect(false, "\(plan.notes)"); return }
        expectEqual(plan.verdict, .partlyOnCPU)

        var options = EngineArguments.Options(modelPath: model.path, port: EngineProcess.freePort(), contextLength: plan.contextLength, gpuLayers: plan.gpuLayers)
        EngineArguments.follow(plan, options: &options)
        let process = EngineProcess(engine: companion.engine, options: options, capabilities: companion.capabilities, pidFile: root.appendingPathComponent("engine.pid"))
        try process.start()
        defer { process.stopAndWait() }
        _ = try await process.waitUntilReady(timeout: 20)
        let log = TurnLog()
        await ChatRunner.run(baseURL: process.baseURL, modelName: "stub", systemPrompt: nil, history: [ChatMessage(role: .user, content: "Hello")], tools: [],
                             sampling: SamplingSettings(), hooks: ChatHooks(onEvent: { log.add($0) }, approve: { _ in .deny }, execute: { _ in ToolOutcome(text: "") }))
        expectEqual(log.saved.count, 1)
        expectEqual(log.saved.first?.content, "This reply came ", "what had arrived is kept")
        expect(log.saved.first?.error != nil, "and is marked as cut off")
        for _ in 0..<100 where process.isRunning { try await Task.sleep(nanoseconds: 50_000_000) }
        let reason = process.ending(whileLoading: false) ?? "still running"
        let said = EngineFailure.describe(reason, layering: plan.layering)
        expect(said.hasPrefix("Tiered, which is experimental, failed. The engine crashed (signal 6)."), said)
        expect(!process.wasStopped, "it ended by itself")
        process.cleanUpAfterExit()
    }

    test("Experimental layering: when the way back to Automatic is offered")
    {
        var layering = LayoutTuning(id: "tiered", name: "Tiered", strategy: .tiered, args: ["--x"])
        expectEqual(EngineFailure.describe("It stopped.", layering: layering), "It stopped.", "a settled layering is not blamed")
        expect(!EngineFailure.offersAutomatic(layering: layering, chosen: "tiered"))
        layering.experimental = true
        expectEqual(EngineFailure.describe("It stopped.", layering: layering), "Tiered, which is experimental, failed. It stopped.")
        expect(EngineFailure.offersAutomatic(layering: layering, chosen: "tiered"))
        expect(!EngineFailure.offersAutomatic(layering: layering, chosen: nil), "Automatic itself led here: going back would only do it again")
        expect(!EngineFailure.offersAutomatic(layering: nil, chosen: "tiered"))
        expectEqual(EngineFailure.describe("It stopped.", layering: nil), "It stopped.")
        expect(!EngineFailure.blamesLayering(EngineError.portInUse(1)) && !EngineFailure.blamesLayering(EngineError.wrongServer(port: 1)))
        expect(EngineFailure.blamesLayering(EngineError.timedOut) && EngineFailure.blamesLayering(EngineError.stopped(reason: "", log: "")))
    }
}
