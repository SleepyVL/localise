import SwiftUI
import AppKit

extension SamplingKey
{
    var title: String
    {
        switch self
        {
        case .temperature: return "Temperature"
        case .topP: return "Top-p"
        case .topK: return "Top-k"
        case .minP: return "Min-p"
        case .repeatPenalty: return "Repeat penalty"
        }
    }

    //What llama.cpp uses when the model's own value is not known
    var resting: Double
    {
        switch self
        {
        case .temperature: return 0.8
        case .topP: return 0.95
        case .topK: return 40
        case .minP: return 0.05
        case .repeatPenalty: return 1
        }
    }

    var meaning: String
    {
        switch self
        {
        case .temperature: return "How freely it picks. 0 always takes the likeliest word."
        case .topP: return "Picks only from the likeliest words that together make up this share. 1 is off."
        case .topK: return "Picks only from this many of the likeliest words. 0 is off."
        case .minP: return "Leaves out words less likely than this share of the likeliest one. 0 is off."
        case .repeatPenalty: return "Over 1 makes words it has just used less likely, and under 1 more likely. 1 is off. Too much spoils code and lists."
        }
    }

    func figure(_ value: Double) -> String
    {
        switch self
        {
        case .topK: return value < 1 ? "Off" : Figures.count(Int(value))
        case .minP where value < 0.005: return "Off"
        case .repeatPenalty where abs(value - 1) < 0.005: return "Off"
        default: return String(format: "%.2f", value)
        }
    }

    //Gives small numbers most of the slider, because top-k is usually 10 to 40
    func place(of value: Double) -> Double
    {
        let share = (value - range.lowerBound) / (range.upperBound - range.lowerBound)
        return min(max(self == .topK ? cbrt(share) : share, 0), 1)
    }

    func value(at place: Double) -> Double
    {
        let share = self == .topK ? place * place * place : place
        let value = range.lowerBound + share * (range.upperBound - range.lowerBound)
        let steps: Double = self == .topK ? 1 : self == .temperature || self == .topP ? 20 : 100
        return (value * steps).rounded() / steps
    }
}

//A value is only sent once it has been chosen, until then the model's own applies
struct SamplingSettingsView: View
{
    @EnvironmentObject var state: AppState
    var model: LocalModel

    var body: some View
    {
        let chosen = state.samplingToReset(for: model.id)
        let ofChat = state.current?.sampling.map { $0 != SamplingSettings() } ?? false
        VStack(alignment: .leading, spacing: 0)
        {
            SectionHeader(title: "Sampling")
            {
                if !chosen.isEmpty
                {
                    Button("Reset") { for key in chosen { state.setSampling(key, nil, for: model.id) } }
                        .buttonStyle(BareButtonStyle(colour: Theme.accent))
                        .help(ofChat ? "Take away this chat's own values, so that the choices for the model apply" : "Go back to the model's own values")
                }
            }
            ForEach(SamplingKey.allCases) { SamplingSlider(key: $0, modelID: model.id) }
        }
        .task(id: state.loadedModel?.modelID) { await state.refreshSamplingDefaults() }
    }
}

struct SamplingSlider: View
{
    @EnvironmentObject var state: AppState
    var key: SamplingKey
    var modelID: String

    var body: some View
    {
        let (found, source) = state.samplingInEffect(key, for: modelID)
        let value = found ?? key.resting
        let words = found.map(key.figure) ?? "Default"
        VStack(spacing: 0)
        {
            KeyValueRow(label: key.title, height: Theme.VALUE_ROW)
            {
                if source == .chat { Text("this chat").font(Theme.caption).foregroundStyle(Theme.tertiary) }
                Text(words).font(Theme.figure).foregroundStyle(source == .chat || source == .model ? Theme.text : Theme.tertiary)
            }
            Slider(value: Binding(get: { key.place(of: value) }, set: { state.setSampling(key, key.value(at: $0), for: modelID) }), in: 0...1)
                .controlSize(.mini)
                .accessibilityLabel(key.title)
                .accessibilityValue(words)
        }
        .padding(.bottom, Theme.SPACE.xs)
        .help(key.meaning + " " + origin(source))
    }

    private func origin(_ source: SamplingSource) -> String
    {
        switch source
        {
        case .chat: return "This chat has its own value, sent with each message here. Moving it changes this chat only."
        case .model: return "Chosen for this model, and sent with each message."
        case .app: return "The default from Settings, sent with each message."
        case .file: return "The model's own value. Nothing is sent, so the model file and the engine decide it."
        case .unknown: return "Nothing is sent, so the model file and the engine decide it."
        }
    }
}

struct ReplyFormatControl: View
{
    static let HELP = "The engine holds every reply in this chat to JSON. Most models are not told so, which makes it worth saying in your message what you want in it."
    static let TOOLS_OFF = "The engine cannot use tools and keep to JSON at the same time, so this chat has no tools or skills while JSON only is on."

    @EnvironmentObject var state: AppState
    @State private var focused = false

    var body: some View
    {
        VStack(alignment: .leading, spacing: 0)
        {
            SectionHeader(title: "Reply format")
            KeyValueRow(label: "JSON only")
            {
                Text(state.jsonOnly ? "On" : "Off").font(Theme.figure).foregroundStyle(state.jsonOnly ? Theme.text : Theme.tertiary)
                MiniSwitch(isOn: Binding(get: { state.jsonOnly }, set: { state.setJSONOnly($0) }), help: "JSON only")
            }
            .help(ReplyFormatControl.HELP)
            if let format = state.current?.replyFormat
            {
                editor(format)
                if !state.activeTools.isEmpty || !state.enabledSkills.isEmpty
                {
                    Text(ReplyFormatControl.TOOLS_OFF)
                        .font(Theme.caption).foregroundStyle(Theme.warn).fixedSize(horizontal: false, vertical: true)
                        .padding(.top, Theme.SPACE.s)
                }
            }
        }
    }

