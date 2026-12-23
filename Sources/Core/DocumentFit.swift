import Foundation

struct DocumentFit: Equatable
{
    var needed: Int //Tokens in the whole request
    var documents: Int
    var context: Int
    var room: Int //Kept free for the reply

    var fits: Bool { needed + room <= context }

    var spare: Int { max(context - room - (needed - documents), 0) }

    //Thinking uses the same room as the reply
    static func room(context: Int, thinks: Bool) -> Int
    {
        max(min(thinks ? 2048 : 1024, context / 4), 1)
    }

    static func longer(than context: Int, needed: Int, limit: Int, thinks: Bool, fits: (Int) -> Bool) -> Int?
    {
        ContextChoice.steps(upTo: limit).first { $0 > context && needed + room(context: $0, thinks: thinks) <= $0 && fits($0) }
    }

    static func longest(limit: Int, fits: (Int) -> Bool) -> Int?
    {
        ContextChoice.steps(upTo: limit).last(where: fits)
    }

    //Aims a little under so the engine's own count still fits
    static func fitting(_ text: DocumentText, range: DocumentRange?, tokens: Int, into spare: Int) -> DocumentRange?
    {
        let parts = text.paged ? text.chosen(range) : lines(text, range)
        let whole = parts.reduce(0) { $0 + $1.text.utf8.count + 12 }
        guard tokens > 0, whole > 0, let first = parts.first?.number else { return nil }
        let share = Double(spare) / Double(tokens) * 0.95 * Double(whole)
        var (used, last) = (0.0, 0)
        for part in parts
        {
            used += Double(part.text.utf8.count + 12)
            if used > share { break }
            last = part.number
        }
        return last < first ? nil : DocumentRange(first: first, last: last)
    }

    private static func lines(_ text: DocumentText, _ range: DocumentRange?) -> [(number: Int, text: String)]
    {
        let first = range?.within(text.count)?.first ?? 1
        return (text.chosen(range).first?.text ?? "").split(separator: "\n", omittingEmptySubsequences: false).enumerated().map { (first + $0, String($1)) }
    }
}

//Reading slows down as the chat grows: time = a x tokens + b x (end squared - start squared)
struct ReadingPace: Equatable
{
    static let ENOUGH = 256 //Tokens, fewer than this is mostly start-up time

    private var perToken: Double
    private var growth: Double
    private var longest: Int

    init?(_ replies: [MessageStats])
    {
        let read = replies.filter { $0.promptTokens >= ReadingPace.ENOUGH && $0.timeToFirstTokenMS > 0 && $0.timeToFirstTokenMS.isFinite }.suffix(12).map
        { stats -> (tokens: Double, squares: Double, seconds: Double) in
            let (start, tokens) = (Double(stats.cachedTokens ?? 0), Double(stats.promptTokens))
            return (tokens, (start + tokens) * (start + tokens) - start * start, stats.timeToFirstTokenMS / 1000)
        }
        guard let largest = read.max(by: { $0.tokens < $1.tokens }) else { return nil }
        longest = Int(largest.tokens)
        //Least squares over the measured replies
        var (aa, ab, bb, at, bt) = (0.0, 0.0, 0.0, 0.0, 0.0)
        for one in read
        {
            let (a, b) = (one.tokens / one.seconds, one.squares / one.seconds)
            (aa, ab, bb, at, bt) = (aa + a * a, ab + a * b, bb + b * b, at + a, bt + b)
        }
        let spread = aa * bb - ab * ab
        let (a, b) = spread > aa * bb * 1e-3 ? ((at * bb - bt * ab) / spread, (aa * bt - ab * at) / spread) : (0, 0)
        if a > 0, b > 0 { (perToken, growth) = (a, b) } else { (perToken, growth) = (largest.seconds / largest.tokens, 0) }
    }

    func seconds(for tokens: Int, after known: Int = 0) -> Double
    {
        let (start, count) = (Double(max(known, 0)), Double(max(tokens, 0)))
        return perToken * count + growth * ((start + count) * (start + count) - start * start)
    }

    func words(for tokens: Int, after known: Int = 0) -> String
    {
        let seconds = seconds(for: tokens, after: known)
        let start = growth == 0 && tokens > longest * 4 && seconds >= 60 ? "at least " : "about "
        let minutes = Int((seconds / 60).rounded())
        if seconds < 10 { return "a few seconds" }
        if seconds < 55 { return start + "\(Int((seconds / 10).rounded()) * 10) seconds" }
        if minutes < 100 { return start + "\(max(minutes, 1)) min" }
        return start + String(format: "%.1f hours", seconds / 3600)
    }
}

enum TokenCounter
{
    //Older engines cannot count a request, so count its texts and add a few tokens for each message
    static func request(_ body: Data, baseURL: URL, apiKey: String?) async -> Int?
    {
        if let reply = await post("v1/chat/completions/input_tokens", body, baseURL, apiKey), let tokens = reply["input_tokens"]?.wholeNumber, tokens > 0 { return tokens }
        guard let json = JSONValue.parse(body), let messages = json["messages"]?.arrayValue else { return nil }
        var texts: [String] = []
        for message in messages
        {
            if case .string(let text)? = message["content"] { texts.append(text) }
            else { texts += (message["content"]?.arrayValue ?? []).compactMap { $0["text"]?.stringValue } }
            for key in ["reasoning_content", "tool_calls"] { if let more = message[key] { texts.append(more.stringValue ?? more.text()) } }
        }
        if let tools = json["tools"] { texts.append(tools.text()) }
        return await text(texts.joined(separator: "\n"), baseURL: baseURL, apiKey: apiKey).map { $0 + messages.count * 8 + 16 }
    }

    static func text(_ text: String, baseURL: URL, apiKey: String?) async -> Int?
    {
        let body = JSONValue.object(["content": .string(text)])
        return await post("tokenize", Data(body.text().utf8), baseURL, apiKey)?["tokens"]?.arrayValue?.count
    }

    private static func post(_ path: String, _ body: Data, _ baseURL: URL, _ apiKey: String?) async -> JSONValue?
    {
        var request = URLRequest(url: baseURL.appendingPathComponent(path))
        request.httpMethod = "POST"
        request.timeoutInterval = 60
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let apiKey, !apiKey.isEmpty { request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization") }
        request.httpBody = body
        guard let (data, response) = try? await URLSession.shared.data(for: request), (response as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        return JSONValue.parse(data)
    }
}
