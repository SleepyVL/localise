import SwiftUI

struct Inspector: View
{
    private static let ADVANCED = "advanced"

    @EnvironmentObject var state: AppState

    var body: some View
    {
        let open = state.settings.showAdvanced
        ScrollViewReader
        { proxy in
            ScrollView
            {
                VStack(alignment: .leading, spacing: 0)
                {
                    HStack
                    {
                        Text("Chat settings").font(.system(size: 14, weight: .bold)).foregroundStyle(Theme.text).accessibilityAddTraits(.isHeader)
                        Spacer(minLength: Theme.SPACE.m)
                        IconButton(symbol: "xmark", help: "Close the chat settings", size: .header) { state.togglePanel(.inspector) }
                    }
                    .padding(.trailing, -Theme.SPACE.s) //Lines up the cross with the edge, not its box
                    StyleSetting()
                    ThinkFirstSetting()
                    if let model = state.selectedModel, model.info != nil { MemorySetting(model: model) }
                    InstructionsSetting()
                    AdvancedButton(open: open) { state.settings.showAdvanced.toggle() }.id(Inspector.ADVANCED)
                    if open { AdvancedSettings() }
                }
                .padding(.horizontal, Theme.SPACE.xl)
                .padding(.top, 14)
                .padding(.bottom, 30)
            }
            .background(Theme.sidebar)
            .onChange(of: state.wantsPresets, initial: true)
            {
                guard state.wantsPresets else { return }
                Task
                { @MainActor in
                    try? await Task.sleep(nanoseconds: 60_000_000) //Waits for the panel to be laid out before scrolling
                    proxy.scrollTo(Inspector.ADVANCED, anchor: .top)
                    state.wantsPresets = false
                }
            }
        }
    }
}

struct PlainSetting<Control: View>: View
{
    var title: String
    var detail: String
    @ViewBuilder var control: Control

    var body: some View
    {
        VStack(alignment: .leading, spacing: 0)
        {
            SettingWords(title: title, detail: detail)
            control
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, Theme.SPACE.l)
        .overlay(alignment: .bottom) { Hairline() }
    }
}

struct SettingWords: View
{
    var title: String
    var detail: String

    var body: some View
    {
        VStack(alignment: .leading, spacing: Theme.SPACE.xxs)
        {
            Text(title).font(Theme.heading).foregroundStyle(Theme.text)
            Text(detail).font(Theme.label).foregroundStyle(Theme.tertiary).fixedSize(horizontal: false, vertical: true)
        }
    }
}

//None is chosen when the setting is something else
struct ChoiceRow<Choice: Identifiable & Equatable>: View
{
    var label: String
    var choices: [Choice]
    var chosen: Choice?
    var name: (Choice) -> String
    var help: (Choice) -> String = { _ in "" }
    var offered: (Choice) -> Bool = { _ in true }
    var choose: (Choice) -> Void

    var body: some View
    {
        let shape = RoundedRectangle(cornerRadius: Theme.SPACE.m, style: .continuous)
        HStack(spacing: 0)
        {
            ForEach(choices)
            { choice in
                Button { choose(choice) } label: { Text(name(choice)) }
                    .buttonStyle(ChoiceButtonStyle(chosen: choice == chosen))
                    .focusEffectDisabled()
                    .disabled(!offered(choice))
                    .help(help(choice))
                    .accessibilityLabel("\(label): \(name(choice))")
                    .accessibilityAddTraits(choice == chosen ? .isSelected : [])
            }
        }
        .padding(Theme.SPACE.xxs)
        .background(Theme.window, in: shape)
        .overlay(shape.strokeBorder(Theme.line, lineWidth: 1))
        .padding(.top, Theme.SPACE.m)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(label)
    }
}

private struct ChoiceButtonStyle: ButtonStyle
{
    var chosen: Bool

    func makeBody(configuration: Configuration) -> some View { ChoiceBox(configuration: configuration, chosen: chosen) }
}

private struct ChoiceBox: View
{
    let configuration: ButtonStyleConfiguration
    var chosen: Bool
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.isFocused) private var isFocused
    @State private var hovering = false

    var body: some View
    {
        let shape = RoundedRectangle(cornerRadius: Theme.RADIUS, style: .continuous)
        configuration.label
            .font(chosen ? .system(size: 12, weight: .semibold) : Theme.label)
            .foregroundStyle(!isEnabled ? Theme.disabled : chosen || hovering ? Theme.text : Theme.secondary)
            .lineLimit(1)
            .frame(maxWidth: .infinity)
            .frame(height: Theme.CONTROL)
            .background(chosen || configuration.isPressed ? Theme.selected : .clear, in: shape)
            .overlay(FocusRing(shown: isFocused && isEnabled))
            .contentShape(shape)
            .onHover { hovering = $0 }
    }
}

