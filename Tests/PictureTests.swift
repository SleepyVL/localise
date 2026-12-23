import Foundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers

private let MIB: UInt64 = 1024 * 1024
private let GIB: UInt64 = 1024 * 1024 * 1024

//Red on the left half and blue on the right, orientation is the EXIF value
private func picture(_ width: Int, _ height: Int, type: UTType = .png, orientation: Int? = nil, clear: Bool = false) -> Data
{
    let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    if !clear
    {
        context.setFillColor(CGColor(srgbRed: 1, green: 0, blue: 0, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width / 2, height: height))
        context.setFillColor(CGColor(srgbRed: 0, green: 0, blue: 1, alpha: 1))
        context.fill(CGRect(x: width / 2, y: 0, width: width - width / 2, height: height))
    }
    let data = NSMutableData()
    let writer = CGImageDestinationCreateWithData(data, type.identifier as CFString, 1, nil)!
    CGImageDestinationAddImage(writer, context.makeImage()!, orientation.map { [kCGImagePropertyOrientation: $0] as CFDictionary })
    CGImageDestinationFinalize(writer)
    return data as Data
}

//Counted from the top left, as (red, green, blue)
private func colour(_ data: Data, x: Int, y: Int) -> [Int]
{
    guard let source = CGImageSourceCreateWithData(data as CFData, nil), let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return [] }
    var pixel = [UInt8](repeating: 0, count: 4)
    let context = CGContext(data: &pixel, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    context.draw(image, in: CGRect(x: -x, y: y + 1 - image.height, width: image.width, height: image.height))
    return pixel.prefix(3).map(Int.init)
}

private func pixelSize(_ data: Data) -> [Int]
{
    guard let source = CGImageSourceCreateWithData(data as CFData, nil), let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return [] }
    return [image.width, image.height]
}

private func reader(_ name: String, width: UInt32 = 1024, vision: Bool? = true) throws -> PictureReader?
{
    let file = temporaryFolder("reader").appendingPathComponent(name)
    try FakeModel.write(FakeModel.projector(width: width, vision: vision), to: file)
    return PictureReader(url: file, sizeBytes: 902_822_144, info: try GGUF.read(url: file))
}

private func shippedEngines() throws -> (main: Engine, budget: MemoryBudget)
{
    let folder = URL(fileURLWithPath: TestRun.testsFolder).deletingLastPathComponent().appendingPathComponent("Engines")
    func engine(_ id: String) throws -> Engine
    {
        var manifest = try JSONDecoder().decode(EngineManifest.self, from: Data(contentsOf: folder.appendingPathComponent(id + "/engine.json")))
        manifest.server = "/bin/sh"
        return Engine(manifest: manifest, folder: folder.appendingPathComponent(id))
    }
    let main = try engine("macos-x86_64-vulkan")
    return (main, main.budget(ramBytes: 64 * GIB, cards: [], pool: EnginePool(engines: [main, try engine("macos-x86_64-metal-tier")], arch: "x86_64")))
}

//size is in MiB, over 40 layers
private func model(_ megabytes: UInt64, architecture: String, experts: Bool) -> GGUFInfo
{
    var metadata: [String: GGUFValue] = ["general.architecture": .string(architecture)]
    var numbers = ["block_count": 40, "context_length": 32768, "embedding_length": 2048, "attention.head_count": 16, "attention.head_count_kv": 2]
    if experts { numbers.merge(["expert_count": 256, "expert_used_count": 8]) { $1 } }
    for (key, value) in numbers { metadata[architecture + "." + key] = .unsigned(UInt64(value)) }
    var info = GGUF.pick(from: metadata)
    var layout = GGUFLayout()
    for block in 0..<40
    {
        layout.add(name: "blk.\(block).attn_q.weight", bytes: (experts ? megabytes / 10 : megabytes) * MIB / 40)
        if experts { layout.add(name: "blk.\(block).ffn_up_exps.weight", bytes: megabytes * 9 / 10 * MIB / 40) }
    }
    info.layout = layout
    info.fileBytes = layout.totalBytes
    return info
}

