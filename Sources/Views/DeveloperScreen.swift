import SwiftUI

struct DeveloperScreen: View
{
    @EnvironmentObject var state: AppState

    private static let LOG_HEIGHT: CGFloat = 380

    var body: some View
    {
        Page(title: "Engine and log", detail: "The engine is the program inside Localise that runs a model.", back: PageBack("Settings") { state.screen = .settings })
        {
            if let problem = state.settingsProblem { PageNote(text: problem) }
            PageSection(title: "Engine")
            {
                engine.padding(.top, Theme.SPACE.m)
                EngineNow()
                Button("Look for engines again") { state.refreshEngines() }.buttonStyle(StandardButtonStyle(large: true)).padding(.top, Theme.SPACE.l)
            }
            EngineLogView(log: state.logLines)
                .frame(height: Self.LOG_HEIGHT)
                .background(Theme.sidebar)
                .clipShape(RoundedRectangle(cornerRadius: Theme.RADIUS, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: Theme.RADIUS, style: .continuous).strokeBorder(Theme.line, lineWidth: 1))
                .padding(.top, 28)
        }
    }

    //40 characters from the system's secure random source
    static func randomKey() -> String
    {
        let letters = Array("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789")
        var generator = SystemRandomNumberGenerator()
        return "pk-" + String((0..<40).map { _ in letters.randomElement(using: &generator)! })
    }

    @ViewBuilder
    private var engine: some View
    {
        //The open model may be using a different engine
        if let engine = state.engineInUse
        {
            DetailRow("Name", engine.id, code: true).help(engine.manifest.notes ?? "")
            if let main = state.engine, main.id != engine.id
            {
                PageText("Runs the open model. The engine for everything else is \(main.id).", small: true).padding(.vertical, Theme.SPACE.xs)
            }
            DetailRow("Backend", engine.manifest.backend, code: true)
            DetailRow("llama.cpp", [engine.manifest.llamaCppVersion, engine.manifest.llamaCppRelease].compactMap { $0 }.joined(separator: ", ").ifEmpty("unknown"), code: true)
            HStack(alignment: .top, spacing: Theme.SPACE.m)
            {
                DetailRow("Program", engine.serverURL.path, code: true)
                IconButton(symbol: "folder", help: "Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([engine.serverURL]) }
            }
            DetailRow("Graphics memory", graphicsText).help(graphicsHelp)
            DetailRow("Threads", "\(state.settings.threads ?? engine.manifest.threads ?? EngineTuning.fastCores())", code: true)
                .help("Processor threads the engine is started with: this Mac's fast cores unless the engine or the settings say otherwise.")
            if !engine.defaultArgs.isEmpty { DetailRow("Extra arguments", engine.defaultArgs.joined(separator: " "), code: true) }
            if let started = state.loadedModel?.options
            {
                let line = EngineArguments.commandLine(engine: engine, arguments: EngineArguments.build(engine: engine, options: started, capabilities: state.capabilitiesInUse))
                HStack(alignment: .top, spacing: Theme.SPACE.m)
                {
                    DetailRow("Started with", line, code: true)
                    IconButton(symbol: "doc.on.doc", help: "Copy the command line") { Clipboard.copy(line) }
                }
            }
            if let failure = state.capabilitiesInUse.failure { PageText(failure, colour: Theme.bad, small: true).textSelection(.enabled).padding(.top, Theme.SPACE.xs) }
        }
        else
        {
            PageText("No engine for this Mac (\(SetupStep.processorName(EngineCatalogue.currentArch))).", colour: Theme.warn)
            PageText("Put an engine folder with an engine.json in:").padding(.top, Theme.SPACE.s)
            Text(AppInfo.enginesFolder.path).font(Theme.code).foregroundStyle(Theme.text).textSelection(.enabled).fixedSize(horizontal: false, vertical: true).padding(.top, Theme.SPACE.xs)
            if !state.engines.isEmpty
            {
                PageText(EngineCatalogue.whyNone(among: state.engines), colour: Theme.tertiary, small: true).textSelection(.enabled).padding(.top, Theme.SPACE.s)
            }
        }
    }

    private var graphicsText: String
    {
        let budget = state.budgetInUse
        if budget.processorOnly { return "None: processor only" }
        if budget.unified { return "Shared · \(ByteText.string(budget.gpuBytes)) for a model" }
        return PlainWords.part(budget.gpuBytes, of: budget.cardBytes)
    }

    private var graphicsHelp: String
    {
        let budget = state.budgetInUse
        if budget.processorOnly { return "This engine does not use a graphics card, so models run on the processor." }
        let name = budget.cardName.isEmpty ? "The graphics chip" : budget.cardName
        if budget.unified { return "\(name) shares this Mac's memory. Up to \(ByteText.string(budget.gpuBytes)) is planned for a model." }
        return "\(name) has \(PlainWords.mac(budget.cardBytes)). \(ByteText.string(budget.gpuBytes)) is planned for a model and the rest is kept free for the screen."
    }

    static func colour(of line: String) -> Color
    {
        let lowered = line.lowercased()
        if lowered.contains("error") || lowered.contains("failed") { return Theme.bad }
        if lowered.contains("warn") { return Theme.warn }
        return Theme.secondary
    }
}

//Its own view, so new lines do not redraw anything else
private struct EngineLogView: View
{
    @ObservedObject var log: EngineLogLines
    @State private var follow = true