private struct SettingNote: View
{
    var text: String
    var colour = Theme.secondary

    var body: some View
    {
        Text(text).font(Theme.label).foregroundStyle(colour).fixedSize(horizontal: false, vertical: true).padding(.top, Theme.SPACE.m)
    }
}

struct StyleSetting: View
{
    @EnvironmentObject var state: AppState

    var body: some View
    {
        let style = state.replyStyle
        PlainSetting(title: "Style", detail: "How freely it words things. Model's own is the setting its makers suggest.")
        {
            ChoiceRow(label: "Style", choices: ReplyStyle.allCases, chosen: style, name: { $0.name }, help: help,
                      offered: { $0 != .own || state.modelDecidesStyle || state.current?.sampling?.temperature != nil }) { state.setStyle($0) }
            note
        }
    }

    private var source: SamplingSource { state.samplingInEffect(.temperature, for: state.selectedModel?.id ?? "").source }

    private func help(_ style: ReplyStyle) -> String
    {
        switch style
        {
        case .own:
            if state.modelDecidesStyle { return "Nothing is sent, so the model file decides" }
            if source == .chat { return "Takes away this chat's own choice, and the temperature set elsewhere counts again" }
            return "Not for one chat while a temperature is set \(source == .app ? "in Settings" : "for the model")"
        case .exact: return "Keeps to the likeliest words\(reach(style)). Good for facts, code and sums. Temperature \(ReplyStyle.EXACT_TEMPERATURE.formatted())."
        case .creative: return "Takes more chances with words\(reach(style)). Good for stories and ideas. Temperature \(ReplyStyle.CREATIVE_TEMPERATURE.formatted())."
        }
    }

    //Says when a style came from the model or Settings and not from this chat
    private func reach(_ style: ReplyStyle) -> String
    {
        guard style == state.replyStyle else { return ", in this chat only" }
        return source == .app ? ", as Settings has it for every chat" : source == .model ? ", as set for every chat with this model" : ", in this chat only"
    }

    private var note: some View
    {
        let (value, source) = state.samplingInEffect(.temperature, for: state.selectedModel?.id ?? "")
        let figure = SamplingKey.temperature.figure(value ?? 0)
        return VStack(alignment: .leading, spacing: Theme.SPACE.xs)
        {
            switch source
            {
            case .app:
                SettingNote(text: "The temperature is \(figure), which Settings gives every chat.")
                Button("Change it in Settings") { state.screen = .settings }.buttonStyle(BareButtonStyle(colour: Theme.accent)).font(Theme.label)
            case .model:
                SettingNote(text: "The temperature is \(figure), set for every chat with this model.")
                Button("Clear it for this model") { state.selectedModel.map { state.setSampling(.temperature, nil, for: $0.id) } }
                    .buttonStyle(BareButtonStyle(colour: Theme.accent)).font(Theme.label)
                    .help("In every chat with this model, its makers' setting counts again")
            case .chat where state.replyStyle == nil: SettingNote(text: "Custom: this chat has a temperature of \(figure).")
            default: EmptyView()
            }
        }
    }
}

//Hidden when the model cannot be told whether to think
struct ThinkFirstSetting: View
{
    @EnvironmentObject var state: AppState

    var body: some View
    {
        if state.canSwitchThinking
        {
            HStack(spacing: Theme.SPACE.l)
            {
                SettingWords(title: "Think first", detail: "Slower, but better on hard questions.")
                Spacer(minLength: 0)
                Toggle("Think first", isOn: Binding(get: { state.current?.thinkingOff != true }, set:
                { on in
                    if state.current == nil { state.newConversation() }
                    state.setThinking(on)
                }))
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.small)
                .tint(Theme.accent)
            }
            .padding(.vertical, Theme.SPACE.l)
            .overlay(alignment: .bottom) { Hairline() }
            .help("For this chat only, from the next message on")
        }
    }
}

struct MemorySetting: View
{
    @EnvironmentObject var state: AppState
    var model: LocalModel

