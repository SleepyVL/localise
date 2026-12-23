import Foundation

func runChatChoiceTests()
{
    test("Style: only a temperature that is one of ours is called by its name")
    {
        expectEqual(ReplyStyle.of(sent: nil), .own)
        expectEqual(ReplyStyle.of(sent: ReplyStyle.EXACT_TEMPERATURE), .exact)
        expectEqual(ReplyStyle.of(sent: ReplyStyle.CREATIVE_TEMPERATURE), .creative)
        for other in [0, 0.19, 0.21, 0.7, 1, 2] { expectEqual(ReplyStyle.of(sent: other), nil, "\(other) was set by hand") }
    }

    test("Style: choosing one changes the temperature of the chat and nothing else")
    {
        expectEqual(ReplyStyle.exact.applied(to: nil), SamplingSettings(temperature: 0.2))
        let own = SamplingSettings(temperature: 0.7, topP: 0.9, topK: 12)
        expectEqual(ReplyStyle.creative.applied(to: own), SamplingSettings(temperature: 1.1, topP: 0.9, topK: 12))
        expectEqual(ReplyStyle.own.applied(to: own), SamplingSettings(topP: 0.9, topK: 12))
        expectEqual(ReplyStyle.own.applied(to: SamplingSettings(temperature: 0.7)), nil, "nothing is left behind")
        expectEqual(ReplyStyle.own.applied(to: nil), nil)
    }

    test("Style: the model's own sends exactly what a chat with nothing set sends")
    {
        let plain = SamplingSettings.chosen(chat: nil, model: ModelSettings(), app: AppSettings())
        expectEqual(plain, SamplingSettings())
        expectEqual(SamplingSettings.chosen(chat: ReplyStyle.own.applied(to: SamplingSettings(temperature: 0.2)), model: ModelSettings(), app: AppSettings()), plain)
    }

    test("Memory: the three lengths, within the model and this Mac")
    {
        let roomy = ChatMemoryLengths(normal: 16384, limit: 262_144) { _ in true }
        expectEqual([roomy.short, roomy.long], [8192, 262_144])
        let tight = ChatMemoryLengths(normal: 16384, limit: 262_144) { $0 <= 40000 }
        expectEqual(tight.long, 32768, "the longest that fits")
        let full = ChatMemoryLengths(normal: 16384, limit: 262_144) { $0 <= 16384 }
        expect(full.long == nil && !full.offers(.long) && full.offers(.short) && full.offers(.normal), "nothing longer fits")
        let small = ChatMemoryLengths(normal: 4096, limit: 4096) { _ in true }
        expectEqual([small.short, small.long], [2048, nil])
        let smallest = ChatMemoryLengths(normal: 2048, limit: 2048) { _ in true }
        expect(!smallest.offers(.short) && !smallest.offers(.long))
        expectEqual(ChatMemoryLengths(normal: 65536, limit: 262_144) { _ in true }.short, 8192)
    }

    test("Memory: a length set by hand is none of the three")
    {
        let lengths = ChatMemoryLengths(normal: 16384, limit: 131_072) { _ in true }
        expectEqual(lengths.choice(for: nil), .normal)
        expectEqual(lengths.choice(for: 16384), .normal, "the same length by hand")
        expectEqual(lengths.choice(for: 8192), .short)
        expectEqual(lengths.choice(for: 131_072), .long)
        for other in [6144, 4096, 32768, 100_000] { expectEqual(lengths.choice(for: other), nil, "\(other)") }
        expectEqual(lengths.length(.normal), nil, "Normal is left to the planner")
    }

    test("Advanced: closed at first, and remembered")
    {
        expect(!AppSettings().showAdvanced)
        var settings = AppSettings()
        settings.showAdvanced = true
        let back = (try? JSONEncoder().encode(settings)).flatMap { try? JSONDecoder().decode(AppSettings.self, from: $0) }
        expectEqual(back?.showAdvanced, true)
        let older = try? JSONDecoder().decode(AppSettings.self, from: Data("{\"layoutFormat\": 2}".utf8))
        expectEqual(older?.showAdvanced, false)
    }

    test("Plain words: memory as a Mac's own is sold")
    {
        let gigabyte: UInt64 = 1_073_741_824
        expectEqual(PlainWords.mac(64 * gigabyte), "64 GB", "a Mac's memory is what it was sold with")
        for bytes in [437_000_000, 5_700_000_000, 9_940_000_000] as [UInt64] { expectEqual(PlainWords.memory(bytes), ByteText.string(bytes), "the same as beside a file") }
        expectEqual(PlainWords.memory(9_960_000_000), "10 GB")
        expectEqual(PlainWords.memory(24_200_000_000), "24 GB")
        expectEqual(PlainWords.using(24_200_000_000, of: 64 * gigabyte), "using 24 of 64 GB")
        expectEqual(PlainWords.using(437_000_000, of: 64 * gigabyte), "using 437 MB of 64 GB")
        expectEqual(PlainWords.using(1_500_000_000, of: 16 * gigabyte, about: true), "using about 1.5 of 16 GB")
    }

    test("Downloads: the sidebar says what is running, paused and failed")
    {
        func line(_ count: Int, _ state: DownloadState, failed: Int = 0) -> String
        {
            DownloadSummary.line(name: "Atlas", count: count, running: state.isActive, waiting: state == .waiting, failed: failed)
        }
        expectEqual(line(1, .downloading), "Downloading Atlas")
        expectEqual(line(1, .paused), "Paused: Atlas")
        expectEqual(line(1, .waiting), "Waiting: Atlas")
        expectEqual(line(1, .failed("No room"), failed: 1), "Did not download: Atlas")
        expectEqual(line(3, .downloading), "3 downloads")
        expectEqual(line(3, .paused), "3 downloads paused")
        expectEqual(line(3, .paused, failed: 1), "3 downloads stopped, 1 failed")
        expectEqual(line(2, .failed("No room"), failed: 2), "2 downloads failed")
        for state in [DownloadState.waiting, .paused, .failed("No room")] { expect(state.isStopped && !state.isActive, "\(state) can be gone on with") }
        for state in [DownloadState.downloading, .checking, .finished, .cancelled] { expect(!state.isStopped, "\(state) is not") }
    }

    test("Memory choices: a model at its limit is told apart from a Mac that is full")
    {
        let limited = ChatMemoryLengths(normal: 32768, limit: 32768) { _ in true }
        expect(limited.atLimit && !limited.offers(.long))
        let full = ChatMemoryLengths(normal: 32768, limit: 131072) { $0 <= 32768 }
        expect(!full.atLimit && !full.offers(.long))
        expect(ChatMemoryLengths(normal: 32768, limit: 131072) { _ in true }.offers(.long))
        expectEqual(PlainWords.part(6_100_000_000, of: 8 << 30), "6.1 of 8 GB")
    }

    test("Thinking time: kept with a chat, not needed in an old one and never sent")
    {
        var reply = ChatMessage(role: .assistant, content: "Paris.")
        reply.reasoning = "France."
        guard let old = try? JSONEncoder().encode(reply) else { return expect(false, "it is written") }
        expect(!String(decoding: old, as: UTF8.self).contains("thoughtSeconds"), "a time nobody knows is left out")
        expect((try? JSONDecoder().decode(ChatMessage.self, from: old)).map { $0.thoughtSeconds == nil && $0.reasoning == "France." } == true, "a chat without it is read")
        let plain = ChatRequest.body(systemPrompt: nil, history: [reply], tools: [], sampling: SamplingSettings())
        reply.thoughtSeconds = 7
        let kept = (try? JSONEncoder().encode(reply)).flatMap { try? JSONDecoder().decode(ChatMessage.self, from: $0) }
        expectEqual(kept?.thoughtSeconds, 7)
        expectEqual([nil, 0, 1, 7].map { PlainWords.thought(seconds: $0) }, ["Thought first", "Thought briefly", "Thought for 1 second", "Thought for 7 seconds"])
        expect(ChatRequest.body(systemPrompt: nil, history: [reply], tools: [], sampling: SamplingSettings()) == plain, "the engine is sent the same as without it")
    }

    test("Plain words: opening a model")
    {
        expectEqual(PlainWords.opening(progress: 0.421, seconds: 9, expected: 20), "Opening, 42%")
        expectEqual(PlainWords.opening(progress: 0, seconds: 3, expected: nil), "Opening, 3 s", "no percentage is made up")
        expectEqual(PlainWords.opening(progress: 0, seconds: 3, expected: 12), "Opening, 3 of about 12 s")
        expectEqual(PlainWords.opening(progress: 0, seconds: 13, expected: 12), "Opening, 13 s")
    }

    test("Plain words: a model in a line, from what is known of it")
    {
        expectEqual(PlainWords.about(runs: .well, seesPictures: true, thinks: true, size: "20 GB"), "Runs well here. Reads pictures. Can think first. 20 GB.")
        expectEqual(PlainWords.about(runs: .slowly, seesPictures: false, thinks: false, size: "20 GB"), "Runs slowly here. 20 GB.")
        expectEqual(PlainWords.about(runs: .fits, seesPictures: false, thinks: false, size: "20 GB"), "Fits this Mac. 20 GB.")
        expectEqual(PlainWords.about(runs: .tooBigAsSet, seesPictures: false, thinks: false, size: "90 GB"), "Too big as it is set. 90 GB.")
        expectEqual(PlainWords.about(runs: nil, seesPictures: false, thinks: false, size: "1 GB"), "1 GB.")
    }
}
