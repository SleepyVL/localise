import Foundation

//Headers written the way real model files are, with no weights behind them. Shapes are the published ones, sizes come out near the real downloads
struct MadeUpModel
{
    static let Q8: UInt32 = 8, Q4K: UInt32 = 12, Q5K: UInt32 = 16, Q6K: UInt32 = 14, MXFP4: UInt32 = 39, F32: UInt32 = 0

    var name: String
    var architecture: String
    var blocks: Int
    var width: Int
    var heads: Int
    var cacheHeads: [Int] //One for each layer, zero where a layer has no cache
    var key: Int
    var value: Int
    var vocabulary: Int
    var trained: Int
    var experts = 0
    var used = 0
    var expertWidth = 0
    var expertNames = ["gate", "down", "up"]
    var lead = 0 //First layers without experts
    var expertLayers: Set<Int>? //nil for every layer after the lead
    var denseWidth = 0 //Zero for no ordinary part
    var weights = MadeUpModel.Q4K
    var tableWeights = MadeUpModel.Q4K
    var sharedWidth = 0
    var window = 0
    var windowed: [Bool] = [] //Which layers only remember the window
    var writesPattern = true
    var keyWindowed = 0
    var draft = false
    var numbers: [String: Int] = [:]
    var stateBytes = 0 //The fixed state of all layers together

    var saysEveryHead = false //The header gives one figure, and an interval says which layers have a cache
    var known = true //False when the engine has never heard of it

    //What the engine would really set aside, worked out from the shape and not from the header
    func cacheBytes(_ context: Int, step: Int = 512) -> UInt64
    {
        var total = stateBytes
        for block in 0..<blocks
        {
            let small = windowed.isEmpty ? false : windowed[block]
            let cells = small ? min(context, (window + step + 255) / 256 * 256) : context
            total += cacheHeads[block] * (small && keyWindowed > 0 ? keyWindowed * 2 : key + value) * 2 * cells
        }
        return UInt64(total)
    }

    private static func bytes<T: FixedWidthInteger>(_ value: T) -> Data { withUnsafeBytes(of: value.littleEndian) { Data($0) } }
    private static func text(_ value: String) -> Data { bytes(UInt64(value.utf8.count)) + Data(value.utf8) }

    var header: Data
    {
        var pairs: [Data] = [Self.text("general.architecture") + Self.bytes(UInt32(8)) + Self.text(architecture)]
        func number(_ key: String, _ value: Int) { pairs.append(Self.text("\(architecture).\(key)") + Self.bytes(UInt32(4)) + Self.bytes(UInt32(value))) }
        func list(_ key: String, _ type: UInt32, _ items: [Data])
        {
            pairs.append(Self.text("\(architecture).\(key)") + Self.bytes(UInt32(9)) + Self.bytes(type) + Self.bytes(UInt64(items.count)) + items.reduce(Data(), +))
        }
        number("block_count", blocks)
        number("context_length", trained)
        number("embedding_length", width)
        number("attention.head_count", heads)
        if saysEveryHead { number("attention.head_count_kv", cacheHeads.max() ?? 0) }
        else if Set(cacheHeads).count == 1 { number("attention.head_count_kv", cacheHeads[0]) }
        else { list("attention.head_count_kv", 5, cacheHeads.map { Self.bytes(Int32($0)) }) }
        number("attention.key_length", key)
        number("attention.value_length", value)
        if experts > 0 { number("expert_count", experts); number("expert_used_count", used) }
        if window > 0 { number("attention.sliding_window", window) }
        if !windowed.isEmpty, writesPattern { list("attention.sliding_window_pattern", 7, windowed.map { Data([$0 ? 1 : 0]) }) }
        if keyWindowed > 0 { number("attention.key_length_swa", keyWindowed); number("attention.value_length_swa", keyWindowed) }
        if draft { number("nextn_predict_layers", 1) }
        for (key, value) in numbers.sorted(by: { $0.key < $1.key }) { number(key, value) }

        var tensors: [(String, [Int], UInt32)] = [("token_embd.weight", [width, vocabulary], tableWeights), ("output.weight", [width, vocabulary], tableWeights),
                                                  ("output_norm.weight", [width], Self.F32)]
        for block in 0..<blocks
        {
            func add(_ name: String, _ shape: [Int], _ type: UInt32) { tensors.append(("blk.\(block).\(name).weight", shape, type)) }
            add("attn_norm", [width], Self.F32)
            if cacheHeads[block] > 0
            {
                add("attn_q", [width, heads * key], weights == Self.MXFP4 ? Self.Q8 : weights)
                add("attn_k", [width, cacheHeads[block] * key], weights == Self.MXFP4 ? Self.Q8 : weights)
                add("attn_v", [width, cacheHeads[block] * value], weights == Self.MXFP4 ? Self.Q8 : weights)
                add("attn_output", [heads * value, width], weights == Self.MXFP4 ? Self.Q8 : weights)
            }
            else if expertLayers?.contains(block) != true { add("ssm_in", [width, saysEveryHead ? width * 4 + width / 2 : width * 4], weights) }
            let holds = experts > 0 && (expertLayers?.contains(block) ?? (block >= lead))
            if holds
            {
                add("ffn_gate_inp", [width, experts], Self.F32)
                for name in expertNames
                {
                    let wide = name == "gate_up" ? expertWidth * 2 : expertWidth
                    add("ffn_\(name)_exps", name == "down" ? [expertWidth, width, experts] : [width, wide, experts], weights)
                }
                if sharedWidth > 0 { for name in ["gate", "down", "up"] { add("ffn_\(name)_shexp", [width, sharedWidth], weights) } }
            }
            if denseWidth > 0, !holds || architecture == "gemma4", expertLayers == nil { for name in ["gate", "down", "up"] { add("ffn_\(name)", [width, denseWidth], weights) } }
        }
        if draft { tensors.append(("blk.\(blocks - 1).nextn.eh_proj.weight", [width * 2, width], weights)) }

        var data = Data("GGUF".utf8) + Self.bytes(UInt32(3)) + Self.bytes(UInt64(tensors.count)) + Self.bytes(UInt64(pairs.count))
        for pair in pairs { data.append(pair) }
        for (name, shape, type) in tensors
        {
            data.append(Self.text(name) + Self.bytes(UInt32(shape.count)))
            for size in shape { data.append(Self.bytes(UInt64(size))) }
            data.append(Self.bytes(type) + Self.bytes(UInt64(0)))
        }
        return data
    }