    var body: some View
    {
        if let lengths = state.memoryLengths(for: model)
        {
            let saved = state.modelSettings(model.id).contextLength
            let chosen = lengths.choice(for: saved)
            PlainSetting(title: "How much of the chat it remembers", detail: "More uses more memory and takes longer to start.")
            {
                ChoiceRow(label: "How much of the chat it remembers", choices: ChatMemory.allCases, chosen: chosen, name: { $0.name },
                          help: { help($0, lengths) }, offered: { lengths.offers($0) }) { state.setMemory($0, for: model) }
                if !lengths.offers(.long) { SettingNote(text: noLonger(lengths)) }
                if chosen == nil, let saved { SettingNote(text: "Custom: \(Figures.count(saved)) tokens, set under Advanced.") }
                //The model has to be opened again, so say it here as well
                if state.needsReload, state.loadedModel?.modelID == model.id
                {
                    HStack(alignment: .firstTextBaseline, spacing: Theme.SPACE.m)
                    {
                        SettingNote(text: "Counts once the model is opened again.", colour: Theme.warn)
                        Spacer(minLength: 0)
                        Button("Reopen") { state.begin(model) }.buttonStyle(StandardButtonStyle(small: true)).disabled(state.isGenerating)
                            .help("Close the model and open it with these settings")
                    }
                }
            }
        }
    }

    private func noLonger(_ lengths: ChatMemoryLengths) -> String
    {
        lengths.atLimit ? "Very long is off, for Normal is all this model can remember." : "Very long is off, for this Mac has no room for more with this model."
    }

    private func help(_ memory: ChatMemory, _ lengths: ChatMemoryLengths) -> String
    {
        guard lengths.offers(memory) else { return memory == .long ? noLonger(lengths) : "This model already remembers as little as it can" }
        return "\(Figures.count(lengths.length(memory) ?? lengths.normal)) tokens, in every chat with this model"
    }
}

struct InstructionsSetting: View
{
    @EnvironmentObject var state: AppState
    @FocusState private var focused: Bool

    var body: some View
    {
        let text = state.current?.systemPrompt ?? ""
        let shape = RoundedRectangle(cornerRadius: Theme.SPACE.m, style: .continuous)
        PlainSetting(title: "Instructions", detail: "Things it should always know or do.")
        {
            TextEditor(text: Binding(get: { text }, set: { state.setSystemPrompt($0) }))
                .accessibilityLabel("Instructions")
                .font(Theme.body)
                .scrollContentBackground(.hidden)
                .focused($focused)
                .padding(.horizontal, Theme.SPACE.xs)
                .padding(.vertical, Theme.SPACE.s)
                .frame(height: text.isEmpty ? 62 : 110)
                .background(Theme.window, in: shape)
                .overlay(shape.strokeBorder(focused ? Theme.accent : Theme.line, lineWidth: 1))
                .overlay(alignment: .topLeading)
                {
                    if text.isEmpty
                    {
                        Text("For example: use British spelling and keep it short").font(Theme.body).foregroundStyle(Theme.tertiary)
                            .padding(.horizontal, Theme.SPACE.xs + 5).padding(.vertical, Theme.SPACE.s)
                            .allowsHitTesting(false).accessibilityHidden(true)
                    }
                }
                .padding(.top, Theme.SPACE.m)
                .disabled(state.current == nil)
            if text.isEmpty, !state.userSystemPrompt.isEmpty { SettingNote(text: "While this is empty, the instructions from Settings are used.") }
        }
        .help("For this chat only. Also called a system prompt.")
    }
}

private struct AdvancedButton: View
{
    var open: Bool
    var action: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @FocusState private var focused: Bool

    var body: some View
    {
        Button(action: action)
        {
            HStack(spacing: Theme.SPACE.m)
            {
                Image(systemName: "chevron.right").font(.system(size: Theme.ICON.small, weight: .semibold)).foregroundStyle(Theme.secondary)
                    .rotationEffect(.degrees(open ? 90 : 0))
                    .animation(reduceMotion ? nil : Theme.QUICK, value: open)
                Text("Advanced").font(Theme.heading).foregroundStyle(Theme.text)
                Spacer(minLength: 0)
            }
            .padding(.top, 14)
            .padding(.bottom, Theme.SPACE.m)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focused($focused)
        .focusEffectDisabled()
        .overlay(FocusRing(shown: focused))
        .accessibilityValue(open ? "Open" : "Closed")
        .help(open ? "Fold these away" : "Presets, how the model runs, memory, sampling, limits and JSON only")
    }
}

struct AdvancedSettings: View
{
    @EnvironmentObject var state: AppState

