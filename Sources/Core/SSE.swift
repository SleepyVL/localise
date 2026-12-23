import Foundation

//Server-sent events, which stream text over one HTTP reply

struct SSEEvent: Equatable
{
    var event = "message"
    var data = ""
    var id: String?
}

struct SSEParser
{
    static let MAX_LINE = 32 * 1024 * 1024

    private var buffer = Data()
    private var searched = 0 //How much of the buffer has been searched for a line end
    private var afterCR = false //The last chunk ended on \r, so a \n at the start of the next belongs to it
    private var atStart = true
    private var event = ""
    private var dataLines: [String] = []
    private var id: String?

    //Lines are decoded once whole, so a character split between two chunks survives
    mutating func feed(_ chunk: Data) -> [SSEEvent]
    {
        var events: [SSEEvent] = []
        var chunk = chunk
        if afterCR, chunk.first == 0x0A { chunk = chunk.dropFirst() }
        if !chunk.isEmpty { afterCR = false }
        buffer.append(chunk)

        //A line may end with \n, \r\n or \r
        var lineStart = 0
        var index = searched
        let count = buffer.count
        var lines: [Data] = []
        buffer.withUnsafeBytes
        { (bytes: UnsafeRawBufferPointer) in
            while index < count
            {
                let byte = bytes[index]
                if byte == 0x0A || byte == 0x0D
                {
                    lines.append(Data(bytes[lineStart..<index]))
                    if byte == 0x0D
                    {
                        if index + 1 < count
                        {
                            if bytes[index + 1] == 0x0A { index += 1 }
                        }
                        else
                        {
                            afterCR = true
                        }
                    }
                    lineStart = index + 1
                }
                index += 1
            }
        }
        if lineStart > 0 { buffer.removeSubrange(0..<lineStart) }
        if buffer.count > SSEParser.MAX_LINE { buffer = Data() }
        searched = buffer.count

        for line in lines
        {
            if let finished = handle(line) { events.append(finished) }
        }
        return events
    }

    mutating func finish() -> SSEEvent?
    {
        if !buffer.isEmpty
        {
            let line = buffer
            buffer = Data()
            searched = 0
            if let finished = handle(line) { return finished }
        }
        return dispatch()
    }

    private mutating func handle(_ bytes: Data) -> SSEEvent?
    {
        var bytes = bytes
        if atStart
        {
            atStart = false
            if bytes.starts(with: [0xEF, 0xBB, 0xBF]) { bytes = bytes.dropFirst(3) } //Skips a byte-order mark
        }
        let line = String(decoding: bytes, as: UTF8.self)
        if line.isEmpty { return dispatch() }
        if line.hasPrefix(":") { return nil } //A comment, used as a keep-alive

        var field = line
        var value = ""
        if let colon = line.firstIndex(of: ":")
        {
            field = String(line[..<colon])
            value = String(line[line.index(after: colon)...])
            if value.hasPrefix(" ") { value.removeFirst() }
        }
        switch field
        {
        case "data": dataLines.append(value)
        case "event": event = value
        case "id": id = value
        case "error":
            //Not in the standard, but llama.cpp has sent errors as "error: {...}"
            dataLines.append(value)
            event = "error"
        default: break
        }
        return nil
    }

    private mutating func dispatch() -> SSEEvent?
    {
        defer
        {
            event = ""
            dataLines = []
        }
        if dataLines.isEmpty { return nil }
        return SSEEvent(event: event.isEmpty ? "message" : event, data: dataLines.joined(separator: "\n"), id: id)
    }
}

final class HTTPStream: NSObject, URLSessionDataDelegate
{
    //The delegate runs on another thread, so everything shared is behind one lock
    private let lock = NSLock()
    private var session: URLSession?
    private var responseContinuation: CheckedContinuation<HTTPURLResponse, Error>?
    private var dataContinuation: AsyncThrowingStream<Data, Error>.Continuation?
    private var task: URLSessionDataTask?
    private var cancelled = false

    static func open(_ request: URLRequest) async throws -> (HTTPURLResponse, AsyncThrowingStream<Data, Error>)
    {
        let stream = HTTPStream()
        return try await stream.start(request)
    }

    private func start(_ request: URLRequest) async throws -> (HTTPURLResponse, AsyncThrowingStream<Data, Error>)
    {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 6 * 3600 //Reading a very long chat can take over an hour before the first word
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        let session = URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
        let task = session.dataTask(with: request)
        lock.withLock
        {
            self.session = session
            self.task = task
        }

        let body = AsyncThrowingStream<Data, Error>
        { continuation in
            lock.withLock { self.dataContinuation = continuation }
            continuation.onTermination =
            { [weak self] _ in
                self?.cancel()
            }
        }
        let response = try await withTaskCancellationHandler
        {
            try await withCheckedThrowingContinuation
            { (continuation: CheckedContinuation<HTTPURLResponse, Error>) in
                //A stop that came before this point must not be lost
                let alreadyCancelled = lock.withLock
                { () -> Bool in
                    if cancelled { return true }
                    self.responseContinuation = continuation
                    return false
                }
                if alreadyCancelled
                {
                    continuation.resume(throwing: CancellationError())
                    session.invalidateAndCancel()
                }
                else
                {
                    task.resume()
                }
            }
        }
        onCancel:
        {
            self.cancel()
        }
        return (response, body)
    }

    private func cancel()
    {
        let (task, session) = lock.withLock
        { () -> (URLSessionDataTask?, URLSession?) in
            cancelled = true
            return (self.task, self.session)
        }
        task?.cancel()
        session?.finishTasksAndInvalidate()
    }

    private func takeResponseContinuation() -> CheckedContinuation<HTTPURLResponse, Error>?
    {
        lock.withLock
        {
            let continuation = responseContinuation
            responseContinuation = nil
            return continuation
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void)
    {
        if let http = response as? HTTPURLResponse
        {
            takeResponseContinuation()?.resume(returning: http)
        }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data)
    {
        lock.withLock { dataContinuation }?.yield(data)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?)
    {
        let body = lock.withLock { dataContinuation }
        if let error
        {
            takeResponseContinuation()?.resume(throwing: error)
            body?.finish(throwing: error)
        }
        else
        {
            takeResponseContinuation()?.resume(throwing: URLError(.badServerResponse))
            body?.finish()
        }
        session.finishTasksAndInvalidate()
    }
}
