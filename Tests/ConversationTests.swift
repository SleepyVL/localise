import Foundation

func runConversationTests()
{
    //total is the engine's count of the whole context
    func reply(_ text: String, contextAfter: Int? = nil) -> ChatMessage
    {
        var message = ChatMessage(role: .assistant, content: text)
        if let contextAfter
        {
            message.stats = MessageStats(tokensPerSecond: 50, timeToFirstTokenMS: 80, predictedTokens: 100,
                                         promptTokens: 50, cachedTokens: contextAfter - 150, stopReason: "Finished")
        }
        return message
    }

    func chat(_ messages: [ChatMessage]) -> Conversation
    {
        var conversation = Conversation()
        conversation.messages = messages
        return conversation
    }

    test("Versions: regenerating keeps the old reply, and it can be brought back")
    {
        var conversation = chat([ChatMessage(role: .user, content: "Question"), reply("First answer")])
        let question = conversation.messages[0].id
        expect(conversation.startNewVersion(of: question, newContent: nil))
        expectEqual(conversation.messages.count, 1, "the old reply has left the chat")
        expectEqual(conversation.messages[0].versions?.count, 2)
        expectEqual(conversation.messages[0].versionIndex, 1)
        conversation.messages.append(reply("Second answer"))

        expect(conversation.showVersion(0, of: question))
        expectEqual(conversation.messages.map { $0.content }, ["Question", "First answer"])
        expectEqual(conversation.messages[0].versionIndex, 0)
        expect(conversation.showVersion(1, of: question))
        expectEqual(conversation.messages.map { $0.content }, ["Question", "Second answer"])
        expect(!conversation.showVersion(5, of: question), "there is no sixth version")
    }

    test("Versions: editing a message keeps the old text and everything that followed it")
    {
        var conversation = chat([ChatMessage(role: .user, content: "One"), reply("Answer one"),
                                 ChatMessage(role: .user, content: "Two"), reply("Answer two"),
                                 ChatMessage(role: .user, content: "Three"), reply("Answer three")])
        let second = conversation.messages[2].id
        expect(conversation.startNewVersion(of: second, newContent: "Two, reworded"))
        expectEqual(conversation.messages.map { $0.content }, ["One", "Answer one", "Two, reworded"])
        conversation.messages.append(reply("Answer to the rewording"))

        expect(conversation.showVersion(0, of: second))
        expectEqual(conversation.messages.map { $0.content }, ["One", "Answer one", "Two", "Answer two", "Three", "Answer three"])
        expect(conversation.showVersion(1, of: second))
        expectEqual(conversation.messages.map { $0.content }, ["One", "Answer one", "Two, reworded", "Answer to the rewording"])
        //Only your own messages have versions
        expect(!conversation.startNewVersion(of: conversation.messages[1].id, newContent: "x"))
    }

    test("Versions: a third version, and a failed attempt that is not worth keeping")
    {
        var conversation = chat([ChatMessage(role: .user, content: "Question"), reply("One")])
        let question = conversation.messages[0].id
        conversation.startNewVersion(of: question, newContent: nil)
        conversation.messages.append(reply("Two"))
        conversation.showVersion(0, of: question)
        conversation.startNewVersion(of: question, newContent: nil) //Regenerates while the first version is showing
        conversation.messages.append(reply("Three"))
        expectEqual(conversation.messages[0].versions?.count, 3)
        expectEqual(conversation.messages[0].versionIndex, 2)
        for (index, expected) in ["One", "Two", "Three"].enumerated()
        {
            conversation.showVersion(index, of: question)
            expectEqual(conversation.messages.last?.content, expected)
        }

        var failed = ChatMessage(role: .assistant)
        failed.error = "The engine stopped answering."
        var retried = chat([ChatMessage(role: .user, content: "Question"), failed])
        retried.startNewVersion(of: retried.messages[0].id, newContent: nil)
        expect(retried.messages[0].versions == nil && retried.messages[0].versionIndex == nil)
        expectEqual(retried.messages.count, 1)
    }

    test("Versions: saved and loaded again, and a chat saved before versions existed still loads")
    {
        let folder = temporaryFolder("versions")
        let store = ConversationStore(folder: folder)
        var conversation = chat([ChatMessage(role: .user, content: "Question"), reply("One", contextAfter: 900)])
        conversation.startNewVersion(of: conversation.messages[0].id, newContent: "Question, reworded")
        conversation.messages.append(reply("Two", contextAfter: 950))
        conversation.firstSentID = conversation.messages[0].id
        conversation.thinkingOff = true
        store.save(conversation)
        let loaded = store.loadAll().first
        expectEqual(loaded?.thinkingOff, true, "a chat keeps its thinking switch")
        expectEqual(loaded?.messages.map { $0.content }, ["Question, reworded", "Two"])
        expectEqual(loaded?.messages[0].versions?.count, 2)
        expectEqual(loaded?.messages[0].versionIndex, 1)
        expectEqual(loaded?.messages[1].stats, conversation.messages[1].stats)
        expectEqual(loaded?.firstSentID, conversation.firstSentID)
        expectEqual(loaded?.messages[0].versions?[0].tail.first?.content, "One")

        let old = """
        {"id":"7B0F6E5C-6F0B-4E0A-9E0E-0C7A3D1B2A11","title":"Old chat","created":"2026-12-01T10:00:00Z","updated":"2026-12-01T10:00:05Z",
         "messages":[{"id":"7B0F6E5C-6F0B-4E0A-9E0E-0C7A3D1B2A12","role":"user","content":"Hi","date":"2026-12-01T10:00:00Z"},
                     {"id":"7B0F6E5C-6F0B-4E0A-9E0E-0C7A3D1B2A13","role":"assistant","content":"Hello","date":"2026-12-01T10:00:01Z",
                      "stats":{"tokensPerSecond":50,"timeToFirstTokenMS":80,"predictedTokens":3,"promptTokens":9,"stopReason":"Finished"}}]}
        """
        try old.write(to: folder.appendingPathComponent("old.json"), atomically: true, encoding: .utf8)
        let both = store.loadAll()
        expectEqual(both.count, 2)
        let oldChat = both.first { $0.title == "Old chat" }
        expectEqual(oldChat?.messages.count, 2)
        expect(oldChat?.contextTokens == nil, "no count was saved then, so none is shown")
        expect(oldChat?.thinkingOff == nil, "and thinking is on, as it always was")
    }

    test("Context: the count shown is the engine's from the latest reply")
    {
        var conversation = chat([ChatMessage(role: .user, content: "One"), reply("Answer", contextAfter: 1200),
                                 ChatMessage(role: .user, content: "Two"), reply("Answer", contextAfter: 2600)])
        expectEqual(conversation.contextTokens, 2600)
        conversation.messages.append(ChatMessage(role: .user, content: "Three"))
        expect(conversation.contextTokens == nil, "a message has been added since, and the app does not guess its size")
        expect(chat([]).contextTokens == nil)

        expectEqual(ContextPolicy.level(used: 2600, contextLength: 8192), .fine)
        expectEqual(ContextPolicy.level(used: 6554, contextLength: 8192), .nearlyFull)
        expectEqual(ContextPolicy.level(used: 8000, contextLength: 8192), .full)
        expectEqual(ContextPolicy.level(used: 0, contextLength: 8192), .fine)
        expectEqual(ContextPolicy.level(used: 500, contextLength: 0), .fine, "no model loaded")
    }

    test("Context: leaving out the oldest turns cuts at one of your messages and keeps about half")
    {
        //Eight turns of about 1000 tokens each in a context of 8192
        var messages: [ChatMessage] = []
        for turn in 1...8
        {
            messages.append(ChatMessage(role: .user, content: "Question \(turn)"))
            messages.append(reply("Answer \(turn)", contextAfter: turn * 1000))
        }
        messages.append(ChatMessage(role: .user, content: "Question 9"))
        let shares = ContextPolicy.tokenShares(messages)
        expectEqual(shares[0] + shares[1], 1000, "a turn's share is what the engine counted for it")
        expectEqual(shares[0...15].reduce(0, +), 8000)

        let cut = ContextPolicy.cut(messages: messages, contextLength: 8192)
        expectEqual(cut, 8, "turns 5 to 8 and the new question stay: about 4000 tokens")
        expectEqual(messages[cut ?? 0].role, .user)
        expect(ContextPolicy.cut(messages: [ChatMessage(role: .user, content: "Only")], contextLength: 8192) == nil)
        expect(ContextPolicy.cut(messages: messages, contextLength: 0) == nil)
    }

    test("Context: a tool call is never parted from its result, and uncounted messages use a rough size")
    {
        var call = ChatMessage(role: .assistant)
        call.toolCalls = [ToolCall(id: "c1", name: "web__fetch", arguments: "{}")]
        var page = ChatMessage(role: .tool, content: String(repeating: "word ", count: 3000)) //About 5000 tokens, never counted
        page.toolCallID = "c1"
        let messages = [ChatMessage(role: .user, content: "Small talk"), ChatMessage(role: .assistant, content: "Indeed."),
                        ChatMessage(role: .user, content: "Fetch the page"), call, page, ChatMessage(role: .assistant, content: "Here is a summary."),
                        ChatMessage(role: .user, content: "Thanks, and now?")]
        let cut = ContextPolicy.cut(messages: messages, contextLength: 4096)
        expectEqual(cut, 6, "the turn with the big result goes whole; the cut is not put between the call and the result")
        //The latest turn is always kept, even when it is too big
        let big = [ChatMessage(role: .user, content: "Hello"), ChatMessage(role: .assistant, content: "Hi"),
                   ChatMessage(role: .user, content: String(repeating: "word ", count: 9000))]
        expectEqual(ContextPolicy.cut(messages: big, contextLength: 4096), 2)
    }

    test("Context: changing versions clears a cut that no longer points anywhere")
    {
        var conversation = chat([ChatMessage(role: .user, content: "One"), reply("Answer one"),
                                 ChatMessage(role: .user, content: "Two"), reply("Answer two")])
        conversation.firstSentID = conversation.messages[2].id
        conversation.startNewVersion(of: conversation.messages[0].id, newContent: "One, reworded")
        expect(conversation.firstSentID == nil, "the message the cut pointed at is no longer in the chat")
    }

    test("Search: finds text in the title and in messages, and shows where")
    {
        var conversation = chat([ChatMessage(role: .user, content: "How do lighthouses work?"),
                                 reply("A lamp sits behind a Fresnel lens, which gathers the light into a narrow beam that sweeps the sea as the lens turns.")])
        conversation.title = "Lighthouses"
        expect(conversation.matches(""))
        expect(conversation.matches("  "))
        expect(conversation.matches("lightHOUSE"))
        expect(conversation.matches("fresnel"))
        expect(conversation.matches(" fresnel\n"), "space around the words typed is ignored")
        expect(!conversation.matches("submarine"))
        expectEqual(conversation.snippet(for: "fresnel"), "...lamp sits behind a Fresnel lens, which gathers the light in...")
        expect(conversation.snippet(for: "submarine") == nil)
        expect(conversation.snippet(for: "") == nil)
        var result = ChatMessage(role: .tool, content: "zebra crossing")
        result.toolCallID = "c1"
        conversation.messages.append(result)
        expect(!conversation.matches("zebra"))
    }

    test("Titles come from the first message, with no model call")
    {
        expectEqual(Conversation.title(from: "What is the capital of France?"), "What is the capital of France?")
        expectEqual(Conversation.title(from: "\n\n  Second line start\nmore"), "Second line start")
        expectEqual(Conversation.title(from: String(repeating: "long ", count: 30)).count, 51)
        expectEqual(Conversation.title(from: "   "), "New chat")
    }

    test("Chat list: chats are grouped by day, and empty groups are left out")
    {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Europe/London")!
        calendar.firstWeekday = 2 //Monday
        func at(_ day: Int, _ hour: Int) -> Date
        {
            calendar.date(from: DateComponents(year: 2026, month: 12, day: day, hour: hour))!
        }
        let now = at(17, 15) //A Thursday afternoon
        expectEqual(ChatGroups.title(for: at(17, 9), now: now, calendar: calendar), "Today")
        expectEqual(ChatGroups.title(for: at(17, 0), now: now, calendar: calendar), "Today")
        expectEqual(ChatGroups.title(for: at(16, 23), now: now, calendar: calendar), "Yesterday")
        expectEqual(ChatGroups.title(for: at(14, 8), now: now, calendar: calendar), "Earlier this week") //Monday
        expectEqual(ChatGroups.title(for: at(13, 22), now: now, calendar: calendar), "Earlier") //The Sunday before
        expectEqual(ChatGroups.title(for: at(1, 12), now: now, calendar: calendar), "Earlier")

        func saved(_ title: String, _ date: Date) -> Conversation
        {
            var conversation = Conversation()
            conversation.title = title
            conversation.updated = date
            return conversation
        }
        let groups = ChatGroups.grouped([saved("a", at(17, 14)), saved("b", at(17, 8)), saved("c", at(15, 8)), saved("d", at(2, 8))], now: now, calendar: calendar)
        expectEqual(groups.map { $0.title }, ["Today", "Earlier this week", "Earlier"])
        expectEqual(groups.map { $0.chats.map { $0.title } }, [["a", "b"], ["c"], ["d"]])
        expect(ChatGroups.grouped([], now: now, calendar: calendar).isEmpty)
    }

    test("Tool cards: each call is paired with the tool message that answers it")
    {
        func result(_ id: String?, _ text: String) -> ChatMessage
        {
            var message = ChatMessage(role: .tool, content: text)
            message.toolCallID = id
            return message
        }
        var asking = ChatMessage(role: .assistant)
        asking.toolCalls = [ToolCall(id: "call_1", name: "files__read", arguments: "{}"), ToolCall(id: "call_2", name: "files__list", arguments: "{}")]
        var again = ChatMessage(role: .assistant)
        again.toolCalls = [ToolCall(id: "call_1", name: "files__read", arguments: "{}")] //The same id in a later reply
        let first = result("call_1", "one")
        let stray = result("call_9", "stray")
        let later = result("call_1", "three")
        let messages = [ChatMessage(role: .user, content: "go"), asking, first, stray, again, later, reply("done")]
        let pairs = ToolPairs(messages)
        expectEqual(pairs.answer(to: asking.toolCalls![0], in: asking)?.content, "one")
        expect(pairs.answer(to: asking.toolCalls![1], in: asking) == nil, "a call with no answer yet has none")
        expectEqual(pairs.answer(to: again.toolCalls![0], in: again)?.content, "three", "an id used twice pairs with the answer that follows its own reply")
        expectEqual(pairs.paired, [first.id, later.id], "a tool message no call asked for is drawn on its own")
        expect(ToolPairs([]).paired.isEmpty)
    }
}
