import SwiftUI
import AppKit

struct ChatScreen: View
{
    @EnvironmentObject var state: AppState
    @State private var dropping = false

    var body: some View
    {
        HStack(spacing: 0)
        {
            VStack(spacing: 0)
            {
                Transcript()
                Composer(draft: state.draft, dropping: $dropping)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Theme.window)
            .takesPictures(state, over: $dropping)
            if state.inspectorVisible
            {
                Hairline(vertical: true)
                Inspector().frame(width: Theme.INSPECTOR_WIDTH)
            }
        }
    }
}

//Rounded, so small movements do not redraw anything
struct ScrollPlace: Equatable
{
    var offset: Int
    var fromBottom: Int
    var height: Int //Height of the whole transcript
    var viewport: Int //Height of the part that shows
}

struct Transcript: View
{
    static let FOLLOW_WITHIN: CGFloat = 40 //Points from the bottom that still count as following
    static let SETTLES_IN = 0.5 //Seconds after sending where a scroll is not taken as the user's
    static let RECENT = 8 //Newest messages that are always laid out in full
    static let TURN_GAP: CGFloat = 20
    static let PART_GAP: CGFloat = 8

    @EnvironmentObject var state: AppState
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var following = true //Scrolling up turns it off, reaching the bottom turns it back on
    @State private var position = ScrollPosition(edge: .bottom)
    @State private var settling = Date.distantPast
    @State private var scrolledDown = false

    var body: some View
    {
        let conversation = state.current
        let messages = conversation?.messages ?? []
        let writingHere = state.isGenerating && state.generatingID == state.currentID
        if messages.isEmpty && !writingHere
        {
            TranscriptEmpty()
        }
        else
        {
            //An overlay, so a longer reply does not make the whole window measure itself again
            Color.clear.overlay { scroller(messages, cut: conversation?.firstSentIndex, writingHere: writingHere) }
        }
    }

    private func scroller(_ messages: [ChatMessage], cut: Int?, writingHere: Bool) -> some View
    {
        //A call and its result are drawn as one card
        let pairs = ToolPairs(messages)
        let lastShown = messages.lastIndex { !pairs.paired.contains($0.id) }
        return ScrollView
        {
            //Only older messages go in the lazy list. It guesses heights, and a wrong guess on a long reply left the page blank
            let rows = Array(messages.enumerated())
            let older = Transcript.olderCount(messages.count)
            LazyVStack(alignment: .leading, spacing: 0)
            {
                ForEach(rows[..<older], id: \.element.id)
                { index, message in
                    row(message, at: index, in: messages, pairs: pairs, lastShown: lastShown, cut: cut, writingHere: writingHere)
                }
                VStack(alignment: .leading, spacing: 0)
                {
                    ForEach(rows[older...], id: \.element.id)
                    { index, message in
                        row(message, at: index, in: messages, pairs: pairs, lastShown: lastShown, cut: cut, writingHere: writingHere)
                    }
                    LiveRows(live: state.live, shownConversation: state.currentID, namesModels: state.settings.showFigures, continues: messages.last.map { $0.role != .user } ?? false)
                }
            }
            .frame(maxWidth: Theme.COLUMN_WIDTH, alignment: .leading)
            .padding(.horizontal, Theme.SPACE.xxl)
            .padding(.top, Theme.SPACE.xl)
            .padding(.bottom, Theme.SPACE.m)
            .frame(maxWidth: .infinity)
        }
        .onScrollGeometryChange(for: ScrollPlace.self)
        { geometry in
            let bottom = geometry.contentSize.height + geometry.contentInsets.bottom - geometry.contentOffset.y - geometry.containerSize.height
            return ScrollPlace(offset: Int(geometry.contentOffset.y), fromBottom: Int(max(bottom, 0)), height: Int(geometry.contentSize.height),
                               viewport: Int(geometry.containerSize.height))
        }
        action:
        { old, new in
            if (new.offset > 0) != scrolledDown { scrolledDown = new.offset > 0 }
            if !following
            {
                if CGFloat(new.fromBottom) <= Transcript.FOLLOW_WITHIN { setFollowing(true) }
            }
            else if new.height != old.height || new.viewport != old.viewport
            {
                //New text or a new window size keeps the end in view
                position.scrollTo(edge: .bottom)
            }
            else if new.offset < old.offset, CGFloat(new.fromBottom) > Transcript.FOLLOW_WITHIN
            {
                //If the length has not changed then it was the user who scrolled, except just after sending
                if Date() < settling { position.scrollTo(edge: .bottom) } else { setFollowing(false) }
            }
        }
        .scrollPosition($position)
        .defaultScrollAnchor(.bottom, for: .initialOffset)
        //Without this the page jumps to the top when a long reply finishes
        .defaultScrollAnchor(following ? .bottom : nil, for: .sizeChanges)
        .onChange(of: messages.count)
        {
            //Your own message always scrolls into view, a finished reply only if you were following
            if messages.last?.role == .user
            {
                following = true
                settling = Date().addingTimeInterval(Transcript.SETTLES_IN)
                if reduceMotion { position.scrollTo(edge: .bottom) }
                else { withAnimation(.easeOut(duration: 0.2)) { position.scrollTo(edge: .bottom) } }
            }
            else if following { position.scrollTo(edge: .bottom) }
        }
        .onChange(of: state.currentID)
        {
            following = true
            position.scrollTo(edge: .bottom)
        }
        .onAppear { position.scrollTo(edge: .bottom) }
        .overlay(alignment: .top)
        {
            if scrolledDown
            {
                LinearGradient(colors: [Theme.window, Theme.window.opacity(0)], startPoint: .top, endPoint: .bottom)
                    .frame(height: Transcript.TURN_GAP)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
        .overlay(alignment: .bottom)
        {
            if !following
            {
                Button
                {
                    following = true
                    position.scrollTo(edge: .bottom)
                }
                label:
                {
                    Label("Jump to latest", systemImage: "arrow.down")
                }
                .buttonStyle(StandardButtonStyle(capsule: true))
                .padding(.bottom, Theme.SPACE.l)
                .transition(reduceMotion ? .opacity : .opacity.combined(with: .offset(y: 4)))
            }
        }
    }

    //Goes up in steps, so messages rarely move between the two lists
    static func olderCount(_ count: Int) -> Int
    {
        max(0, count - RECENT) / RECENT * RECENT
    }

    @ViewBuilder
    private func row(_ message: ChatMessage, at index: Int, in messages: [ChatMessage], pairs: ToolPairs, lastShown: Int?, cut: Int?,
                     writingHere: Bool) -> some View
    {
        if !pairs.paired.contains(message.id)
        {
            if index == cut { CutLine().padding(.top, index == 0 ? 0 : Transcript.TURN_GAP) }
            //A reply that carries on after its tools is part of the same turn
            let continues = message.role != .user && index > 0 && messages[index - 1].role != .user
            MessageRow(message: message, isLast: index == lastShown, continues: continues,
                       answers: pairs.answers[message.id] ?? [:], writingHere: writingHere)
                .padding(.top, index == 0 ? 0 : (continues ? Transcript.PART_GAP : Transcript.TURN_GAP))
        }
    }

    private func setFollowing(_ value: Bool)
    {
        withAnimation(Theme.FADE) { following = value }
    }
}

struct TranscriptEmpty: View
{
    static let HEADING = "Your model lives here, on this Mac."

    @EnvironmentObject var state: AppState

    var body: some View
    {
        if state.engine == nil
        {
            Welcome(heading: "Something is missing", lead: "Localise cannot find its engine, the part that runs a model. The Engine and log page shows where it belongs.")
            {
                Button("Open Engine and log") { state.screen = .developer }.buttonStyle(StandardButtonStyle())
            }
        }
        else if state.models.isEmpty
        {
            Welcome(heading: "First, you need a model.",
                    lead: "A model is the part that does the thinking. It is one large file, downloaded once and kept on this Mac, which has \(PlainWords.mac(state.ramBytes)) of memory. Each one is marked with how well it fits.")
            {
                HStack(spacing: Theme.SPACE.m)
                {
                    Button("Find a model") { state.screen = .discover }.buttonStyle(PrimaryButtonStyle())
                    Button("Add a file you have") { state.screen = .models }.buttonStyle(StandardButtonStyle())
                }
            }
        }
        else if state.loadedModel == nil, state.loadingModel == nil, state.modelToLoad == nil
        {
            Welcome(heading: "Which model shall it be?", lead: "Pick one to open. It is ready to talk as soon as it has been read into memory.")
            {
                VStack(spacing: 0)
                {
                    Hairline()
                    ForEach(ModelPicking.ordered(state.models.filter { $0.canBeLoaded }, by: .recent, uses: state.settings.modelUse, lastID: state.settings.lastModelID).prefix(3))
                    { model in
                        StarterRow(symbol: "cube", title: state.name(of: model), detail: ModelMenu.about(model, state)) { state.choose(model) }.help(model.displayName)
                    }
                    StarterRow(symbol: "ellipsis", title: "Show all models", detail: "Search them, or change how one opens") { state.openAllModels() }
                }
            }
        }
        else
        {
            Welcome(heading: TranscriptEmpty.HEADING,
                    lead: "Your chats stay on this Mac and work without the internet, unless you switch on a tool that goes online.") { Starters() }
        }
    }
}

private struct Welcome<Actions: View>: View
{
    var heading: String
    var lead: String
    @ViewBuilder var actions: Actions

    var body: some View
    {
        //The mark is left out in the smallest window
        ViewThatFits(in: .vertical)
        {
            page(mark: true)
            page(mark: false)
            ScrollView { page(mark: false) }
        }
        .frame(maxWidth: Theme.COLUMN_WIDTH, maxHeight: .infinity)
        .padding(.horizontal, Theme.SPACE.xxl)
        .frame(maxWidth: .infinity)
    }

    private func page(mark: Bool) -> some View
    {
        VStack(alignment: .leading, spacing: 0)
        {
            if mark { LocaliseMark().frame(width: 58, height: 57).padding(.bottom, Theme.SPACE.xl).accessibilityHidden(true) }
            Text(heading).font(Theme.pageTitle).kerning(-0.3).foregroundStyle(Theme.text).accessibilityAddTraits(.isHeader)
            Text(lead).font(Theme.body).lineSpacing(3).foregroundStyle(Theme.secondary).fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: 480, alignment: .leading).padding(.top, Theme.SPACE.s).padding(.bottom, Theme.SPACE.xxl)
            actions
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, Theme.SPACE.l)
    }
}

private struct Starters: View
{
    @EnvironmentObject var state: AppState
    @State private var explaining = false

