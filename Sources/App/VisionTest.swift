import Foundation
import Combine

//Run with: LOCALISE_HOME=<folder> Localise --self-test vision [--full] <picture> <prompt>
//For a pretend engine make the folder with: Tests/stub_engine.py --make <folder> pictures

@MainActor
enum VisionTest
{
    private static func check(_ passed: Bool, _ what: String) { SelfTest.check(passed, what) }

    //Times the first word and the last. No text means Retry
    private static func timed(_ state: AppState, _ text: String?, _ pictures: [PreparedPicture] = []) async -> (reply: ChatMessage?, first: Double)
    {
        let started = Date()
        var first = 0.0
        let watcher = state.live.$message.sink
        { message in
            if first == 0, let message, !message.content.isEmpty || !(message.reasoning ?? "").isEmpty { first = Date().timeIntervalSince(started) }
        }
        var replies: [ChatMessage] = []
        if let text { replies = await SelfTest.ask(state, text, pictures: pictures).reply }
        else
        {
            state.regenerate()
            _ = await SelfTest.wait(600) { !state.isGenerating }
            let messages = state.current?.messages ?? []
            if let asked = messages.lastIndex(where: { $0.role == .user }) { replies = Array(messages[(asked + 1)...]) }
        }
        watcher.cancel()
        SelfTest.describe(replies)
        let reply = replies.last { $0.role == .assistant }
        if first == 0 { first = Date().timeIntervalSince(started) }
        print(String(format: "      [time] first word after %.1f s, finished after %.1f s, %d tokens read, %d of them still known", first,
                     Date().timeIntervalSince(started), (reply?.stats?.promptTokens ?? 0) + (reply?.stats?.cachedTokens ?? 0), reply?.stats?.cachedTokens ?? 0))
        return (reply, first)
    }