    func info() throws -> GGUFInfo
    {
        let file = temporaryFolder("header").appendingPathComponent("model.gguf")
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        try header.write(to: file)
        var info = try GGUF.read(url: file)
        (info.shortBy, info.fileBytes) = (0, info.layout?.totalBytes ?? 0) //There are no weights on purpose
        return info
    }

    private static func every(_ blocks: Int, _ heads: Int, at layers: Set<Int>) -> [Int] { (0..<blocks).map { layers.contains($0) ? heads : 0 } }

    static let all: [MadeUpModel] = [gptOss("gpt-oss 20B", blocks: 24, experts: 32), gptOss("gpt-oss 120B", blocks: 36, experts: 128), glmFlash, gemma26, lfm8, lfm24, nemotron, kimi, qwen27, llama70,
                                     granite, graniteTiny, olmoe, unheard]

    static func gptOss(_ name: String, blocks: Int, experts: Int) -> MadeUpModel
    {
        MadeUpModel(name: name, architecture: "gpt-oss", blocks: blocks, width: 2880, heads: 64, cacheHeads: Array(repeating: 8, count: blocks), key: 64, value: 64,
                    vocabulary: 201_088, trained: 131_072, experts: experts, used: 4, expertWidth: 2880, weights: MXFP4, tableWeights: Q8,
                    window: 128, windowed: (0..<blocks).map { $0 % 2 == 0 }, writesPattern: false)
    }
    static let glmFlash = MadeUpModel(name: "GLM-4.7-Flash", architecture: "deepseek2", blocks: 47, width: 2048, heads: 20, cacheHeads: Array(repeating: 1, count: 47), key: 576, value: 512,
                                      vocabulary: 154_880, trained: 202_752, experts: 64, used: 4, expertWidth: 1536, lead: 1, denseWidth: 10_240, sharedWidth: 1536)
    static let gemma26 = MadeUpModel(name: "Gemma 4 26B A4B", architecture: "gemma4", blocks: 30, width: 2816, heads: 8, cacheHeads: (0..<30).map { $0 % 6 == 5 ? 2 : 8 }, key: 512, value: 512,
                                     vocabulary: 262_144, trained: 262_144, experts: 128, used: 8, expertWidth: 704, expertNames: ["gate_up", "down"], denseWidth: 2112,
                                     window: 1024, windowed: (0..<30).map { $0 % 6 != 5 }, keyWindowed: 256)
    static let lfm8 = MadeUpModel(name: "LFM2.5 8B A1B", architecture: "lfm2moe", blocks: 24, width: 2048, heads: 32, cacheHeads: every(24, 8, at: [2, 6, 10, 14, 18, 21]), key: 64, value: 64,
                                  vocabulary: 128_000, trained: 128_000, experts: 32, used: 4, expertWidth: 1792, lead: 2, denseWidth: 7168, numbers: ["shortconv.l_cache": 3], stateBytes: 18 * 2048 * 2 * 4)
    static let lfm24 = MadeUpModel(name: "LFM2.5 24B A2B", architecture: "lfm2moe", blocks: 40, width: 2048, heads: 32, cacheHeads: every(40, 8, at: [2, 6, 10, 14, 18, 22, 26, 30, 34, 38]), key: 64, value: 64,
                                   vocabulary: 65_536, trained: 128_000, experts: 64, used: 4, expertWidth: 1536, lead: 2, denseWidth: 7168, numbers: ["shortconv.l_cache": 3], stateBytes: 30 * 2048 * 2 * 4)
    //23 layers of experts, 23 of state and 6 of attention
    static let nemotron = MadeUpModel(name: "Nemotron 3 Nano 30B", architecture: "nemotron_h_moe", blocks: 52, width: 2688, heads: 32, cacheHeads: every(52, 2, at: [8, 18, 26, 34, 42, 50]), key: 128, value: 128,
                                      vocabulary: 131_072, trained: 1_048_576, experts: 128, used: 6, expertWidth: 1856, expertNames: ["down", "up"],
                                      expertLayers: Set((0..<52).filter { $0 % 2 == 1 }.prefix(23)), weights: Q6K, sharedWidth: 3712,
                                      numbers: ["ssm.conv_kernel": 4, "ssm.inner_size": 5376, "ssm.state_size": 128, "ssm.group_count": 8], stateBytes: 23 * (3 * (5376 + 2 * 8 * 128) + 5376 * 128) * 4)
    static let kimi = MadeUpModel(name: "Kimi Linear 48B A3B", architecture: "kimi-linear", blocks: 27, width: 2304, heads: 32, cacheHeads: every(27, 1, at: [3, 7, 11, 15, 19, 23, 26]), key: 544, value: 512,
                                  vocabulary: 163_840, trained: 1_048_576, experts: 256, used: 8, expertWidth: 1024, lead: 1, denseWidth: 9216, sharedWidth: 1024,
                                  numbers: ["ssm.conv_kernel": 4, "kda.head_dim": 128], stateBytes: 20 * (3 * 3 * 4096 + 128 * 128 * 32) * 4)
    static let qwen27 = MadeUpModel(name: "Qwen3.8 27B", architecture: "qwen35", blocks: 65, width: 5120, heads: 24, cacheHeads: (0..<65).map { $0 % 4 == 3 || $0 == 64 ? 4 : 0 }, key: 256, value: 256,
                                    vocabulary: 248_320, trained: 262_144, denseWidth: 17_408, draft: true,
                                    numbers: ["full_attention_interval": 4, "ssm.conv_kernel": 4, "ssm.inner_size": 6144, "ssm.state_size": 128, "ssm.group_count": 16],
                                    stateBytes: 48 * (3 * (6144 + 2 * 16 * 128) + 6144 * 128) * 4, saysEveryHead: true)
    static let llama70 = MadeUpModel(name: "A 70B", architecture: "llama", blocks: 80, width: 8192, heads: 64, cacheHeads: Array(repeating: 8, count: 80), key: 128, value: 128,
                                     vocabulary: 128_256, trained: 131_072, denseWidth: 28_672)
    static let granite = MadeUpModel(name: "Granite 4 32B A9B", architecture: "granitehybrid", blocks: 40, width: 4096, heads: 32, cacheHeads: every(40, 8, at: [5, 15, 25, 35]), key: 128, value: 128,
                                     vocabulary: 100_352, trained: 131_072, experts: 72, used: 10, expertWidth: 768, sharedWidth: 1536,
                                     numbers: ["ssm.conv_kernel": 4, "ssm.inner_size": 8192, "ssm.state_size": 128, "ssm.group_count": 1], stateBytes: 36 * (3 * (8192 + 256) + 8192 * 128) * 4)
    static let graniteTiny = MadeUpModel(name: "Granite 4 Tiny 7B A1B", architecture: "granitehybrid", blocks: 40, width: 1536, heads: 12, cacheHeads: every(40, 4, at: [5, 15, 25, 35]), key: 128, value: 128,
                                         vocabulary: 100_352, trained: 1_048_576, experts: 64, used: 6, expertWidth: 512, sharedWidth: 1024,
                                         numbers: ["ssm.conv_kernel": 4, "ssm.inner_size": 3072, "ssm.state_size": 128, "ssm.group_count": 1], stateBytes: 36 * (3 * (3072 + 256) + 3072 * 128) * 4)
    static let olmoe = MadeUpModel(name: "OLMoE 7B A1B", architecture: "olmoe", blocks: 16, width: 2048, heads: 16, cacheHeads: Array(repeating: 16, count: 16), key: 128, value: 128,
                                   vocabulary: 50_304, trained: 4096, experts: 64, used: 8, expertWidth: 1024)
    static let unheard = MadeUpModel(name: "A kind nobody has", architecture: "zebra9moe", blocks: 48, width: 2560, heads: 20, cacheHeads: Array(repeating: 4, count: 48), key: 128, value: 128,
                                     vocabulary: 151_936, trained: 262_144, experts: 128, used: 8, expertWidth: 896, known: false)
}

