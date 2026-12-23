import Foundation

func runEngineRecoveryTests()
{
    func reply(_ content: String = "", reasoning: String? = nil, error: String? = nil) -> ChatMessage
    {
        var message = ChatMessage(role: .assistant, content: content)
        message.reasoning = reasoning
        message.error = error
        return message
    }

    test("Engine recovery: \"Compute error.\" and a failed draft are recognised wherever they come, and nothing else is")
    {
        let body = "{\"error\":{\"code\":500,\"message\":\"Compute error.\",\"type\":\"server_error\"}}"
        expectEqual(ChatError.decode(status: 500, body: Data(body.utf8)), .engineFailed)
        expectEqual(ChatError.decode(streamError: .string("compute error")), .engineFailed)
        var accumulator = ChatStreamAccumulator()
        _ = accumulator.apply(JSONValue.parse(body)!)
        expectEqual(accumulator.error, .engineFailed)
        expectEqual(ChatError.engineFailed.errorDescription, EngineRecovery.CUT_SHORT)

        //Real engine output from when the graphics card hung
        expectEqual(ChatError.decode(streamError: .object(["message": .string("decode() failed: failed to process speculative batch")])), .engineFailed)
        expectEqual(ChatError.decode(streamError: .string("decode() failed: Compute error.")), .engineFailed)

        for other in ["Context size has been exceeded.", "Invalid input batch.", "decode() failed: Invalid input batch.", "decode() failed: ", "Loading model", "the tool said: Compute error. Try again", ""]
        {
            expect(!EngineRecovery.isComputeError(other), other)
            expect(ChatError.decode(streamError: .object(["message": .string(other)])) != .engineFailed, other)
        }
    }

    test("Engine recovery: loaded again once, and given up when the next reply fails the same way")
    {
        var recovery = EngineRecovery()
        expectEqual(recovery.step(after: reply("Half of"), engineFailed: true), .reload)
        expect(recovery.onTrial)
        expectEqual(recovery.step(after: reply("Half of"), engineFailed: true), .giveUp, "words before the failure do not count as working")
        expect(!recovery.onTrial, "a load by hand after that starts afresh")
    }

    test("Engine recovery: a reply that works ends the trial, and one that shows nothing does not")
    {
        var recovery = EngineRecovery()
        expectEqual(recovery.step(after: reply("Fine"), engineFailed: false), .nothing)
        expectEqual(recovery.step(after: reply(), engineFailed: true), .reload)
        expectEqual(recovery.step(after: reply(), engineFailed: false), .nothing, "stopped before the first word")
        expectEqual(recovery.step(after: reply(error: "This chat no longer fits"), engineFailed: false), .nothing)
        expect(recovery.onTrial, "still not proven")
        expectEqual(recovery.step(after: reply(reasoning: "Hm"), engineFailed: false), .nothing)
        expect(!recovery.onTrial)
        expectEqual(recovery.step(after: reply(), engineFailed: true), .reload, "a new failure much later is loaded again too")
    }

    test("Engine recovery: Automatic is offered only when it would change something")
    {
        let tiered = LayoutTuning(id: "tiered", name: "Experts shared", strategy: .tiered, args: [])
        expect(EngineRecovery.offersAutomatic(layering: tiered, chosen: "tiered", usual: nil), "a settled layering counts too")
        expect(EngineRecovery.offersAutomatic(layering: tiered, chosen: "tiered", usual: "blocks"))
        expect(!EngineRecovery.offersAutomatic(layering: tiered, chosen: "tiered", usual: "tiered"), "Automatic uses the same one")
        expect(!EngineRecovery.offersAutomatic(layering: tiered, chosen: nil, usual: "tiered"), "it was Automatic")
        expect(!EngineRecovery.offersAutomatic(layering: nil, chosen: "tiered", usual: nil), "the choice was not in use")
    }
}
