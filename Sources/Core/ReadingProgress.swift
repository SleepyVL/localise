import Foundation

//Reading a very long chat can take hours, which would look like a hang without this
struct ReadingProgress: Equatable
{
    static let WORTH_SAYING = 2000 //Tokens

    var total: Int
    var cached: Int
    var processed: Int //Includes the cached ones
    var milliseconds: Double

    static func decode(_ json: JSONValue?) -> ReadingProgress?
    {
        guard let json, let total = json["total"]?.wholeNumber, total > 0 else { return nil }
        let cached = min(max(json["cache"]?.wholeNumber ?? 0, 0), total)
        let processed = min(max(json["processed"]?.wholeNumber ?? 0, cached), total)
        return ReadingProgress(total: total, cached: cached, processed: processed, milliseconds: max(json["time_ms"]?.doubleValue ?? 0, 0))
    }

    var toRead: Int { total - cached }
    var done: Int { processed - cached }
    var worthSaying: Bool { toRead >= ReadingProgress.WORTH_SAYING && processed < total }
    var fraction: Double { toRead > 0 ? Double(done) / Double(toRead) : 1 }

    //Many engines slow down as they read, so time is taken as a x tokens + b x tokens squared
    func secondsLeft(since earlier: ReadingProgress? = nil, after passed: TimeInterval = 0) -> TimeInterval?
    {
        guard done > 0, milliseconds > 0 else { return nil }
        let (now, all) = (Double(done), Double(toRead))
        let average = milliseconds / 1000 / now
        var growth = 0.0
        if let earlier, earlier.done > 0, earlier.done < done, earlier.milliseconds > 0
        {
            growth = max((average - earlier.milliseconds / 1000 / Double(earlier.done)) / (now - Double(earlier.done)), 0)
        }
        let whole = (average - growth * now) * all + growth * all * all
        return max(whole - milliseconds / 1000 - max(passed, 0), 0)
    }

    func words(since earlier: ReadingProgress? = nil, after passed: TimeInterval = 0) -> String
    {
        let start = "Reading the chat, \(Int(fraction * 100))%"
        guard let left = secondsLeft(since: earlier, after: passed) else { return start }
        let minutes = Int((left / 60).rounded(.up))
        if left < 60 { return start + " · under a minute left" }
        if minutes < 100 { return start + " · about \(minutes) min left" }
        return start + String(format: " · about %.1f hours left", Double(minutes) / 60)
    }
}