struct MadeUpMac
{
    static let GB = MemoryBudget.GIGABYTE

    var name: String
    var gigabytes: UInt64
    var chip: String
    var cards: [GraphicsCard]
    var intel: Bool { chip.contains("Intel") }

    //What macOS tells a program the graphics chip may use: two thirds, or three quarters from 32 GB up
    static func apple(_ chip: String, _ gigabytes: UInt64) -> MadeUpMac
    {
        MadeUpMac(name: "\(chip.replacingOccurrences(of: "Apple ", with: "")) \(gigabytes) GB", gigabytes: gigabytes, chip: chip,
                  cards: [GraphicsCard(name: chip, memoryBytes: gigabytes > 24 ? gigabytes * GB / 4 * 3 : gigabytes * GB / 3 * 2, unified: true, lowPower: false)])
    }

    static func intel(_ gigabytes: UInt64, card: Int?) -> MadeUpMac
    {
        var cards = [GraphicsCard(name: "Intel UHD Graphics 630", memoryBytes: 1536 * MemoryBudget.MEGABYTE, unified: true, lowPower: true)]
        if let card { cards.append(GraphicsCard(name: "AMD Radeon Pro", memoryBytes: UInt64(card) * GB - 16 * MemoryBudget.MEGABYTE, unified: false, lowPower: false)) }
        return MadeUpMac(name: "Intel \(gigabytes) GB" + (card.map { ", \($0) GB card" } ?? ", no card"), gigabytes: gigabytes, chip: "Intel(R) Core(TM) i9", cards: cards)
    }