    var body: some View
    {
        let refusal = state.pictureRefusal
        VStack(spacing: 0)
        {
            Hairline()
            StarterRow(symbol: "doc.text", title: "Ask about a document", detail: "Drop in a PDF, Word file or notes") { state.chooseFiles(.documents) }
            StarterRow(symbol: "photo", title: "Ask about a picture",
                       detail: refusal == nil ? "This model can read photos and screenshots" : "Not with this model as it is. See why")
            {
                if refusal == nil { state.chooseFiles(.pictures) } else { explaining = true }
            }
            .popover(isPresented: $explaining, arrowEdge: .bottom) { VisionHelp() }
            StarterRow(symbol: Screen.skills.symbol, title: "Use a skill", detail: "Ready-made instructions for a type of job") { state.screen = .skills }
        }
    }
}

private struct StarterRow: View
{
    var symbol: String
    var title: String
    var detail: String
    var action: () -> Void
    @State private var hovering = false
    @FocusState private var focused: Bool

    var body: some View
    {
        Button(action: action)
        {
            HStack(spacing: Theme.SPACE.l)
            {
                Image(systemName: symbol).font(.system(size: Theme.ICON.rail)).foregroundStyle(Theme.accent).frame(width: 22)
                VStack(alignment: .leading, spacing: 1)
                {
                    Text(title).font(Theme.body).foregroundStyle(Theme.text).lineLimit(1).truncationMode(.middle)
                    Text(detail).font(Theme.label).foregroundStyle(Theme.tertiary).lineLimit(1)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, Theme.SPACE.s)
            .padding(.vertical, Theme.SPACE.l)
            .background(hovering ? Theme.hover : .clear)
            .overlay(alignment: .bottom) { Hairline() }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focused($focused)
        .focusEffectDisabled()
        .overlay(FocusRing(shown: focused))
        .onHover { hovering = $0 }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
    }
}

//Messages above this line are no longer sent to the model
struct CutLine: View
{
    @EnvironmentObject var state: AppState

    var body: some View
    {
        HStack(spacing: Theme.SPACE.m)
        {
            Hairline()
            Text("Messages above are kept here but no longer sent to the model\(leavesDocuments ? ", nor are their documents" : "")").font(Theme.caption).foregroundStyle(Theme.warn).fixedSize()
            Button("Send them again") { state.sendEverythingAgain() }
                .buttonStyle(BareButtonStyle(colour: Theme.accent))
                .font(Theme.caption)
                .disabled(state.isGenerating)
                .help("Send every message again. The chat may no longer fit in the context.")
            Hairline()
        }
        .frame(maxWidth: .infinity)
    }

    private var leavesDocuments: Bool
    {
        guard let chat = state.current, let cut = chat.firstSentIndex else { return false }
        return chat.messages[..<cut].contains { $0.documents != nil }
    }
}

//A reply being written is split into rows, and settled rows are not drawn again. This keeps long replies fast
struct LiveRows: View
{
    @ObservedObject var live: LiveReply
    var shownConversation: UUID?
    var namesModels: Bool
    var continues: Bool
    @State private var cache = MarkdownCache()

    var body: some View
    {
        //Only show a reply in the chat it belongs to
        if let message = live.message, live.conversationID == shownConversation
        {
            let blocks = cache.blocks(for: message.shownText, streaming: true)
            let lastStart = MarkdownView.lastGroupStart(blocks.count)
            let headShown = !continues && (namesModels || message.isStarting) || !(message.reasoning ?? "").isEmpty
            let tailShown = !blocks.isEmpty || !(message.toolCalls ?? []).isEmpty
            MessageRow(message: message, isLast: false, continues: continues, isLive: true, part: .head, reading: live.reading)
                .padding(.top, continues ? Transcript.PART_GAP : Transcript.TURN_GAP)
                .transaction { $0.animation = nil } //Never animate streamed text
            ForEach(Array(stride(from: 0, to: lastStart, by: MarkdownView.GROUP)), id: \.self)
            { start in
                MarkdownGroupView(blocks: Array(blocks[start..<(start + MarkdownView.GROUP)]), before: start == 0 ? nil : blocks[start - 1], unfinished: false)
                    .equatable()
                    .geometryGroup()
                    .padding(.top, start == 0 && headShown ? Transcript.PART_GAP : 0)
            }
            MessageRow(message: message, isLast: false, continues: continues, isLive: true,
                       part: .tail(blocks: Array(blocks[lastStart...]), before: lastStart == 0 ? nil : blocks[lastStart - 1]))
                .padding(.top, lastStart == 0 && headShown && tailShown ? Transcript.PART_GAP : 0)
                .transaction { $0.animation = nil }
        }
    }
}

struct ContextChoices: View
{
    @EnvironmentObject var state: AppState
    var retryAfter: Bool //Ask again once there is room

    var body: some View
    {
        //With a document in the chat, offer a longer context instead of leaving messages out
        if retryAfter, let needed = state.current?.messages.last?.overflow?.promptTokens, state.current?.sentMessages.contains(where: { $0.documents != nil }) == true,
           let longer = state.longerContext(for: needed)
        {
            Button("Reopen with \(Figures.count(longer))") { state.loadLonger(longer) }
                .buttonStyle(StandardButtonStyle(small: true))
                .disabled(state.isGenerating)
                .help("Opens the model again with a context of \(Figures.count(longer)) tokens, which it then keeps. Ask again when it is ready.")
        }
        if state.canLeaveOutOldest
        {
            Button(retryAfter ? "Leave out the oldest and retry" : "Leave out the oldest")
            {
                if state.leaveOutOldest(), retryAfter { state.regenerate() }
            }
            .buttonStyle(StandardButtonStyle(small: true))
            .disabled(state.isGenerating || (retryAfter && !state.canAskAgain))
            .help("The oldest messages stay on screen but are no longer sent. The engine reads the rest again once.")
        }
        Button("New chat") { state.newConversation() }
            .buttonStyle(StandardButtonStyle(small: true))
            .disabled(state.isGenerating)
    }
}

struct MessageRow: View
{
    static let WIDEST: CGFloat = 592 //78% of the reading column

    @EnvironmentObject var state: AppState
    var message: ChatMessage
    var isLast: Bool
    var continues = false //Carries on after its tools, so it has no header
    var answers: [String: ChatMessage] = [:] //Tool results by call ID
    var writingHere = false //A reply is being written in this chat
    var isLive = false
    var part = Part.whole
    var reading: LiveReading? //How far the engine is through a long chat
    @State private var hovering = false

    enum Part
    {
        case whole
        case head
        case tail(blocks: [MarkdownBlock], before: MarkdownBlock?) //The blocks still being written
    }

    var body: some View
    {
        Group
        {
            switch message.role
            {
            case .user:
                if state.editingMessageID == message.id { MessageEditor(message: message) }
                else { userMessage }
            case .assistant: assistantMessage
            case .tool: ToolCallCard(name: message.toolName ?? "tool", arguments: "", answer: message, progress: .answered, modelLimit: state.toolResultLimit)
            case .system: EmptyView()
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
    }

    //The buttons sit beside the text so they never add height
    private var userMessage: some View
    {
        HStack(alignment: .top, spacing: Theme.SPACE.xs)
        {
            Spacer(minLength: 0)
            userButtons
            VStack(alignment: .trailing, spacing: Theme.SPACE.m)
            {
                if message.documents != nil { MessageDocuments(message: message) }
                if message.pictures != nil { MessagePictures(message: message) }
                if !message.content.isEmpty || (message.pictures == nil && message.documents == nil)
                {
                    Text(message.content)
                        .font(Theme.reading)
                        .lineSpacing(4)
                        .foregroundStyle(Theme.text)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, 14)
                        .padding(.vertical, Theme.CONTROL_INSET)
                        .background(Theme.raised, in: UnevenRoundedRectangle(topLeadingRadius: 14, bottomLeadingRadius: 14, bottomTrailingRadius: Theme.RADIUS_SMALL, topTrailingRadius: 14, style: .continuous))
                }
                if message.pictures != nil, let loaded = state.loadedModel, !loaded.seesPictures
                {
                    Text("\(state.name(of: loaded)) cannot see \(message.pictures?.count == 1 ? "this picture" : "these pictures"). It is only told that \(message.pictures?.count == 1 ? "one was" : "they were") here.")
                        .font(Theme.caption).foregroundStyle(Theme.tertiary)
                }
            }
            .frame(maxWidth: MessageRow.WIDEST, alignment: .trailing)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Your message")
    }

    private var userButtons: some View
    {
        HStack(spacing: 0)
        {
            HStack(spacing: 0)
            {
                if isLast
                {
                    //Stopped before it began, so there is no reply to regenerate
                    IconButton(symbol: "arrow.clockwise", help: "Ask again") { state.regenerate() }
                        .disabled(!state.canAskAgain)
                }
                IconButton(symbol: "pencil", help: "Edit") { state.editingMessageID = message.id }
                    .disabled(state.isGenerating)
                if !message.content.isEmpty { IconButton(symbol: "doc.on.doc", help: "Copy") { Clipboard.copy(message.content) } }
            }
            .opacity(hovering || (isLast && !state.isGenerating) ? 1 : 0)
            if let versions = message.versions, versions.count > 1
            {
                VersionPager(count: versions.count, showing: message.versionIndex ?? versions.count - 1)
                { index in
                    state.showVersion(index, of: message.id)
                }
                .disabled(state.isGenerating)
            }
        }
        .padding(.top, Theme.SPACE.s)
        .fixedSize()
    }

    private var assistantMessage: some View
    {
        VStack(alignment: .leading, spacing: Transcript.PART_GAP)
        {
            if showsHead { head }
            if showsTail { tail }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Reply from \(message.modelName.map { state.name(ofFile: $0) } ?? "the model")")
    }

    private var showsHead: Bool
    {
        if case .tail = part { return false }
        return true
    }

    private var showsTail: Bool
    {
        if case .head = part { return false }
        return true
    }

    @ViewBuilder private var head: some View
    {
        let named = state.settings.showFigures
        let starting = isLive && message.isStarting
        if !continues, named || starting
        {
            HStack(spacing: Theme.SPACE.s)
            {
                if named
                {
                    Text(message.modelName.map { state.name(ofFile: $0) } ?? "Assistant").font(Theme.caption.weight(.semibold)).foregroundStyle(Theme.secondary).lineLimit(1)
                        .help(message.modelName ?? "")
                }
                //Only until something arrives, because a spinner redraws 60 times a second
                if starting
                {
                    ProgressView().controlSize(.mini).scaleEffect(0.7).frame(width: 10, height: 10).accessibilityLabel("Working on a reply")
                    //Reading a picture can take most of a minute on a processor
                    if state.live.picturesToRead > 0 || state.live.finishingPicture { ReadingPictures(count: state.live.picturesToRead, started: message.date) }
                    else if let reading, reading.progress.worthSaying { ReadingChat(reading: reading) }
                }
            }
            .frame(height: 18)
        }

        if let reasoning = message.reasoning, !reasoning.isEmpty
        {
            //Open while the model thinks, folded once the answer starts
            ReasoningBlock(text: reasoning, isThinking: isLive && message.content.isEmpty && (message.toolCalls ?? []).isEmpty, started: message.date,
                           seconds: message.thoughtSeconds, showsCount: state.settings.showFigures)
        }
    }

    @ViewBuilder private var tail: some View
    {
        if case .tail(let blocks, let before) = part
        {
            if !blocks.isEmpty { MarkdownGroupView(blocks: blocks, before: before, unfinished: true).equatable().geometryGroup() }
        }
        else if !message.content.isEmpty
        {
            MarkdownView(text: message.shownText, streaming: isLive)
        }
        if !isLive, let note = message.noAnswerNote ?? message.notJSONNote
        {
            Text(note).font(Theme.caption).foregroundStyle(Theme.warn).fixedSize(horizontal: false, vertical: true)
        }
        let calls = message.toolCalls ?? []
        ForEach(Array(calls.enumerated()), id: \.element.id)
        { index, call in
            ToolCallCard(name: call.name, arguments: call.arguments, answer: answers[call.id],
                         progress: progress(of: index, in: calls), modelLimit: state.toolResultLimit)
        }

        if message.overflow != nil
        {
            //Nothing is cut without asking, the user chooses
            NoticeStrip(text: message.error ?? "This chat no longer fits in the context.", colour: Theme.warn,
                        symbol: "exclamationmark.triangle.fill", block: true)
            {
                if isLast { ContextChoices(retryAfter: true) }
            }
            if isLast { advice }
        }
        else if let error = message.error
        {
            NoticeStrip(text: message.content.isEmpty ? error : "\(error) The part that arrived is kept above.",
                        symbol: "exclamationmark.triangle.fill", block: true)
            {
                if isLast
                {
                    Button("Retry") { state.regenerate() }
                        .buttonStyle(StandardButtonStyle(small: true))
                        .disabled(!state.canAskAgain)
                }
            }
        }
        else if isLast, !isLive, message.stats?.stoppedForContext == true
        {
            NoticeStrip(text: "The reply stopped here because the context is full.", colour: Theme.warn,
                        symbol: "exclamationmark.triangle.fill", block: true)
            {
                ContextChoices(retryAfter: false)
            }
            advice
        }

        //A failed reply has its own Retry
        let canRegenerate = isLast && message.error == nil
        if !isLive, message.stats != nil || !message.content.isEmpty || canRegenerate
        {
            //Always laid out, so hovering over a reply moves nothing
            HStack(spacing: Theme.SPACE.m)
            {
                HStack(spacing: Theme.SPACE.xxs)
                {
                    if !message.content.isEmpty
                    {
                        IconButton(symbol: "doc.on.doc", help: "Copy") { Clipboard.copy(message.content) }
                    }
                    if canRegenerate
                    {
                        IconButton(symbol: "arrow.clockwise", help: "Try again") { state.regenerate() }
                            .disabled(!state.canAskAgain)
                    }
                }
                .padding(.leading, -Theme.SPACE.xs) //Lines up the symbol with the text, not its box
                .opacity(hovering || isLast ? 1 : 0)
                if let stats = message.stats
                {
                    if state.settings.showFigures { StatsLine(stats: stats) }
                    else if let reason = stats.reasonToKnow { Text(reason).font(Theme.label).foregroundStyle(Theme.tertiary) }
                }
            }
            .frame(height: Theme.CONTROL_SMALL)
        }
    }

    private var advice: some View
    {
        let parts = state.current?.sentMessages.contains { ($0.documents ?? []).contains { $0.facts.count > 1 } } == true
        return Text((state.canLeaveOutOldest
             ? "Nothing has been cut. Leave out the oldest messages, start a new chat, or open the model again with a longer context, which needs more memory."
              : "There is no earlier message to leave out. Start a new chat, or open the model again with a longer context, which needs more memory.")
             + (parts ? " You can also edit the message with the document and choose fewer pages or lines." : ""))
            .font(Theme.caption)
            .foregroundStyle(Theme.tertiary)
            .fixedSize(horizontal: false, vertical: true)
    }

    //Calls run one at a time, in order
    private func progress(of index: Int, in calls: [ToolCall]) -> ToolCallCard.Progress
    {
        if answers[calls[index].id] != nil { return .answered }
        guard writingHere, isLast else { return .notRun }
        let firstOpen = calls.firstIndex { answers[$0.id] == nil }
        guard index == firstOpen else { return .queued }
        return state.pendingApproval?.call.id == calls[index].id ? .waiting : .running
    }
}

struct ReadingPictures: View
{
    var count: Int //Zero means it is still on the picture of a stopped reply
    var started: Date

    private var words: String
    {
        count == 0 ? "Finishing the picture from the reply you stopped" : count == 1 ? "Reading the picture" : "Reading \(count) pictures"
    }

    private var help: String
    {
        count == 0 ? "The engine cannot break off in the middle of a picture. Your message is next."
                   : "The model reads a picture once, before its first word. On a processor that can take most of a minute. Stop ends the reply at once, but the engine finishes the picture before it turns to the next message."
    }

    var body: some View
    {
        TimelineView(.periodic(from: started, by: 1))
        { context in
            HStack(spacing: Theme.SPACE.s)
            {
                Text(words).font(Theme.caption).foregroundStyle(Theme.secondary)
                Text("\(max(0, Int(context.date.timeIntervalSince(started)))) s").font(Theme.figure).foregroundStyle(Theme.tertiary)
            }
        }
        .help(help)
    }
}

struct ReadingChat: View
{
    var reading: LiveReading

    var body: some View
    {
        //The engine only reports every few thousand tokens, so the time counts down in between
        TimelineView(.periodic(from: reading.at, by: 5))
        { context in
            Text(reading.words(at: context.date))
                .font(Theme.caption).foregroundStyle(Theme.secondary).monospacedDigit()
        }
        .help("The model reads \(Figures.count(reading.progress.toRead)) tokens it has not seen before. It keeps them in mind while it stays open, so the next message is quick.")
    }
}

struct MessageEditor: View
{
    @EnvironmentObject var state: AppState
    var message: ChatMessage
    @State private var text: String
    @State private var pictures: [ChatPicture]
    @State private var documents: [ChatDocument]
    @FocusState private var focused: Bool

    init(message: ChatMessage)
    {
        self.message = message
        _text = State(initialValue: message.content)
        _pictures = State(initialValue: message.pictures ?? [])
        _documents = State(initialValue: message.documents ?? [])
    }

    var body: some View
    {
        let shape = RoundedRectangle(cornerRadius: Theme.RADIUS, style: .continuous)
        VStack(alignment: .trailing, spacing: Theme.SPACE.m)
        {
            if !documents.isEmpty { EditedDocuments(documents: $documents) }
            if !pictures.isEmpty
            {
                ScrollView(.horizontal) { HStack(spacing: Theme.SPACE.m) { ForEach(pictures) { chip($0) } } }
                    .scrollIndicators(.never)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            TextEditor(text: $text)
                .accessibilityLabel("Edit message")
                .font(Theme.reading)
                .lineSpacing(4)
                .scrollContentBackground(.hidden)
                .focused($focused)
                .frame(minHeight: 60, maxHeight: 200)
                .padding(Theme.SPACE.s)
                .background(Theme.raised, in: shape)
                .overlay(shape.strokeBorder(Theme.accent, lineWidth: 1))
            HStack(spacing: Theme.SPACE.m)
            {
                Text("The old version is kept.").font(Theme.caption).foregroundStyle(Theme.tertiary)
                Spacer(minLength: 0)
                Button("Cancel") { state.editingMessageID = nil }
                    .buttonStyle(StandardButtonStyle(small: true))
                    .keyboardShortcut(.cancelAction)
                Button("Save and resend")
                {
                    state.editingMessageID = nil
                    state.edit(messageID: message.id, newText: text, pictures: pictures, documents: documents)
                }
                .buttonStyle(PrimaryButtonStyle(small: true))
                .disabled((text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && pictures.isEmpty && documents.isEmpty) || state.isGenerating || state.schemaProblem != nil)
            }
        }
        .frame(maxWidth: .infinity)
        .onAppear { focused = true }
    }

    private func chip(_ picture: ChatPicture) -> some View
    {
        let url = state.currentID.flatMap { state.conversationStore.pictures.url(of: picture, in: $0) }
        return PictureChip(id: picture.id.uuidString, name: picture.name, pixels: picture.width * picture.height,
                           usualPixels: state.loadedModel?.pictureSizes.normal ?? PictureSizes().normal, fullDetail: picture.fullDetail == true,
                           detailHelp: state.fullDetailHelp, load: { url.flatMap { try? Data(contentsOf: $0) } },
                           setDetail: { full in if let index = pictures.firstIndex(where: { $0.id == picture.id }) { pictures[index].fullDetail = full ? true : nil } },
                           remove: { pictures.removeAll { $0.id == picture.id } })
    }
}

struct VersionPager: View
{
    var count: Int
    var showing: Int
    var show: (Int) -> Void

    var body: some View
    {
        HStack(spacing: 0)
        {
            IconButton(symbol: "chevron.left", help: "Earlier version") { show(showing - 1) }.disabled(showing <= 0)
            Text("\(showing + 1) of \(count)").font(Theme.figure).foregroundStyle(Theme.tertiary)
            IconButton(symbol: "chevron.right", help: "Later version") { show(showing + 1) }.disabled(showing >= count - 1)
        }
        .help("Versions of this message. Regenerating or editing keeps the old one.")
    }
}

struct StatsLine: View
{
    var stats: MessageStats

    var body: some View
    {
        //A narrow column drops the least needed figures instead of wrapping
        ViewThatFits(in: .horizontal)
        {
            line(text(tokens: true, firstToken: true, drafts: true))
            line(text(tokens: true, firstToken: false, drafts: true))
            line(text(tokens: false, firstToken: false, drafts: true))
            line(text(tokens: false, firstToken: false, drafts: false))
        }
        .help(helpText)
    }

    private func line(_ text: String) -> some View
    {
        Text(text)
            .font(Theme.figure)
            .foregroundStyle(Theme.tertiary)
            .lineLimit(1)
    }

    private func text(tokens: Bool, firstToken: Bool, drafts: Bool) -> String
    {
        var parts: [String] = []
        if stats.tokensPerSecond > 0
        {
            parts.append(String(format: "%.1f tokens a second", stats.tokensPerSecond))
            if tokens { parts.append("\(Figures.count(stats.predictedTokens)) in all") }
            if firstToken { parts.append(String(format: "%.2f s to the first", stats.timeToFirstTokenMS / 1000)) }
            if drafts, let kept = stats.draftsKeptPercent { parts.append("\(kept)% of drafts kept") }
        }
        if !stats.stopReason.isEmpty { parts.append(stats.stopReason) }
        return parts.joined(separator: " · ")
    }

    private var helpText: String
    {
        var text = "Measured by the engine."
        if let cached = stats.cachedTokens
        {
            text += " Prompt: \(Figures.count(stats.promptTokens)) tokens read, \(Figures.count(cached)) reused from the turn before."
        }
        if let drafted = stats.draftTokens, drafted > 0
        {
            text += " Drafting: \(Figures.count(stats.draftAccepted ?? 0)) of \(Figures.count(drafted)) tokens guessed ahead were kept."
        }
        return text
    }
}

struct ReasoningBlock: View
{
    static let LIVE_TAIL = 1400 //Characters of thinking drawn while it streams, to keep it fast

    var text: String
    var isThinking: Bool
    var started: Date
    var seconds: Int? //Nil for older chats that did not save it
    var showsCount = false
    @State private var chosen: Bool? //Nil until the user opens or closes it
    @State private var hovering = false
    @FocusState private var focused: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var open: Bool { chosen ?? isThinking }

    var body: some View
    {
        VStack(alignment: .leading, spacing: Theme.SPACE.s)
        {
            Button { chosen = !open }
            label:
            {
                HStack(spacing: Theme.SPACE.s)
                {
                    Image(systemName: "lightbulb").font(.system(size: Theme.ICON.row))
                    title
                    Image(systemName: "chevron.right").font(.system(size: 9, weight: .semibold))
                        .rotationEffect(.degrees(open ? 90 : 0))
                        .animation(reduceMotion ? nil : Theme.QUICK, value: open)
                }
                .foregroundStyle(hovering ? Theme.text : Theme.tertiary)
                .frame(height: Theme.CONTROL_SMALL)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .focused($focused)
            .focusEffectDisabled()
            .overlay(FocusRing(shown: focused))
            .onHover { hovering = $0 }
            .help(open ? "Fold the thinking away" : "Read what it thought")
            .accessibilityValue(open ? "Open" : "Closed")
            if open
            {
                Text(shown).font(Theme.label).foregroundStyle(Theme.secondary).lineSpacing(3).textSelection(.enabled)
                    .padding(.leading, Theme.SPACE.l)
                    .overlay(alignment: .leading) { Hairline(vertical: true) }
                    .padding(.leading, Theme.SPACE.s)
            }
        }
    }

    @ViewBuilder private var title: some View
    {
        if isThinking
        {
            TimelineView(.periodic(from: started, by: 1))
            { context in
                Text("Thinking, \(max(0, Int(context.date.timeIntervalSince(started)))) s").font(Theme.label).monospacedDigit()
            }
        }
        else
        {
            Text(PlainWords.thought(seconds: seconds) + (showsCount ? count : "")).font(Theme.label)
            if ThinkingLimit.cutShort(text)
            {
                Text("· stopped at the limit").font(Theme.label)
                    .help("The model reached this chat's thinking limit, so it was asked to answer. The limit is under Advanced in the chat settings.")
            }
        }
    }

    private var count: String
    {
        let words = text.split(whereSeparator: \.isWhitespace).count
        return " · \(Figures.count(words)) word\(words == 1 ? "" : "s")"
    }

    private var shown: String
    {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard isThinking, trimmed.count > ReasoningBlock.LIVE_TAIL else { return trimmed }
        let tail = trimmed.suffix(ReasoningBlock.LIVE_TAIL)
        //Start at a whole word
        let start = tail.firstIndex(where: \.isWhitespace) ?? tail.startIndex
        return "… " + tail[start...].trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

struct ToolCallCard: View
{
    enum Progress
    {
        case answered
        case waiting
        case running
        case queued
        case notRun
    }

    var name: String //The name the model used, "server__tool"
    var arguments: String
    var answer: ChatMessage?
    var progress: Progress
    var modelLimit: Int? //Characters of a result that the model is sent

    var body: some View
    {
        let parts = Self.split(name)
        ToolCard(server: parts.server, tool: parts.tool, arguments: arguments, status: status, result: answer?.content,
                 note: answer.flatMap { Self.modelNote(for: $0.content, modelLimit: modelLimit) }, noteColour: Theme.warn)
    }

    //Nil when the model was given the whole result
    static func modelNote(for result: String, modelLimit: Int?) -> String?
    {
        var notes: [String] = []
        if let cut = ToolResultLimit.cut(in: result)
        {
            notes.append("The model got a shortened result: it was \(Figures.count(cut.total)) characters long and the last \(Figures.count(cut.dropped)) were left out by the limit on the Tools screen.")
        }
        else if result.hasSuffix("]"), result.contains("This is not all of it.")
        {
            notes.append("This is one part of a longer text. The model was told how to ask for the next part.")
        }
        if let modelLimit, result.count > modelLimit
        {
            notes.append("\(notes.isEmpty ? "This result is" : "What is left is") \(Figures.count(result.count)) characters long. The model is sent the first \(Figures.count(modelLimit)) or so, so one result cannot fill the context.")
        }
        return notes.isEmpty ? nil : notes.joined(separator: " ")
    }

    private var status: ToolStatus
    {
        if let answer
        {
            if answer.denied == true { return .denied }
            if answer.error == MessageStats.STOPPED { return .notRun }
            return answer.error != nil ? .failed : .done
        }
        switch progress
        {
        case .waiting: return .waiting
        case .running: return .running
        case .queued: return .queued
        case .answered, .notRun: return .notRun
        }
    }

    //"files__read_file" is server "files" and tool "read_file". The app's own tools have no server
    static func split(_ name: String) -> (server: String?, tool: String)
    {
        guard let cut = name.range(of: ToolNaming.SEPARATOR), cut.lowerBound > name.startIndex, cut.upperBound < name.endIndex else { return (nil, name) }
        return (String(name[..<cut.lowerBound]), String(name[cut.upperBound...]))
    }
}

//Watches the live reply itself, so the rest is not redrawn as the count moves
struct LiveContextMeter: View
{
    static let WORTH_SAYING = 0.6 //Share of the context

    @EnvironmentObject var state: AppState
    @ObservedObject var live: LiveFigures

    var body: some View
    {
        //Without the figures it only shows once the context is nearly full
        if let usage = state.contextUsage
        {
            if state.settings.showFigures || Double(usage.used) >= LiveContextMeter.WORTH_SAYING * Double(usage.total)
            {
                ContextMeter(used: usage.used, limit: usage.total)
            }
        }
        else if state.settings.showFigures, let loaded = state.loadedModel
        {
            //Nothing has been counted yet, so do not make up a figure
            Text("\(Figures.count(loaded.contextLength)) ctx").font(Theme.figure).foregroundStyle(Theme.tertiary)
                .help("The engine counts what a chat uses when it replies")
        }
    }
}

struct Composer: View
{
    @EnvironmentObject var state: AppState
    @ObservedObject var draft: Draft //Kept outside this view, so the text survives a change of screen
    @State private var height: CGFloat = ComposerField.MIN_HEIGHT
    @State private var focused = false
    @State private var explaining = false
    @Binding var dropping: Bool

    private var usable: Bool { state.engine != nil && !state.models.isEmpty }

    var body: some View
    {
        VStack(spacing: Theme.SPACE.m)
        {
            //Warn before the context overflows, while there is still a choice
            if !state.isGenerating, let usage = state.contextUsage, usage.level != .fine
            {
                NoticeStrip(text: usage.level == .full
                                ? "The context is full: \(Figures.count(usage.used)) of \(Figures.count(usage.total)) tokens. The model cannot take another message in this chat as it stands."
                                : "The context is nearly full: \(Figures.count(usage.used)) of \(Figures.count(usage.total)) tokens. When it fills up the model has to stop.",
                            colour: usage.level == .full ? Theme.bad : Theme.warn, symbol: "exclamationmark.triangle.fill", block: true)
                {
                    ContextChoices(retryAfter: false)
                }
            }

            if let notice = state.pictureNotice
            {
                NoticeStrip(text: notice, colour: Theme.warn, symbol: "photo", block: true)
                {
                    Button("Dismiss") { state.pictureNotice = nil }.buttonStyle(StandardButtonStyle(small: true))
                }
            }

            if !state.attached.isEmpty, state.loadedModel != nil, state.pictureNotice == nil, let refusal = state.pictureRefusal
            {
                NoticeStrip(text: "\(refusal) The model would only be told that there was a picture.", colour: Theme.warn, symbol: "photo", block: true)
            }

            SchemaNotice()
            DocumentNotices()

            if state.waiting.isWaiting { waitingStrip }

            VStack(spacing: 0)
            {
                if !state.attached.isEmpty || state.preparingPictures > 0
                {
                    AttachedPictures().padding(.horizontal, Theme.CONTROL_INSET).padding(.top, Theme.CONTROL_INSET)
                }
                if !state.attachedDocuments.isEmpty || !state.documentsReading.isEmpty
                {
                    AttachedDocuments().padding(.horizontal, Theme.CONTROL_INSET).padding(.top, Theme.CONTROL_INSET).frame(maxWidth: .infinity, alignment: .leading)
                }
                ZStack(alignment: .topLeading)
                {
                    if draft.text.isEmpty
                    {
                        Text(prompt)
                            .font(Theme.reading)
                            .foregroundStyle(Theme.tertiary)
                            .lineLimit(1)
                            .padding(.top, 2)
                            .padding(.leading, 5) //Where the text view starts its own text
                            .allowsHitTesting(false)
                    }
                    ComposerField(text: $draft.text, height: $height, focused: $focused, enabled: usable,
                                  submit: { state.submit() },
                                  escape: { if state.isGenerating { state.stopGenerating() } },
                                  editLast: { editLast() },
                                  pictures: { state.add($0) },
                                  dragging: { dropping = $0 },
                                  takesKeys: { defer { state.listKeepsKeys = false }; return !state.listKeepsKeys })
                        .frame(height: height)
                }
                .padding(.horizontal, Theme.CONTROL_INSET)
                .padding(.top, Theme.CONTROL_INSET)
                .padding(.bottom, Theme.SPACE.s)

                HStack(spacing: Theme.SPACE.m)
                {
                    IconButton(symbol: "plus", help: "Add a PDF, a Word file, text\(state.pictureRefusal == nil ? ", code or pictures" : " or code"). You can also paste files or drag them here.",
                               size: .top) { state.chooseFiles(.any) }
                    .disabled(!usable)
                    .popover(isPresented: $explaining, arrowEdge: .top) { VisionHelp() }
                    //A narrow column drops the hint, then words, then the counts
                    let (thinks, vision) = (state.canSwitchThinking, state.vision)
                    ViewThatFits(in: .horizontal)
                    {
                        accessories(.whole, thinks: thinks, vision: vision, counts: .whole)
                        accessories(.whole, thinks: thinks, vision: vision, counts: .short)
                        accessories(.symbol, thinks: thinks, vision: vision, counts: .short)
                        accessories(.symbol, thinks: thinks, vision: vision, counts: nil)
                    }
                    if state.isGenerating
                    {
                        SendButton(stopping: true) { state.stopGenerating() }
                    }
                    else
                    {
                        SendButton { state.submit() }.disabled(!state.canSubmit)
                    }
                }
                .padding(.leading, Theme.SPACE.m)
                .padding(.trailing, Theme.SPACE.m)
                .frame(height: SendButton.SIDE)
                .padding(.bottom, Theme.SPACE.m)
            }
            .fieldBox(focused: dropping || focused, strong: true, padding: 0, radius: Theme.RADIUS_COMPOSER)
            Text("Models can get things wrong. Check anything important.").font(Theme.caption).foregroundStyle(Theme.tertiary)
        }
        .frame(maxWidth: Theme.COLUMN_WIDTH)
        .padding(.horizontal, Theme.SPACE.xxl)
        .padding(.top, Theme.SPACE.m)
        .padding(.bottom, Theme.CONTROL_INSET)
        .frame(maxWidth: .infinity)
    }

    private var prompt: String
    {
        let word = state.current?.messages.isEmpty == false ? "Reply to" : "Message"
        if let loaded = state.loadedModel { return "\(word) \(state.name(of: loaded))" }
        if let loading = state.loadingModel { return "\(word) \(state.name(of: loading)). You can send it while the model opens." }
        if !usable { return state.engine == nil ? "An engine is needed first" : "Download a model to start" }
        return state.modelToLoad.map { "\(word) \(state.name(of: $0)). Sending opens it first." } ?? "Write a message, then choose a model"
    }

    //The message stays in the box while its model opens
    private var waitingStrip: some View
    {
        let name = (state.loadingModel ?? state.modelToLoad).map { state.name(of: $0) } ?? "the model"
        let chat = state.waiting.message?.chat
        let elsewhere = chat == state.currentID ? nil : state.conversations.first { $0.id == chat }?.title
        if state.checkingDocuments { return NoticeStrip(text: "Counting how much there is to read.", colour: Theme.accent, symbol: "clock", block: true) { dontSend } }
        return NoticeStrip(text: "Your message will be sent \(elsewhere.map { "in \"\($0)\" " } ?? "")when \(name) is ready.",
                           colour: Theme.accent, symbol: "clock", block: true)
        {
            dontSend
        }
    }

    private var dontSend: some View
    {
        Button("Don't send") { state.settleWaiting(.stopped) }.buttonStyle(StandardButtonStyle(small: true))
            .help("Leaves the message in the box.\(state.isLoading ? " The model goes on opening." : "")")
    }

    private func accessories(_ abilities: AbilityLabel.Size, thinks: Bool, vision: VisionState, counts: AbilityLabel.Size?) -> some View
    {
        HStack(spacing: Theme.SPACE.xs)
        {
            if thinks
            {
                let on = state.current?.thinkingOff != true
                if let levels = state.thinkingLevels
                {
                    ThinkingMenu(levels: levels)
                    {
                        ComposerPill(text: state.current?.thinkingLevel != nil && on ? "Think first: \(state.thinkingLevelName?.lowercased() ?? "on")" : "Think first", symbol: "lightbulb", tone: on ? .blue : .off, size: abilities,
                                     help: ThinkingHelp.TEXT)
                    }
                    .fixedSize()
                }
                else
                {
                    ComposerPill(text: "Think first", symbol: "lightbulb", tone: on ? .blue : .off, size: abilities,
                                 help: on ? "The model thinks before it answers. Click to have it answer at once, in this chat only."
                                          : "The model answers without thinking first, in this chat only. Click to let it think.")
                    {
                        if state.current == nil { state.newConversation() }
                        state.setThinking(!on)
                    }
                    .accessibilityAddTraits(on ? .isSelected : [])
                }
            }
            switch vision
            {
            case .none, .ready: EmptyView()
            default: ComposerPill(text: "Pictures are off", symbol: "eye.slash", tone: .dimmed, size: abilities, help: state.pictureRefusal ?? "") { explaining = true }
            }
            if state.jsonOnly { JSONOnlyLabel(size: abilities) }
            let tools = state.toolsSent.isEmpty ? 0 : state.toolsOn //Tools are not sent when the reply is JSON only
            let skills = state.skillsSent.count
            if let counts, tools > 0
            {
                ComposerPill(text: "\(tools) tool\(tools == 1 ? "" : "s")", symbol: Screen.tools.symbol, tone: .plain, short: "\(tools)", size: counts,
                             help: "\(tools) tool\(tools == 1 ? "" : "s") the model can use. Click to choose them.") { state.screen = .tools }
            }
            if let counts, skills > 0
            {
                ComposerPill(text: "\(skills) skill\(skills == 1 ? "" : "s")", symbol: Screen.skills.symbol, tone: .plain, short: "\(skills)", size: counts,
                             help: "The name\(skills == 1 ? "" : "s") of \(skills) skill\(skills == 1 ? "" : "s") sent with each message. Click to choose them.") { state.screen = .skills }
            }
            Spacer(minLength: Theme.SPACE.s)
            LiveContextMeter(live: state.live.figures).fixedSize()
        }
    }

    //Up in an empty field edits your last message
    private func editLast()
    {
        guard state.loadedModel != nil, !state.isGenerating, let last = state.current?.messages.last(where: { $0.role == .user }) else { return }
        state.editingMessageID = last.id
    }
}

struct ComposerPill: View
{
    static let HEIGHT: CGFloat = 28

    var text: String
    var symbol: String
    var tone: AbilityLabel.Tone
    var short: String? = nil
    var size: AbilityLabel.Size = .whole
    var help: String
    var action: (() -> Void)? = nil
    @State private var hovering = false
    @FocusState private var focused: Bool

    var body: some View
    {
        if let action
        {
            Button(action: action) { label }
                .buttonStyle(.plain)
                .focused($focused)
                .focusEffectDisabled()
                .overlay(FocusRing(shown: focused, radius: ComposerPill.HEIGHT / 2))
                .help(help)
                .accessibilityLabel(text)
        }
        else { label.help(help).accessibilityElement(children: .ignore).accessibilityLabel(text) }
    }

    private var label: some View
    {
        let filled = tone == .blue || tone == .amber
        return HStack(spacing: Theme.SPACE.s)
        {
            Image(systemName: symbol).font(.system(size: Theme.ICON.row))
            if size != .symbol { Text(size == .short ? short ?? text : text).font(Theme.label).lineLimit(1) }
        }
        .foregroundStyle(hovering && !filled ? Theme.text : tone.words)
        .padding(.horizontal, size == .symbol ? Theme.SPACE.m : 11)
        .frame(height: ComposerPill.HEIGHT)
        .background(filled ? tone.fill : hovering ? Theme.hover : .clear, in: Capsule())
        .contentShape(Capsule())
        .onHover { hovering = $0 }
        .fixedSize()
    }
}

//AppKit's text view, so Return and Escape are handled here and input methods still work
final class ComposerTextView: NSTextView
{
    var lastModifiers: NSEvent.ModifierFlags = []
    var focusChanged: ((Bool) -> Void)?
    var placed: (() -> Void)?
    var takesKeys: () -> Bool = { true }
    var takePictures: (([PictureSource]) -> Void)?
    var pictureOver: ((Bool) -> Void)? //A drag with pictures came over the text or left it

    //A plain text view refuses pictures and greys out Paste
    override func paste(_ sender: Any?)
    {
        let pictures = PicturePasteboard.pictures(.general)
        if pictures.isEmpty { super.paste(sender) } else { takePictures?(pictures) }
    }

    override func validateUserInterfaceItem(_ item: any NSValidatedUserInterfaceItem) -> Bool
    {
        if item.action == #selector(paste(_:)), isEditable, PicturePasteboard.hasPictures(.general) { return true }
        return super.validateUserInterfaceItem(item)
    }

    //A text view would paste a dropped file's path
    override var acceptableDragTypes: [NSPasteboard.PasteboardType] { super.acceptableDragTypes + PicturePasteboard.TYPES + [.fileURL] }

    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation
    {
        guard PicturePasteboard.hasPictures(sender.draggingPasteboard) else { return super.draggingEntered(sender) }
        pictureOver?(true)
        return .copy
    }

    override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation
    {
        PicturePasteboard.hasPictures(sender.draggingPasteboard) ? .copy : super.draggingUpdated(sender)
    }

    override func draggingExited(_ sender: (any NSDraggingInfo)?)
    {
        pictureOver?(false)
        super.draggingExited(sender)
    }

    override func prepareForDragOperation(_ sender: any NSDraggingInfo) -> Bool
    {
        PicturePasteboard.hasPictures(sender.draggingPasteboard) || super.prepareForDragOperation(sender)
    }

    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool
    {
        let pictures = PicturePasteboard.pictures(sender.draggingPasteboard)
        guard !pictures.isEmpty else { return super.performDragOperation(sender) }
        pictureOver?(false)
        takePictures?(pictures)
        return true
    }

    override func concludeDragOperation(_ sender: (any NSDraggingInfo)?)
    {
        if let sender, PicturePasteboard.hasPictures(sender.draggingPasteboard) { return }
        super.concludeDragOperation(sender)
    }

    override func keyDown(with event: NSEvent)
    {
        lastModifiers = event.modifierFlags
        super.keyDown(with: event)
    }

    override func becomeFirstResponder() -> Bool
    {
        let became = super.becomeFirstResponder()
        if became { focusChanged?(true) }
        return became
    }

    override func resignFirstResponder() -> Bool
    {
        let resigned = super.resignFirstResponder()
        if resigned { focusChanged?(false) }
        return resigned
    }

    override func viewDidMoveToWindow()
    {
        super.viewDidMoveToWindow()
        DispatchQueue.main.async
        { [weak self] in
            guard let self, let window = self.window else { return }
            if self.takesKeys() { window.makeFirstResponder(self) }
            self.placed?() //The width is only known now, so measure the text that was kept
        }
    }
}

struct ComposerField: NSViewRepresentable
{
    static let MIN_HEIGHT: CGFloat = 24 //One line
    static let MAX_HEIGHT: CGFloat = 170 //Nine lines, then it scrolls

    @Binding var text: String
    @Binding var height: CGFloat
    @Binding var focused: Bool
    var enabled = true
    var submit: () -> Void
    var escape: () -> Void
    var editLast: () -> Void
    var pictures: ([PictureSource]) -> Void
    var dragging: (Bool) -> Void
    var takesKeys: () -> Bool //Whether it takes the cursor when it appears

    func makeCoordinator() -> Coordinator
    {
        Coordinator(self)
    }

    func makeNSView(context: Context) -> NSScrollView
    {
        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .noBorder

        let view = ComposerTextView()
        view.delegate = context.coordinator
        view.isRichText = false
        view.allowsUndo = true
        view.drawsBackground = false
        view.font = NSFont.systemFont(ofSize: 14)
        view.textColor = NSColor(Theme.text)
        view.insertionPointColor = NSColor(Theme.accent)
        view.textContainerInset = NSSize(width: 0, height: 2)
        //Code is pasted here, so turn off autocorrect
        view.isAutomaticQuoteSubstitutionEnabled = false
        view.isAutomaticDashSubstitutionEnabled = false
        view.isAutomaticTextReplacementEnabled = false
        view.isAutomaticSpellingCorrectionEnabled = false
        view.isVerticallyResizable = true
        view.isHorizontallyResizable = false
        view.autoresizingMask = [.width]
        view.textContainer?.widthTracksTextView = true
        view.minSize = NSSize(width: 0, height: ComposerField.MIN_HEIGHT)
        view.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        view.focusChanged =
        { [weak coordinator = context.coordinator] isFocused in
            DispatchQueue.main.async { coordinator?.parent.focused = isFocused }
        }
        view.placed = { [weak coordinator = context.coordinator] in coordinator?.measure() }
        view.takesKeys = { [weak coordinator = context.coordinator] in coordinator?.parent.takesKeys() ?? true }
        view.takePictures = { [weak coordinator = context.coordinator] sources in coordinator?.parent.pictures(sources) }
        view.pictureOver = { [weak coordinator = context.coordinator] over in coordinator?.parent.dragging(over) }
        view.setAccessibilityLabel("Message")
        scroll.documentView = view
        context.coordinator.textView = view
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context)
    {
        context.coordinator.parent = self
        guard let view = context.coordinator.textView else { return }
        if view.isEditable != enabled
        {
            view.isEditable = enabled
            view.isSelectable = enabled
        }
        if view.string != text
        {
            view.string = text
            context.coordinator.measure()
        }
    }

    final class Coordinator: NSObject, NSTextViewDelegate
    {
        var parent: ComposerField
        weak var textView: ComposerTextView?

        init(_ parent: ComposerField)
        {
            self.parent = parent
        }

        func textDidChange(_ notification: Notification)
        {
            guard let textView else { return }
            parent.text = textView.string
            measure()
        }

        func measure()
        {
            guard let textView, let container = textView.textContainer, let manager = textView.layoutManager else { return }
            manager.ensureLayout(for: container)
            let used = manager.usedRect(for: container).height + textView.textContainerInset.height * 2
            let wanted = min(max(used.rounded(.up), ComposerField.MIN_HEIGHT), ComposerField.MAX_HEIGHT)
            if abs(wanted - parent.height) > 0.5
            {
                DispatchQueue.main.async { [weak self] in self?.parent.height = wanted }
            }
        }

        func textView(_ textView: NSTextView, doCommandBy selector: Selector) -> Bool
        {
            if selector == #selector(NSResponder.insertNewline(_:))
            {
                if textView.hasMarkedText() { return false } //Return is choosing a word in an input method, not sending
                let modifiers = (textView as? ComposerTextView)?.lastModifiers ?? []
                if modifiers.contains(.shift) || modifiers.contains(.option)
                {
                    textView.insertNewlineIgnoringFieldEditor(nil)
                    return true
                }
                parent.submit()
                return true
            }
            if selector == #selector(NSResponder.cancelOperation(_:))
            {
                parent.escape()
                return true
            }
            if selector == #selector(NSResponder.moveUp(_:)), textView.string.isEmpty
            {
                parent.editLast()
                return true
            }
            return false
        }
    }
}