    var body: some View
    {
        VStack(alignment: .leading, spacing: 0)
        {
            PresetSection()
            if let model = state.selectedModel
            {
                LoadSettings(model: model)
                SamplingSettingsView(model: model)
            }
            else
            {
                Text("Choose a model to see its settings.").font(Theme.caption).foregroundStyle(Theme.tertiary).padding(.top, Theme.SPACE.l)
            }
            ThinkingSwitch()
            ReplyFormatControl()
            InPlay()
        }
    }
}

struct LoadSettings: View
{
    static let PICKER_WIDTH: CGFloat = 136 //Leaves room for the longest label beside it

    @EnvironmentObject var state: AppState
    var model: LocalModel

    var body: some View
    {
        VStack(alignment: .leading, spacing: 0)
        {
            //First, because it changes the speed the most
            RunChoice(model: model)
            SectionHeader(title: "Memory", divided: !state.layouts(for: model).isEmpty)
            if model.info != nil
            {
                LoadMemory(model: model)
                SectionHeader(title: "Load")
                ContextSlider(model: model)
                LayersControl(model: model)
                DraftingControl(model: model)
                PicturesControl(model: model)
                ExpertPlacementControl(model: model)
                FlashAttentionControl(model: model)
                if state.needsReload && state.loadedModel?.modelID == model.id
                {
                    //Not primary, the model bar already has the window's one primary button
                    Button
                    {
                        state.begin(model)
                    }
                    label:
                    {
                        Text("Reopen to apply").frame(maxWidth: .infinity)
                    }
                    .buttonStyle(StandardButtonStyle())
                    .padding(.top, Theme.SPACE.m)
                    .help("These settings take effect when the model is opened again")
                }
            }
            else
            {
                Text("This file's header could not be read, so its memory needs are unknown.")
                    .font(Theme.caption).foregroundStyle(Theme.warn).fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

//Nothing is added to a request until thinking is switched off
struct ThinkingSwitch: View
{
    @EnvironmentObject var state: AppState

    var body: some View
    {
        if state.canSwitchThinking
        {
            let on = state.current?.thinkingOff != true
            VStack(alignment: .leading, spacing: 0)
            {
                SectionHeader(title: "This chat")
                if let levels = state.thinkingLevels
                {
                    KeyValueRow(label: "Thinking")
                    {
                        ThinkingMenu(levels: levels)
                        {
                            HStack(spacing: Theme.SPACE.xs)
                            {
                                Text(on ? state.thinkingLevelName ?? "On" : "Off").font(Theme.figure)
                                    .foregroundStyle(on && state.current?.thinkingLevel == nil ? Theme.tertiary : Theme.text)
                                Image(systemName: "chevron.down").font(.system(size: Theme.ICON.small, weight: .semibold)).foregroundStyle(Theme.tertiary)
                            }
                            .contentShape(Rectangle())
                        }
                        .controlSize(.small)
                        .fixedSize()
                    }
                    .disabled(state.current == nil)
                    .help(ThinkingHelp.TEXT)
                }
                else
                {
                    KeyValueRow(label: "Thinking")
                    {
                        Text(on ? "On" : "Off").font(Theme.figure).foregroundStyle(on ? Theme.tertiary : Theme.text)
                        Toggle("Thinking", isOn: Binding(get: { on }, set: { state.setThinking($0) }))
                            .labelsHidden()
                            .toggleStyle(.switch)
                            .controlSize(.mini)
                    }
                    .disabled(state.current == nil)
                    .help("Off asks the model to answer without thinking first, in this chat only. Replies start sooner, and hard questions may be answered less well. It takes effect on the next message.")
                }
                if state.canLimitThinking
                {
                    KeyValueRow(label: "Thinking limit")
                    {
                        ThinkingLimitMenu
                        {
                            HStack(spacing: Theme.SPACE.xs)
                            {
                                Text(ThinkingLimit.name(state.current?.thinkingLimit)).font(Theme.figure)
                                    .foregroundStyle(state.current?.thinkingLimit == nil ? Theme.tertiary : Theme.text)
                                Image(systemName: "chevron.down").font(.system(size: Theme.ICON.small, weight: .semibold)).foregroundStyle(Theme.tertiary)
                            }
                            .contentShape(Rectangle())
                        }
                        .menuStyle(.button)
                        .buttonStyle(.plain)
                        .menuIndicator(.hidden)
                        .controlSize(.small)
                        .fixedSize()
                    }
                    .disabled(state.current == nil || !on)
                    .help(ThinkingHelp.LIMIT)
                }
            }
        }
    }
}

//Only for models whose template offers a choice
struct ThinkingMenu<Label: View>: View
{
    @EnvironmentObject var state: AppState
    var levels: ThinkingLevels
    @ViewBuilder var label: () -> Label

    var body: some View
    {
        let off = state.current?.thinkingOff == true
        let word = state.current?.thinkingLevel ?? levels.usual
        Menu
        {
            ForEach(levels.words, id: \.self)
            { level in
                Toggle(ThinkingLevels.name(level) + (level == levels.usual ? " (usual)" : ""),
                       isOn: Binding(get: { !off && level == word }, set: { _ in change { state.setThinkingLevel(level) } }))
            }
            if state.canSwitchThinking
            {
                Divider()
                Toggle("Off", isOn: Binding(get: { off }, set: { _ in change { state.setThinking(false) } }))
            }
            if state.canLimitThinking
            {
                Divider()
                ThinkingLimitMenu { Text("Limit: \(ThinkingLimit.name(state.current?.thinkingLimit))") }
                    .disabled(off)
            }
        }
        label:
        {
            label()
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .accessibilityLabel("Thinking")
        .accessibilityValue(off ? "Off" : state.thinkingLevelName ?? "On")
    }

    private func change(_ set: () -> Void)
    {
        if state.current == nil { state.newConversation() }
        set()
    }
}

struct ThinkingLimitMenu<Label: View>: View
{
    @EnvironmentObject var state: AppState
    @ViewBuilder var label: () -> Label

    var body: some View
    {
        Menu
        {
            choice(nil)
            Divider()
            ForEach(ThinkingLimit.CHOICES, id: \.self) { choice($0) }
            Divider()
            choice(ThinkingLimit.NONE)
        }
        label:
        {
            label()
        }
        .accessibilityLabel("Thinking limit")
        .accessibilityValue(ThinkingLimit.name(state.current?.thinkingLimit))
    }

    private func choice(_ tokens: Int?) -> some View
    {
        Toggle(ThinkingLimit.name(tokens) + (tokens == nil ? " (leaves room to answer)" : ""),
               isOn: Binding(get: { state.current?.thinkingLimit == tokens }, set:
               { _ in
                   if state.current == nil { state.newConversation() }
                   state.setThinkingLimit(tokens)
               }))
    }
}

enum ThinkingHelp
{
    static let LIMIT = "The most the model may think before it has to start answering, in this chat only. Automatic steps in only when thinking has used half of the context that was free."
    static let TEXT = "How hard the model thinks before it answers, in this chat only. More thinking takes longer and fills more of the context. After a change the chat is read again once."
}

//Shows everything that is added to a request, so nothing is sent unseen
struct InPlay: View
{
    @EnvironmentObject var state: AppState

    var body: some View
    {
        let tools = state.toolsSent
        let skills = state.skillsSent
        VStack(alignment: .leading, spacing: 0)
        {
            SectionHeader(title: "Sent with each message")
            if tools.isEmpty && skills.isEmpty
            {
                Text(state.current?.systemPrompt == nil && state.userSystemPrompt.isEmpty ? "Only your messages." : "Only your messages and the instructions.")
                    .font(Theme.caption)
                    .foregroundStyle(Theme.secondary)
                    .frame(height: Theme.VALUE_ROW)
            }
            else
            {
                Group
                {
                    KeyValueRow(label: "Tools", value: tools.isEmpty ? "None" : "\(tools.count) definition\(tools.count == 1 ? "" : "s")")
                    KeyValueRow(label: "Skills", value: skills.isEmpty ? "None" : "\(skills.count) name\(skills.count == 1 ? "" : "s") · about \(Figures.count(SkillPrompt.tokenEstimate(skills))) tokens")
                }
                .help("These use part of the context. The engine reads them once, then reuses them.")
                if !tools.isEmpty && state.loadedModel?.supportsTools == false
                {
                    Text("This model's template has no tools, so it may ignore them.")
                        .font(Theme.caption).foregroundStyle(Theme.warn).fixedSize(horizontal: false, vertical: true)
                        .padding(.top, Theme.SPACE.xs)
                }
            }
        }
    }
}