    static let all = [apple("Apple M1", 8), apple("Apple M4", 16), apple("Apple M5 Pro", 24), apple("Apple M2 Pro", 32), apple("Apple M3 Max", 64), apple("Apple M4 Max", 128),
                      intel(8, card: nil), intel(16, card: nil), intel(32, card: nil), intel(16, card: 4), intel(32, card: 4), intel(64, card: 8), intel(128, card: 16)]

    private static func engine(_ id: String) throws -> Engine
    {
        let folder = URL(fileURLWithPath: TestRun.testsFolder).deletingLastPathComponent().appendingPathComponent("Engines/" + id)
        var manifest = try JSONDecoder().decode(EngineManifest.self, from: Data(contentsOf: folder.appendingPathComponent("engine.json")))
        if id.contains("tier") { manifest.server = "/bin/sh" }
        return Engine(manifest: manifest, folder: folder)
    }

    //The shipped engine, with the options its --help lists
    func engine() throws -> (engine: Engine, known: EngineCapabilities)
    {
        let help = "--moe-disk-mib N  keep\n--no-repack  no\n-ub, --ubatch-size N  step\n--threads N  t\n--cpu-moe  c\n--n-cpu-moe N  n\n--device D  d\n--gpu-layers, -ngl N  g\n--load-mode M  m\n-fa, --flash-attn [on|off|auto]  f\n--moe-tier-mib N  t\n--cache-ram N  r\n--ctx-checkpoints N  p\n--spec-type none,draft-mtp  s\n"
        return (try Self.engine(intel ? "macos-x86_64-vulkan" : "macos-arm64-metal"), EngineCapabilities.parse(help: help))
    }

    func budget() throws -> MemoryBudget
    {
        let (main, known) = try engine()
        let others = intel ? [main, try Self.engine("macos-x86_64-metal-tier")] : [main]
        return main.budget(ramBytes: gigabytes * Self.GB, cards: cards, capabilities: known, pool: EnginePool(engines: others, help: ["macos-x86_64-metal-tier": known], arch: "x86_64"))
    }
}