    var body: some View
    {
        let lines = log.lines
        return VStack(spacing: 0)
        {
            SubHeader(inset: Theme.SPACE.l)
            {
                Text("What it says").font(Theme.heading)
                Text(lineCount(lines.count)).font(Theme.figure).foregroundStyle(Theme.tertiary)
            }
            trailing:
            {
                Button("Copy") { Clipboard.copy(lines.joined(separator: "\n")) }
                    .buttonStyle(StandardButtonStyle(small: true))
                    .disabled(lines.isEmpty)
                Toggle("Follow", isOn: $follow).toggleStyle(.checkbox).controlSize(.small).font(Theme.label)
                    .help("Keep the newest line in view")
            }
            ScrollViewReader
            { proxy in
                ScrollView
                {
                    LazyVStack(alignment: .leading, spacing: 3)
                    {
                        if lines.isEmpty
                        {
                            Text("The engine's output appears here when a model opens.").font(Theme.figure).foregroundStyle(Theme.tertiary)
                        }
                        ForEach(Array(lines.enumerated()), id: \.offset)
                        { _, line in
                            Text(line)
                                .font(Theme.figure)
                                .foregroundStyle(DeveloperScreen.colour(of: line))
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        Color.clear.frame(height: 1).id("end")
                    }
                    .padding(Theme.SPACE.l)
                }
                .background(Theme.sidebar)
                //Scrolling up stops following, reaching the bottom starts it again
                .onScrollPhaseChange
                { old, new, context in
                    guard new == .idle, old != .idle, old != .animating else { return }
                    let geometry = context.geometry
                    follow = geometry.contentOffset.y + geometry.containerSize.height >= geometry.contentSize.height - 24
                }
                .onChange(of: lines.count) { if follow { proxy.scrollTo("end", anchor: .bottom) } }
                .onChange(of: follow) { if follow { proxy.scrollTo("end", anchor: .bottom) } }
                .onAppear { proxy.scrollTo("end", anchor: .bottom) }
            }
        }
    }

    private func lineCount(_ count: Int) -> String
    {
        if count >= AppState.LOG_LINES_SHOWN { return "last \(Figures.count(count)) lines" }
        return count == 1 ? "1 line" : "\(Figures.count(count)) lines"
    }
}

private extension String
{
    func ifEmpty(_ other: String) -> String
    {
        isEmpty ? other : self
    }
}
