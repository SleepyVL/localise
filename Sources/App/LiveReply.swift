import Foundation
import Combine

//Kept apart from the text and slowed down, so neither redraws the other
@MainActor
final class LiveFigures: ObservableObject
{
    @Published fileprivate(set) var contextTokens = 0
    @Published fileprivate(set) var speedSamples: [Double] = [] //Four samples a second
}

//Its own object, so a log line does not redraw the whole window
@MainActor
final class EngineLogLines: ObservableObject
{
    @Published var lines: [String] = []
}

//Kept apart from the saved messages, so a new token redraws one message and not the window
@MainActor
final class LiveReply: ObservableObject
{
    @Published var message: ChatMessage?
    //While nobody can see the window the text is gathered but not drawn
    var isSeen: () -> Bool = { true }
    let figures = LiveFigures()
    @Published var reading: LiveReading?
    var picturesToRead = 0 //Set before a reply begins
    var finishingPicture = false //The engine finishes a picture even after Stop
    private(set) var conversationID: UUID?
    private var sampler = SpeedSampler()
    private var sampleTimer: Timer?
    private(set) var thoughtSeconds: Int?
    private var thinkingSince: Date?
    private var pendingContent = ""
    private var pendingReasoning = ""
    private var pendingContext = 0
    private var flushScheduled = false
    private var spentBefore = LivePace.mainThreadTime()
    private var pace = LivePace.QUICKEST

    func begin(_ message: ChatMessage, in conversationID: UUID)
    {
        self.conversationID = conversationID
        self.message = message
        spentBefore = LivePace.mainThreadTime()
        pace = 0
        reading = nil
        (thinkingSince, thoughtSeconds) = (nil, nil)
        pendingContent = ""
        pendingReasoning = ""
        startSampling()
    }

    //Only ticks during a reply
    private func startSampling()
    {
        guard sampleTimer == nil else { return }
        let timer = Timer(timeInterval: SpeedSampler.INTERVAL, repeats: true)
        { [weak self] _ in
            MainActor.assumeIsolated
            {
                guard let self else { return }
                self.sampler.tick()
                if self.isSeen(), !self.flushScheduled { self.showFigures() }
            }
        }
        RunLoop.main.add(timer, forMode: .common) //Keeps going while a menu is open or the page is scrolling
        sampleTimer = timer
    }

    private func showFigures()
    {
        if figures.speedSamples != sampler.samples { figures.speedSamples = sampler.samples }
        if pendingContext > 0, pendingContext != figures.contextTokens { figures.contextTokens = pendingContext }
    }

    //Only slows the drawing, the engine never waits
    func append(content: String, reasoning: String)
    {
        if thinkingSince == nil, !reasoning.isEmpty { thinkingSince = Date() }
        if !content.isEmpty { stopThinking() }
        pendingContent += content
        pendingReasoning += reasoning
        sampler.count()
        scheduleFlush()
    }

    private func stopThinking()
    {
        if thoughtSeconds == nil, let since = thinkingSince { thoughtSeconds = max(0, Int(Date().timeIntervalSince(since).rounded())) }
    }

    func thoughtSeconds(of finished: ChatMessage) -> Int?
    {
        guard finished.id == message?.id else { return nil }
        stopThinking()
        return thoughtSeconds
    }

    func setContext(_ tokens: Int)
    {
        pendingContext = tokens
    }

    private func scheduleFlush()
    {
        if flushScheduled { return }
        flushScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + pace)
        { [weak self] in
            MainActor.assumeIsolated
            {
                guard let self else { return }
                if self.isSeen() { self.flush() } else { self.flushScheduled = false }
            }
        }
    }

    func flush()
    {
        flushScheduled = false
        let spent = LivePace.mainThreadTime()
        pace = LivePace.next(spent: spent - spentBefore)
        spentBefore = spent
        if pendingContent.isEmpty && pendingReasoning.isEmpty { return }
        guard var next = message else { return }
        next.content += pendingContent
        next.thoughtSeconds = thoughtSeconds
        if !pendingReasoning.isEmpty { next.reasoning = (next.reasoning ?? "") + pendingReasoning }
        message = next //Set once, so one piece is one redraw
        if sampleTimer != nil { showFigures() }
        pendingContent = ""
        pendingReasoning = ""
    }

    func setToolCalls(_ calls: [ToolCall])
    {
        stopThinking()
        message?.toolCalls = calls
    }

    func end()
    {
        message = nil
        reading = nil
        (thinkingSince, thoughtSeconds) = (nil, nil)
        picturesToRead = 0
        pendingContent = ""
        pendingReasoning = ""
    }

    func reset()
    {
        end()
        conversationID = nil
        figures.contextTokens = 0
        pendingContext = 0
        sampleTimer?.invalidate()
        sampleTimer = nil
        sampler.reset()
        if !figures.speedSamples.isEmpty { figures.speedSamples = [] }
    }
}

struct LiveReading: Equatable
{
    var progress: ReadingProgress
    var at: Date
    var first: ReadingProgress?

    func words(at now: Date) -> String { progress.words(since: first, after: now.timeIntervalSince(at)) }
}