func runPictureTests()
{
    test("Picture file: its header has to say that it can see")
    {
        let good = try reader("mmproj-BF16.gguf")
        expectEqual(good?.projector, "qwen3vl_merger")
        expectEqual(good?.width, 1024)
        expectEqual(good?.merge, 2)
        let unsaid = try reader("mmproj-old.gguf", vision: nil), sound = try reader("mmproj-sound.gguf", vision: false)
        expect(unsaid != nil, "an old file without the line was for pictures")
        expect(sound == nil, "one for sound alone does not count")
        let file = temporaryFolder("reader").appendingPathComponent("mmproj-F16.gguf")
        try FakeModel.write(FakeModel.gguf(), to: file)
        let info = try GGUF.read(url: file)
        expect(PictureReader(url: file, sizeBytes: 1, info: info) == nil, "nor does an ordinary model by that name")
    }

    test("Picture file: 16 bits is preferred, and 32 is the last resort")
    {
        let all = try ["mmproj-F32.gguf", "mmproj-Q8_0.gguf", "mmproj-F16.gguf", "mmproj-BF16.gguf"].compactMap { try reader($0) }
        func chosen(_ found: [PictureReader]) -> String? { PictureReaders.reader(for: "Qwen4-Q4_K_M.gguf", embeddingLength: 1024, among: found, others: ["Qwen4-Q4_K_M.gguf"])?.fileName }
        expectEqual(chosen(all), "mmproj-BF16.gguf")
        expectEqual(chosen(Array(all.dropLast())), "mmproj-F16.gguf")
        expectEqual(chosen(Array(all.dropLast(2))), "mmproj-Q8_0.gguf")
        expectEqual(chosen([all[0]]), "mmproj-F32.gguf")
    }

    test("Picture file: in a folder of several models each gets its own or none")
    {
        let named = try [reader("mmproj-gemma-4-12b-F16.gguf", width: 3840), reader("mmproj-BF16.gguf", width: 2048)].compactMap { $0 }
        let models = ["gemma-4-12b-Q4_K_M.gguf", "Qwen4-35B-A3B-Q4_K_M.gguf", "Llama-4-8B-Q4_K_M.gguf"]
        func chosen(_ name: String, _ width: Int) -> String? { PictureReaders.reader(for: name, embeddingLength: width, among: named, others: models)?.fileName }
        expectEqual(chosen(models[0], 3840), "mmproj-gemma-4-12b-F16.gguf", "the one with its name")
        expectEqual(chosen(models[1], 2048), "mmproj-BF16.gguf", "one with no name, exactly as wide as the model")
        expectEqual(chosen(models[2], 4096), nil, "and nothing is guessed")
        expectEqual(PictureReaders.words(of: "Qwen4-35B-A3B-UD-Q4_K_M-00001-of-00002.gguf"), PictureReaders.words(of: "Qwen4-35B-A3B-Q8_0.gguf"), "sizes of one model are one model")
    }

    test("Library: a picture file belongs to its model, is not listed, and goes with the last model that needs it")
    {
        let root = temporaryFolder("pictures")
        let library = ModelLibrary(folder: root)
        let folder = root.appendingPathComponent("pub/Seer-GGUF")
        try FakeModel.write(FakeModel.gguf(), to: folder.appendingPathComponent("Seer-Q4_K_M.gguf"))
        try FakeModel.write(FakeModel.gguf(), to: folder.appendingPathComponent("UD-Q8_0/Seer-Q8_0.gguf"))
        try FakeModel.write(FakeModel.projector(), to: folder.appendingPathComponent("mmproj-BF16.gguf"))
        try FakeModel.write(FakeModel.gguf(), to: root.appendingPathComponent("pub/Blind-GGUF/Blind-Q4_K_M.gguf"))
        let found = library.scanAll()
        expectEqual(found.map(\.fileName).sorted(), ["Blind-Q4_K_M.gguf", "Seer-Q4_K_M.gguf", "Seer-Q8_0.gguf"])
        expectEqual(found.filter { $0.pictureReader != nil }.count, 2, "the one in a folder of its own too")
        let small = found.first { $0.fileName == "Seer-Q4_K_M.gguf" }!, large = found.first { $0.fileName == "Seer-Q8_0.gguf" }!
        expect(!library.filesToDelete(for: small).contains { $0.lastPathComponent == "mmproj-BF16.gguf" }, "the other size still needs it")
        try FileManager.default.removeItem(at: large.url)
        expect(library.filesToDelete(for: small).contains { $0.lastPathComponent == "mmproj-BF16.gguf" }, "now nobody else does")
        let whole = FakeModel.projector()
        try FakeModel.write(whole.dropLast(200), to: folder.appendingPathComponent("mmproj-BF16.gguf"))
        expect(library.scanAll().allSatisfy { $0.pictureReader == nil }, "half a picture file does not count")
    }

    test("Picture memory: the sum agrees with what the engine was seen to set aside")
    {
        let qwen = try reader("mmproj-BF16.gguf")!
        for (tokens, flash, measured) in [(400, false, 210.18), (676, false, 537.41), (1024, false, 1162.06), (2116, false, 4657.81), (1024, true, 120.06)]
        {
            let sum = Double(qwen.workingBytes(tokens: tokens, flashAttention: flash)) / Double(MIB)
            expect(abs(sum - measured) / measured < 0.2, "\(tokens) tokens: \(Int(sum)) MiB for \(measured)")
        }
    }

    test("Picture plan: with the experts shared it stays off the card, which loses nothing by it")
    {
        let engines = try shippedEngines()
        let info = model(20_000, architecture: "qwen4exp", experts: true)
        var choices = LoadChoices(layering: "tiered")
        choices.flashAttention = false
        let plain = FitCalculator.plan(info: info, budget: engines.budget, choices: choices)
        choices.pictures = try reader("mmproj-BF16.gguf")
        let seeing = FitCalculator.plan(info: info, budget: engines.budget, choices: choices)
        expectEqual(seeing.strategy, .tiered)
        expectEqual(seeing.pictures?.onCard, false)
        expect(seeing.pictures?.reason.contains("fills the graphics card with experts") == true)
        expectEqual(seeing.tierBytes, plain.tierBytes)
        expectEqual(seeing.gpuBytes, plain.gpuBytes)
        expectEqual(seeing.contextLength, plain.contextLength)
        let cost = 902_822_144 + engines.budget.pictures.working(for: choices.pictures!, flashAttention: false)
        expectEqual(seeing.ramBytes, plain.ramBytes + cost, "its file and its working memory are in normal memory")
        expect(cost > 902_822_144 + 1161 * MIB, "no less than was measured")
        expectEqual(seeing.totalBytes, plain.totalBytes + cost)

        var options = EngineArguments.Options(modelPath: "/m.gguf", port: 1, contextLength: 8192, gpuLayers: 99)
        options.pictures = seeing.pictures
        let arguments = EngineArguments.build(engine: engines.main, options: options)
        let place = arguments.firstIndex(of: "--mmproj") ?? 0
        expectEqual(Array(arguments[place..<min(place + 5, arguments.count)]), ["--mmproj", seeing.pictures!.path, "--no-mmproj-offload", "--image-max-tokens", "1024"])
        let old = EngineArguments.build(engine: engines.main, options: options, capabilities: EngineCapabilities.parse(help: "-m, --model FNAME   model\n-c, --ctx-size N   context\n--host HOST   host\n--port PORT   port"))
        expect(!old.contains("--mmproj"), "an engine without the option is not given it")
    }

    test("Picture plan: on the card only where the model leaves room")
    {
        let engines = try shippedEngines()
        func plan(_ megabytes: UInt64) throws -> LoadEstimate
        {
            var choices = LoadChoices(contextLength: 8192)
            choices.flashAttention = false
            choices.pictures = try reader("mmproj-BF16.gguf")
            return FitCalculator.plan(info: model(megabytes, architecture: "llama", experts: false), budget: engines.budget, choices: choices)
        }
        let small = try plan(2000)
        expectEqual(small.pictures?.onCard, true)
        expect(small.gpuBytes > 2000 * MIB + small.pictures!.totalBytes && small.gpuBytes <= engines.budget.gpuBytes, "and is counted there")
        let large = try plan(5800)
        expectEqual(large.pictures?.onCard, false)
        expect(large.fullyOnGPU, "the model keeps the card")
        expect(large.pictures?.reason.contains("too little room") == true)
    }

    test("Picture plan: a model that only fits without it is loaded without it")
    {
        var budget = MemoryBudget.processorOnly(ramBytes: 8 * GIB)
        let info = model(budget.ramLimitBytes / MIB - 1500, architecture: "llama", experts: false)
        var choices = LoadChoices(contextLength: 2048)
        choices.pictures = try reader("mmproj-BF16.gguf")
        let blind = FitCalculator.plan(info: info, budget: budget, choices: choices)
        expect(blind.verdict != .tooBig && blind.pictures == nil && blind.picturesLeftOut != nil, "\(blind.verdict)")
        budget = MemoryBudget.processorOnly(ramBytes: 32 * GIB)
        let seeing = FitCalculator.plan(info: info, budget: budget, choices: choices)
        expect(seeing.pictures != nil && seeing.picturesLeftOut == nil)
    }

    test("Picture detail: the engine's figures are used, and sizes follow the kind of reader")
    {
        let tuning = try shippedEngines().budget.pictures
        expectEqual([tuning.normalTokens, tuning.fullTokens, tuning.fullTimes], [384, 1024, 3])
        let qwen = try reader("mmproj-BF16.gguf")!
        let sizes = PictureSizes(tuning: tuning, reader: qwen)
        expectEqual([sizes.normal, sizes.full], [384 * 1024, 1024 * 1024])
        var fixed = qwen //Brings every picture to 896 by 896
        fixed.merge = 1
        fixed.patchSize = 14
        fixed.imageSize = 896
        expectEqual(PictureSizes(tuning: tuning, reader: fixed).normal, 896 * 896)
    }

    test("Preparing: upright, on white, in a kind the engine reads, and never enlarged")
    {
        //6 means the top of the scene is at the right of the file
        let turned = try PicturePreparer.prepare(picture(400, 200, type: .jpeg, orientation: 6), name: "photo.jpg")
        expectEqual([turned.width, turned.height], [200, 400])
        expectEqual(turned.ending, "jpg")
        let top = colour(turned.data, x: 100, y: 50), bottom = colour(turned.data, x: 100, y: 350)
        expect(top.count == 3 && top[0] > 200 && top[2] < 60, "red has gone to the top: \(top)")
        expect(bottom.count == 3 && bottom[2] > 200 && bottom[0] < 60, "and blue to the bottom: \(bottom)")
        expectEqual(colour(try PicturePreparer.prepare(picture(40, 40, clear: true), name: "clear.png").data, x: 20, y: 20), [255, 255, 255])

        for (type, ending) in [(UTType.png, "png"), (.gif, "png"), (.tiff, "png"), (.bmp, "png"), (.jpeg, "jpg"), (.heic, "jpg")]
        {
            let made = try PicturePreparer.prepare(picture(120, 80, type: type), name: "x")
            expectEqual(made.ending, ending, type.identifier)
            expectEqual(pixelSize(made.data), [120, 80], type.identifier)
        }
        let huge = try PicturePreparer.prepare(picture(6000, 3000), name: "huge.png")
        expect(huge.width * huge.height <= PicturePreparer.MAX_PIXELS + 6000 && abs(Double(huge.width) / Double(huge.height) - 2) < 0.01, "\(huge.width) by \(huge.height)")
        for rubbish in [Data(), Data("not a picture".utf8), picture(50, 50).prefix(30)]
        {
            do
            {
                _ = try PicturePreparer.prepare(rubbish, name: "bad.png")
                expect(false, "rubbish was taken for a picture")
            }
            catch { expectEqual(error as? PictureProblem, .unreadable("bad.png")) }
        }
    }

    test("Keeping: the same bytes are sent every time, even after a restart, and go with the chat")
    {
        let folder = temporaryFolder("kept")
        let store = ConversationStore(folder: folder)
        var chat = Conversation()
        let saved = try store.pictures.save(try PicturePreparer.prepare(picture(1600, 1000, type: .jpeg), name: "holiday.jpg"), in: chat.id)
        chat.messages = [ChatMessage(role: .user, content: "", pictures: [saved])]
        store.save(chat)
        let sizes = PictureSizes()
        let first = store.pictures.sent(saved, in: chat.id, maxPixels: sizes.normal)
        expect(first != nil && pixelSize(first!)[0] == 793, "\(pixelSize(first ?? Data()))")
        //The kept picture is not encoded again, another macOS version may write different bytes
        try Data("changed".utf8).write(to: store.pictures.url(of: saved, in: chat.id)!)
        expectEqual(PictureStore(folder: folder).sent(saved, in: chat.id, maxPixels: sizes.normal), first)
        try store.pictures.save(try PicturePreparer.prepare(picture(300, 200), name: "small.png"), in: chat.id).check(store, chat.id)

        let text = try String(contentsOf: folder.appendingPathComponent("\(chat.id.uuidString).json"), encoding: .utf8)
        expect(text.count < 2000 && text.contains("holiday.jpg"), "the chat's file only names the picture")
        expectEqual(store.loadAll().first?.messages.first?.pictures, [saved])
        store.delete(chat.id)
        expect(!FileManager.default.fileExists(atPath: store.pictures.folder(of: chat.id).path), "deleted with the chat")
        for name in ["../../settings.png", ".hidden.png", "a/b.png", "x.json", ""]
        {
            expect(store.pictures.url(of: ChatPicture(file: name, name: "", width: 1, height: 1), in: chat.id) == nil, name)
        }
    }

    test("Requests: pictures go as parts with the text after them, and are left out for a model that cannot see")
    {
        let one = ChatPicture(file: "1.png", name: "one", width: 10, height: 10), two = ChatPicture(file: "2.png", name: "two", width: 10, height: 10)
        let history = [ChatMessage(role: .user, content: "Look", pictures: [one, two]), ChatMessage(role: .user, content: "And?")]
        let seen = ChatRequest.messages(systemPrompt: nil, history: history, address: { "data:" + $0.file })
        expectEqual(seen.count, 1, "two of yours in a row are one message")
        let parts = seen.first?["content"]?.arrayValue ?? []
        expectEqual(parts.map { $0["image_url"]?["url"]?.stringValue ?? $0["text"]?.stringValue ?? "?" }, ["data:1.png", "data:2.png", "Look", "And?"])
        expectEqual(parts.map { $0["type"]?.stringValue ?? "" }, ["image_url", "image_url", "text", "text"])

        let blind = ChatRequest.messages(systemPrompt: nil, history: history)
        expectEqual(blind.first?["content"]?.stringValue, "Look\n\n[2 pictures not shown to this model]\n\nAnd?")
        let only = [ChatMessage(role: .user, content: "", pictures: [one])]
        expectEqual(ChatRequest.messages(systemPrompt: nil, history: only).first?["content"]?.stringValue, "[picture not shown to this model]")
        expectEqual(ChatRequest.messages(systemPrompt: nil, history: only, address: { _ in nil }).first?["content"]?.stringValue, "[picture no longer on this Mac]")
        expectEqual(ChatRequest.messages(systemPrompt: nil, history: only, address: { $0.file }).first?["content"]?.arrayValue?.count, 1, "no empty text beside it")
    }

    test("Chats: a picture keeps its place in versions, titles, search and the count")
    {
        let old = try JSONDecoder().decode(ChatMessage.self, from: Data(#"{"id":"\#(UUID().uuidString)","role":"user","content":"Hello","date":0}"#.utf8))
        expect(old.pictures == nil, "a chat from before still opens")
        let photo = ChatPicture(file: "1.jpg", name: "Clevedon pier.jpg", width: 2000, height: 1500)
        var chat = Conversation()
        chat.messages = [ChatMessage(role: .user, content: "", pictures: [photo]), ChatMessage(role: .assistant, content: "A pier.")]
        let id = chat.messages[0].id
        expectEqual(Conversation.title(from: "", pictures: [photo]), "Clevedon pier")
        expectEqual(Conversation.title(from: "What is it?", pictures: [photo]), "What is it?")
        expect(chat.matches("clevedon"), "found by the picture's name")
        expectEqual(chat.snippet(for: "clevedon"), "Picture: Clevedon pier.jpg")

        let usual = ContextPolicy.roughTokens(chat.messages[0])
        expect((384...400).contains(usual), "\(usual)")
        var closer = photo
        closer.fullDetail = true
        expect(chat.startNewVersion(of: id, newContent: "", newPictures: [closer]))
        expect(ContextPolicy.roughTokens(chat.messages[0]) > 1000, "full detail takes more")
        chat.messages.append(ChatMessage(role: .assistant, content: "Clevedon pier."))
        expect(chat.showVersion(0, of: id))
        expectEqual(chat.messages[0].pictures, [photo])
        expectEqual(chat.messages[1].content, "A pier.")
        expect(chat.showVersion(1, of: id))
        expectEqual(chat.messages[0].pictures, [closer])
        expect(chat.startNewVersion(of: id, newContent: "Never mind", newPictures: []))
        expect(chat.messages[0].pictures == nil, "taken off")
        expect(chat.startNewVersion(of: id, newContent: nil))
        expect(chat.messages[0].pictures == nil, "and Retry leaves it so")
        expect(chat.showVersion(1, of: id))
        expectEqual(chat.messages[0].pictures, [closer], "an older version has its picture back")

        for answered in [true, false]
        {
            var chat = Conversation()
            chat.messages = [ChatMessage(role: .user, content: "What is it?", pictures: [photo, closer])]
            if answered { chat.messages.append(ChatMessage(role: .assistant, content: "A pier.")) }
            let id = chat.messages[0].id
            expect(chat.startNewVersion(of: id, newContent: "What is it?", newPictures: []))
            expect(chat.messages[0].pictures == nil && chat.messages.count == 1, "all of them are off")
            expectEqual(chat.messages[0].versions?.count, 2)
            expect(chat.showVersion(0, of: id))
            expectEqual(chat.messages[0].pictures, [photo, closer], "and back in the older version")
            expect(chat.showVersion(1, of: id))
            expect(chat.messages[0].pictures == nil, "and off again in the newer one")
        }
    }

    test("Abilities: only what the files say")
    {
        let folder = temporaryFolder("abilities")
        func model(_ name: String, template: String?, projector: Bool = false) throws -> LocalModel
        {
            let place = folder.appendingPathComponent("pub/\(name)-GGUF")
            try FakeModel.write(FakeModel.gguf(width: 1024, template: template), to: place.appendingPathComponent("\(name)-Q4_K_M.gguf"))
            if projector { try FakeModel.write(FakeModel.projector(), to: place.appendingPathComponent("mmproj-BF16.gguf")) }
            return ModelLibrary(folder: folder).scan().first { $0.fileName.hasPrefix(name) }!
        }
        let qwen = "{% if enable_thinking %}<think>{% endif %}<|vision_start|><|image_pad|>{% if tools %}<tool_call>{% endif %}"
        let whole = ModelAbilities(try model("Whole", template: qwen, projector: true))
        expect(whole.vision == .ready && whole.thinks && whole.usesTools)
        expectEqual(ModelAbilities(try model("Lacking", template: qwen)).vision, .fileMissing)
        expectEqual(ModelAbilities(try model("Plain", template: "{{ messages }}")), ModelAbilities())
        expectEqual(ModelAbilities(try model("Vision-Thinking", template: nil)), ModelAbilities(), "a name proves nothing")

        let choice = "{% if reasoning_effort is not none and reasoning_effort not in ('xhigh', 'high', 'low', 'off') %}{% endif %}{% set effort = reasoning_effort if reasoning_effort is not none else 'high' %}"
        let levels = ChatTemplate.thinkingLevels(choice)
        expectEqual(levels?.words, ["low", "high", "xhigh"], "least first, and off is not a level")
        expectEqual(levels?.usual, "high")
        expectEqual(levels?.request("high"), [:], "the usual level adds nothing to a request")
        expectEqual(levels?.request("xhigh"), ["chat_template_kwargs": .object(["reasoning_effort": .string("xhigh")])])
        expectEqual(levels?.request("medium"), [:], "a word this template would refuse is never sent")
        expect(ChatTemplate.thinkingLevels("{{ reasoning_effort }}") == nil, "a template that does not list its words offers no choice")
        expect(ChatTemplate.thinkingLevels(nil) == nil)

        let off: [String: JSONValue] = ["chat_template_kwargs": .object(["enable_thinking": .bool(false)])]
        expect(ChatTemplate.canSwitchThinking(qwen, offRequestBody: off))
        expect(!ChatTemplate.canSwitchThinking("<think>{{ messages }}", offRequestBody: off), "the template never looks at the switch")
        expect(!ChatTemplate.canSwitchThinking("{{ messages }}", offRequestBody: off))
        expect(!ChatTemplate.canSwitchThinking(qwen, offRequestBody: nil), "the engine names no way")
        expect(ChatTemplate.canSwitchThinking("<think>{{ messages }}", offRequestBody: ["reasoning": .bool(false)]), "a way that is not the template's")
    }

    test("Listings: the picture file that goes with a model")
    {
        func files(_ names: [String]) -> (models: [HFModelFile], extras: [HFModelFile])
        {
            let list = names.enumerated().map { HFFile(path: $1, size: UInt64(1000 + $0)) }
            return (HuggingFace.modelFiles(from: list), HuggingFace.extraFiles(from: list))
        }
        let one = files(["Seer-35B-Q4_K_M.gguf", "Seer-35B-Q8_0.gguf", "mmproj-F32.gguf", "mmproj-F16.gguf", "mmproj-BF16.gguf"])
        let names = one.models.map(\.name)
        expectEqual(names.count, 2)
        expectEqual(PictureReaders.listed(for: names[0], among: one.extras, models: names)?.name, "mmproj-BF16.gguf")
        expectEqual(PictureReaders.listed(for: names[0], among: one.extras.filter { !$0.name.contains("BF16") }, models: names)?.name, "mmproj-F16.gguf")
        expect(PictureReaders.listed(for: names[0], among: [], models: names) == nil)

        let two = files(["Seer-35B-Q4_K_M.gguf", "Other-9B-Q4_K_M.gguf", "mmproj-BF16.gguf", "mmproj-Seer-35B-F16.gguf"])
        let both = two.models.map(\.name)
        expectEqual(PictureReaders.listed(for: "Seer-35B-Q4_K_M.gguf", among: two.extras, models: both)?.name, "mmproj-Seer-35B-F16.gguf", "by name where there are several models")
        expect(PictureReaders.listed(for: "Other-9B-Q4_K_M.gguf", among: two.extras, models: both) == nil, "and never a guess")

        var info = try HuggingFace.decodeInfo(Data(#"{"id":"a/b","pipeline_tag":"image-text-to-text","gguf":{"chat_template":"<think>{{ tools }}"}}"#.utf8))
        let listed = ModelAbilities(repository: info, extras: one.extras)
        expect(listed.vision == .ready && listed.thinks && listed.usesTools)
        expectEqual(ModelAbilities(repository: info, extras: []).vision, .none, "no file for it, no pictures")
        info.pipelineTag = "text-to-image"
        expectEqual(ModelAbilities(repository: info, extras: one.extras).vision, .none, "making pictures is not reading them")
        expect(ModelAbilities(repository: nil, extras: one.extras).isEmpty)
    }

    test("Engine's word: whether it sees, and the picture memory in its log")
    {
        expectEqual(EngineProps.decode(Data(#"{"modalities":{"vision":true,"video":true,"audio":false}}"#.utf8))?.seesPictures, true)
        expectEqual(EngineProps.decode(Data(#"{"modalities":{"vision":false}}"#.utf8))?.seesPictures, false)
        expect(EngineProps.decode(Data("{}".utf8))?.seesPictures == nil, "an older build says nothing")
        var report = EngineLogReport()
        report.pictureFileBytes = 900 * MIB
        for line in ["0.00.449.816 I sched_reserve:       MTL0 compute buffer size =   339.00 MiB",
                     "0.00.449.817 I sched_reserve:        CPU compute buffer size =   164.00 MiB",
                     "0.00.819.884 I mtmd_context:        CPU compute buffer size =  1162.00 MiB"] { report.read(line) }
        expectEqual(report.cardBytes, 339 * MIB)
        expectEqual(report.hostBytes, (164 + 900 + 1162) * MIB, "beside the model's own buffer, not over it")
        var newer = EngineLogReport()
        newer.pictureFileBytes = 900 * MIB
        newer.read("0.00.645.833 I reserve_compute_meta:       MTL0 compute buffer size =   248.00 MiB")
        newer.read("0.00.645.836 I reserve_compute_meta:        CPU compute buffer size =    25.00 MiB")
        expectEqual([newer.cardBytes, newer.hostBytes], [1148 * MIB, 25 * MIB], "the file is counted once")
    }
}

private extension ChatPicture
{
    //A picture under the limit is sent exactly as it is kept
    func check(_ store: ConversationStore, _ chat: UUID)
    {
        expectEqual(store.pictures.sent(self, in: chat, maxPixels: PictureSizes().normal), store.pictures.data(of: self, in: chat))
        expect(store.pictures.address(of: self, in: chat, sizes: PictureSizes())?.hasPrefix("data:image/png;base64,") == true)
    }
}