    static func run(_ state: AppState, arguments: [String]) async
    {
        var arguments = arguments
        let full = arguments.first == "--full"
        if full { arguments.removeFirst() }
        guard let file = arguments.first else { return check(false, "usage: --self-test vision [--full] <picture> <prompt>") }
        let prompt = arguments.count > 1 ? arguments.dropFirst().joined(separator: " ") : "What is in this picture?"
        guard let model = state.selectedModel ?? state.models.first else { return check(false, "a model is in the models folder") }

        print("      model: \(model.id)")
        guard let reader = model.pictureReader else { return check(false, "the model has a picture file beside it") }
        check(true, "its picture file is \(reader.fileName), \(ByteText.string(reader.sizeBytes)), \(reader.projector)")
        _ = await SelfTest.wait(20) { state.engineCapabilities != .unknown }
        if let plan = state.estimate(for: model)?.pictures
        {
            print("      plan: \(plan.onCard ? "on the graphics card" : "in normal memory"), \(ByteText.string(plan.fileBytes)) and \(ByteText.string(plan.workingBytes)) to work in. \(plan.reason)")
        }
        await state.load(model)
        guard let loaded = state.loadedModel else { return check(false, "the model loaded: \(state.loadState)") }
        check(true, String(format: "loaded on %@ in %.1f s", loaded.engineID, loaded.loadSeconds))
        check(!state.needsReload, "nothing to reload")
        for (name, bytes) in state.engineReport.buffers.sorted(by: { $0.key < $1.key }) { print("      \(name): \(ByteText.string(bytes))") }

        let picture: PreparedPicture
        do
        {
            var made = try PicturePreparer.prepare(contentsOf: URL(fileURLWithPath: file))
            made.fullDetail = full
            picture = made
        }
        catch { return check(false, error.localizedDescription) }

        guard loaded.seesPictures else
        {
            print("      it cannot see: \(loaded.picturesProblem ?? "no reason given")")
            check(loaded.picturesProblem != nil, "the app says why the model cannot see")
            state.newConversation()
            let blind = await timed(state, prompt, [picture])
            check(blind.reply?.error == nil && blind.reply?.content.isEmpty == false, "a message with a picture is still answered")
            return state.unload()
        }
        check(true, "the engine says it can see")

        let size = PicturePreparer.size(width: picture.width, height: picture.height, maxPixels: loaded.pictureSizes.limit(full: full))
        print("      kept as \(picture.width) by \(picture.height), sent as \(size.width) by \(size.height)")
        state.newConversation()
        let first = await timed(state, prompt, [picture])
        check(first.reply?.error == nil && first.reply?.content.isEmpty == false, "the model answered about the picture")
        print("      Retry of the same question:")
        let retried = await timed(state, nil)
        check(retried.reply?.error == nil && retried.reply?.content.isEmpty == false && state.current?.messages.first?.versions?.count == 2, "Retry answered it again")
        let second = await timed(state, "In one word: was that a photograph or a screenshot?")
        check(second.reply?.error == nil && second.reply?.content.isEmpty == false, "it answered a second question")
        if let saved = state.current?.messages.first?.pictures?.first, let chat = state.currentID
        {
            let store = state.conversationStore.pictures
            let again = store.address(of: saved, in: chat, sizes: loaded.pictureSizes)
            check(again != nil && again == store.address(of: saved, in: chat, sizes: loaded.pictureSizes), "the picture is the same bytes each time")
        }
        else { check(false, "the picture is saved with the chat") }

        if let record = try? String(contentsOf: AppInfo.dataFolder.appendingPathComponent("record.txt"), encoding: .utf8)
        {
            check(first.reply?.content == second.reply?.content, "both turns sent the very same picture")
            check(first.reply?.content.contains(" \(size.width) by ") == true, "in the size it should be")
            check(record.contains("read 1 of 1 pictures") && record.contains("read 0 of 1 pictures"), "and it was read only once")

            //More detail counts as a new picture
            guard let message = state.current?.messages.first, var saved = message.pictures?.first else { return check(false, "the message is there") }
            saved.fullDetail = !full
            state.edit(messageID: message.id, newText: message.content, pictures: [saved])
            _ = await SelfTest.wait(5) { state.live.message != nil }
            check(state.live.picturesToRead == 1, "the chat knows that a picture is being read")
            state.stopGenerating()
            check(await SelfTest.wait(2) { !state.isGenerating }, "Stop works while a picture is being read")
            state.regenerate()
            _ = await SelfTest.wait(20) { !state.isGenerating }
            let other = state.current?.messages.last?.content ?? ""
            check(other.hasPrefix("1 pictures") && (picture.width * picture.height <= loaded.pictureSizes.normal || other != first.reply?.content), "in the other detail another size is sent: \(other)")
        }

        let pretend = FileManager.default.fileExists(atPath: AppInfo.dataFolder.appendingPathComponent("record.txt").path)
        guard let changed = PicturePreparer.shrink(picture.data, maxPixels: picture.width * picture.height * 9 / 10) else { return check(false, "a changed copy of the picture") }
        state.newConversation()
        let asked = Date()
        state.send(prompt, pictures: [PreparedPicture(name: "Changed copy", data: changed.data, ending: changed.ending, width: changed.width, height: changed.height, fullDetail: full)])
        _ = await SelfTest.wait(10) { state.live.message != nil }
        try? await Task.sleep(nanoseconds: pretend ? 300_000_000 : 5_000_000_000) //Still reading the picture at this point
        let silent = state.isGenerating && state.live.message?.isEmptyReply == true && (state.live.message?.reasoning ?? "").isEmpty
        check(silent && state.live.picturesToRead == 1, String(format: "%.1f s in, the new picture is still being read", Date().timeIntervalSince(asked)))
        let stopped = Date()
        state.stopGenerating()
        check(await SelfTest.wait(3) { !state.isGenerating }, String(format: "Stop ended the reply in %.2f s", Date().timeIntervalSince(stopped)))
        check(state.current?.messages.contains { $0.error != nil } == false && state.loadedModel != nil, "the chat is not marked as failed, and the model is still loaded")
        state.newConversation()
        var said = false
        let watcher = state.live.$message.sink { if $0 != nil { said = said || state.live.finishingPicture } }
        let after = await timed(state, "What is the capital of France?")
        watcher.cancel()
        print(String(format: "      the question after Stop waited %.1f s for its first word", after.first))
        check(said, "the chat says that the engine finishes the picture first")
        check(after.reply?.error == nil && after.reply?.content.contains("Paris") == true, "and the question is answered")
        check(state.current?.messages.contains { $0.error != nil } == false, "with nothing marked as failed")
        state.unload()
    }
}