    private func editor(_ format: ReplyFormat) -> some View
    {
        let text = format.schema ?? ""
        let check = state.schemaCheck(in: state.current)
        let problem = check?.problem
        let notKept = check?.notKept ?? []
        return VStack(alignment: .leading, spacing: Theme.SPACE.s)
        {
            CodeEditor(text: Binding(get: { text }, set: { state.setSchema($0) }), label: "JSON schema")
            { now in
                focused = now
                state.editingSchema = now
            }
            .frame(height: 120 - Theme.SPACE.xs * 2)
            .fieldBox(focused: focused, invalid: problem != nil && !focused, padding: Theme.SPACE.xs)
            .overlay(alignment: .topLeading)
            {
                if text.isEmpty
                {
                    Text("Schema (optional)").font(Theme.label).foregroundStyle(Theme.tertiary)
                        .padding(.leading, Theme.SPACE.xs + 5).padding(.top, Theme.SPACE.xs + 1)
                        .allowsHitTesting(false)
                }
            }
            .onDisappear { state.editingSchema = false }
            Group
            {
                if let problem
                {
                    Text(problem + " Nothing is sent until it is put right.").foregroundStyle(Theme.warn)
                }
                else if format.typedSchema == nil
                {
                    Text("Any JSON object. A JSON Schema here fixes its fields, in the order they are listed.").foregroundStyle(Theme.tertiary)
                }
                else if !notKept.isEmpty
                {
                    Text("Replies follow this schema, except for what the engine cannot hold them to: \(notKept.joined(separator: ", ")).").foregroundStyle(Theme.warn)
                }
                else
                {
                    Text("Replies follow this schema.").foregroundStyle(Theme.tertiary)
                }
            }
            .font(Theme.caption)
            .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.top, Theme.SPACE.xs)
    }
}

struct JSONOnlyLabel: View
{
    @EnvironmentObject var state: AppState
    var size: AbilityLabel.Size

    var body: some View
    {
        let problem = state.schemaProblem
        let left = !state.activeTools.isEmpty || !state.enabledSkills.isEmpty
        ComposerPill(text: "JSON only", symbol: "curlybraces", tone: problem == nil ? .blue : .amber, size: size,
                     help: (problem.map { "The schema cannot be used. \($0)" } ?? "Every reply in this chat is held to JSON.")
                        + (left ? " " + ReplyFormatControl.TOOLS_OFF : "") + " Click to switch it off.")
        {
            state.setJSONOnly(false)
        }
        .accessibilityAddTraits(.isSelected)
        if left { ComposerPill(text: "No tools", symbol: Screen.tools.symbol, tone: .dimmed, size: size, help: ReplyFormatControl.TOOLS_OFF) }
    }
}

//Only shown once the schema is no longer being typed
struct SchemaNotice: View
{
    @EnvironmentObject var state: AppState

    var body: some View
    {
        if !state.editingSchema, let problem = state.schemaProblem
        {
            NoticeStrip(text: "Nothing can be sent in this chat: its JSON schema cannot be used. \(problem)", colour: Theme.warn, symbol: "curlybraces", block: true)
            {
                Button("Turn off JSON only") { state.setJSONOnly(false) }.buttonStyle(StandardButtonStyle(small: true))
            }
        }
    }
}

//AppKit's editor, because SwiftUI's turns straight quotes into curly ones and breaks JSON
struct CodeEditor: NSViewRepresentable
{
    @Binding var text: String
    var label: String
    var focusChanged: (Bool) -> Void

    final class CodeView: NSTextView
    {
        var focusChanged: ((Bool) -> Void)?

        override func becomeFirstResponder() -> Bool
        {
            let became = super.becomeFirstResponder()
            if became { DispatchQueue.main.async { [weak self] in self?.focusChanged?(true) } }
            return became
        }

        override func resignFirstResponder() -> Bool
        {
            let resigned = super.resignFirstResponder()
            if resigned { DispatchQueue.main.async { [weak self] in self?.focusChanged?(false) } }
            return resigned
        }
    }

    final class Coordinator: NSObject, NSTextViewDelegate
    {
        var parent: CodeEditor

        init(_ parent: CodeEditor) { self.parent = parent }

        func textDidChange(_ notification: Notification)
        {
            if let view = notification.object as? NSTextView { parent.text = view.string }
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView
    {
        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .noBorder
        let view = CodeView()
        view.delegate = context.coordinator
        view.isRichText = false
        view.allowsUndo = true
        view.drawsBackground = false
        view.font = NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)
        view.textColor = NSColor(Theme.text)
        view.insertionPointColor = NSColor(Theme.accent)
        view.isAutomaticQuoteSubstitutionEnabled = false
        view.isAutomaticDashSubstitutionEnabled = false
        view.isAutomaticTextReplacementEnabled = false
        view.isAutomaticSpellingCorrectionEnabled = false
        view.isContinuousSpellCheckingEnabled = false
        view.isVerticallyResizable = true
        view.isHorizontallyResizable = false
        view.autoresizingMask = [.width]
        view.textContainer?.widthTracksTextView = true
        view.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        view.setAccessibilityLabel(label)
        view.string = text
        scroll.documentView = view
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context)
    {
        context.coordinator.parent = self
        guard let view = scroll.documentView as? CodeView else { return }
        view.focusChanged = focusChanged
        //The schema was replaced, so clear undo or it would bring back another chat's text
        if view.string != text
        {
            view.string = text
            view.undoManager?.removeAllActions(withTarget: view)
        }
    }
}
