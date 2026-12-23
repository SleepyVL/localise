import Foundation

//After "Compute error." llama-server fails every request but still says it is healthy
//So load the model again once, and give up if the next reply fails too
struct EngineRecovery: Equatable
{
    enum Step: Equatable
    {
        case nothing
        case reload
        case giveUp
    }

    static let CUT_SHORT = "The engine stopped working, so this reply was cut short."
    static let LOADED_AGAIN = "The engine stopped working, so this reply was cut short and the model was loaded again."
    static let GAVE_UP = "The engine stopped working twice in a row, the second time straight after the model was loaded again."

    private(set) var onTrial = false //Loaded again after a failure and no reply has worked since

    mutating func step(after reply: ChatMessage, engineFailed: Bool) -> Step
    {
        if engineFailed
        {
            onTrial.toggle()
            return onTrial ? .reload : .giveUp
        }
        //Any words at all show the engine works again
        if !reply.isEmptyReply || !(reply.reasoning ?? "").isEmpty { onTrial = false }
        return .nothing
    }

    //Drafting is often first to notice, and has its own message
    static func isComputeError(_ message: String) -> Bool
    {
        var words = message.trimmingCharacters(in: CharacterSet(charactersIn: ". \n")).lowercased()
        let place = "decode() failed: "
        if words.hasPrefix(place) { words.removeFirst(place.count) }
        return words == "compute error" || words == "failed to process speculative batch"
    }

    //False when Automatic would use the same layering anyway
    static func offersAutomatic(layering: LayoutTuning?, chosen: String?, usual: String?) -> Bool
    {
        guard let layering, layering.id == chosen else { return false }
        return layering.id != usual
    }
}
