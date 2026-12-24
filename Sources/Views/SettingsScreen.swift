import SwiftUI
import AppKit

struct SettingsScreen: View
{
    @EnvironmentObject var state: AppState
    @FocusState private var promptFocused: Bool

    private var usableEngines: [Engine] { EngineCatalogue.selectable(state.engines) }

    var body: some View
    {
        Page(title: "Settings")
        {
            if let problem = state.settingsProblem { PageNote(text: problem) }
            PageSection(title: "General")
            {
                PageRow(title: "Always dark", detail: "Off follows your Mac") { PageSwitch(isOn: $state.settings.forceDark, name: "Always dark") }
                PageRow(title: "Where models are kept", detail: folderWords)
                {
                    Button("Show in Finder") { NSWorkspace.shared.open(AppInfo.dataFolder) }.buttonStyle(StandardButtonStyle(large: true))
                }
                .help("\(AppInfo.dataFolder.path)\nEverything else Localise keeps is in this folder too.")
            }
            PageSection(title: "Opening a model")
            {
                PageRow(title: "How much of the chat it remembers", detail: "In tokens (context length), such as 24000 or 100k. Used when it fits. More takes more memory and is slower.")
                {
                    PreferredContextField(value: $state.settings.preferredContext)
                }
                if usableEngines.count > 1
                {
                    PageRow(title: "Engine", detail: "The program that runs the models. A change counts from the next one opened.")
                    {
                        Picker("Engine", selection: Binding(
                            get: { state.settings.engineID ?? "" },
                            set: { value in
                                state.settings.engineID = value.isEmpty ? nil : value
                                state.refreshEngines()
                            }))
                        {
                            Text("Automatic").tag("")
                            ForEach(usableEngines) { Text($0.id).tag($0.id) }
                        }
                        .labelsHidden()
                        .fixedSize()
                    }
                }
            }
            PageSection(title: "Replies")
            {
                slider("Temperature", help: "Lower keeps to the likeliest words, higher varies more", value: $state.settings.temperature, resting: 0.8, range: 0...2)
                slider("Top-p", help: "Lower leaves the unlikely words out", value: $state.settings.topP, resting: 0.95, range: 0...1)
                VStack(alignment: .leading, spacing: Theme.SPACE.xxs)
                {
                    Text("Instructions for every new chat").font(Theme.body.weight(.medium)).foregroundStyle(Theme.text)
                    Text("What a model should know or do from the start. Also called a system prompt. Empty sends none.").font(Theme.label).foregroundStyle(Theme.tertiary)
                    TextEditor(text: $state.settings.systemPrompt)
                        .accessibilityLabel("Instructions for every new chat")
                        .font(Theme.body)
                        .scrollContentBackground(.hidden)
                        .focused($promptFocused)
                        .frame(height: 88)
                        .fieldBox(focused: promptFocused, padding: Theme.SPACE.xs)
                        .padding(.top, Theme.SPACE.m)
                }
                .padding(.horizontal, Theme.SPACE.xs)
                .padding(.vertical, Theme.SPACE.l)
                Hairline()
            }
            PageSection(title: "For developers")
            {
                LocalServerRow()
                PageRow(title: "Show speed and token counts", detail: "Adds figures under each reply") { PageSwitch(isOn: $state.settings.showFigures, name: "Show speed and token counts") }
                PageRow(title: "Engine and log", detail: "Which engine is running, and what it says")
                {
                    Button("Open") { state.screen = .developer }.buttonStyle(StandardButtonStyle(large: true)).accessibilityLabel("Open Engine and log")
                }
            }
            PageSection(title: "About")
            {
                PageRow(title: AppInfo.name, detail: "Engine: \(engineLine)")
                { 
                    Text("Version \(AppInfo.version)").font(Theme.body).foregroundStyle(Theme.secondary).textSelection(.enabled)
                    if let news = state.newsOfThisVersion { Button("What's new") { state.shownNews = news }.buttonStyle(StandardButtonStyle(large: true)) }
                }
                PageRow(title: "Tell me about new versions", detail: state.updateWords)
                {
                    if let newer = state.newerVersion { Button("See it") { state.shownNews = newer }.buttonStyle(StandardButtonStyle(large: true)) }
                    else { Button("Check now") { Task { await state.checkForUpdates() } }.buttonStyle(StandardButtonStyle(large: true)).disabled(state.updateCheck == .asking) }
                    PageSwitch(isOn: $state.settings.checksForUpdates, name: "Tell me about new versions")
                }
            }
        }
    }

    //"Library, Application Support, Localise"
    private var folderWords: String
    {
        let home = NSHomeDirectory() + "/", path = AppInfo.dataFolder.path
        return (path.hasPrefix(home) ? String(path.dropFirst(home.count)) : path).split(separator: "/").joined(separator: ", ")
    }

    private var engineLine: String
    {
        guard let engine = state.engine else { return "none for this Mac" }
        return [engine.id, engine.manifest.llamaCppVersion].compactMap { $0 }.joined(separator: ", ")
    }

    //An unset value is not sent at all, so the model uses its own
    private func slider(_ title: String, help: String, value: Binding<Double?>, resting: Double, range: ClosedRange<Double>) -> some View
    {
        let own = value.wrappedValue == nil
        return PageRow(title: title, detail: own ? "\(help). Each model uses its own now." : "\(help).")
        {
            if !own { Button("Reset") { value.wrappedValue = nil }.buttonStyle(BareButtonStyle(colour: Theme.accent)).font(Theme.label).accessibilityLabel("Reset \(title)") }
            Text(value.wrappedValue.map { String(format: "%.2f", $0) } ?? "Default").font(Theme.figure).foregroundStyle(own ? Theme.tertiary : Theme.text)
            Slider(value: Binding(get: { value.wrappedValue ?? resting }, set: { value.wrappedValue = ($0 * 20).rounded() / 20 }), in: range)
                .controlSize(.small).tint(Theme.accent)
                .frame(width: 150)
                .accessibilityLabel(title)
        }
    }
}

private struct LocalServerRow: View
{
    @EnvironmentObject var state: AppState
    @State private var portText = ""
    @State private var keyShown = false
    @FocusState private var portFocused: Bool
    @FocusState private var keyFocused: Bool

    private static let PORTS = 1024...65535

    private var offered: Bool { state.settings.serverExposed }
    private var portValid: Bool { Int(portText).map { Self.PORTS.contains($0) } ?? false }
    private var keySet: Bool { !state.settings.serverAPIKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    var body: some View
    {
        VStack(alignment: .leading, spacing: 0)
        {
            PageRow(title: "Let other apps use your model", detail: "Runs a local server that works like the OpenAI API", foldName: "Port, key and network", folded: { details })
            {
                PageSwitch(isOn: $state.settings.serverExposed, name: "Let other apps use your model")
            }
            if offered || state.loadedModel?.serverOffered == true { status }
        }
        .onAppear { portText = "\(state.settings.serverPort)" }
    }

    //Always shown while the server is offered to the network
    private var status: some View
    {
        VStack(alignment: .leading, spacing: Theme.SPACE.s)
        {
            if state.loadedModel == nil { PageText("It starts when a model opens.", small: true) }
            else if state.loadedModel?.serverOffered == true, let address = state.serverAddress
            {
                line(address, help: "From this Mac. Routes: /v1/chat/completions, /v1/completions, /v1/embeddings, /v1/models. They are served by the engine itself.")
                if let network = state.networkAddress { line(network, help: "From other devices on your network") }
            }
            else { PageText("Not yet: only Localise can reach the open model.", small: true) }
            if state.networkAddress != nil { PageText(PageWords.network(key: state.loadedModel?.options?.apiKey?.isEmpty == false, now: true), colour: Theme.warn, small: true) }
            if state.settings.serverOnNetwork, offered, state.networkAddress == nil || !state.serverMatchesSettings
            {
                PageText(PageWords.network(key: keySet, now: false), colour: Theme.warn, small: true)
            }
            if state.loadedModel != nil, !state.serverMatchesSettings
            {
                HStack(spacing: Theme.SPACE.m)
                {
                    PageText("A change here counts from the next time a model opens.", colour: Theme.warn, small: true).fixedSize()
                    Button("Open it again now") { state.loadSelectedModel() }.buttonStyle(StandardButtonStyle(small: true))
                }
            }
        }
        .padding(.horizontal, Theme.SPACE.xs)
        .padding(.vertical, Theme.SPACE.l)
        .frame(maxWidth: .infinity, alignment: .leading)
        .overlay(alignment: .bottom) { Hairline() }
    }

    private func line(_ address: String, help: String) -> some View
    {
        HStack(spacing: Theme.PART_GAP)
        {
            StatusDot(colour: Theme.good)
            Text(address).font(Theme.code).foregroundStyle(Theme.text).textSelection(.enabled).lineLimit(1).truncationMode(.middle)
            IconButton(symbol: "doc.on.doc", help: "Copy the address") { Clipboard.copy(address) }
        }
        .help(help)
    }

    private var details: some View
    {
        VStack(alignment: .leading, spacing: Theme.SPACE.m)
        {
            option("Port", portValid ? "" : "Use 1024 to 65535", bad: true)
            {
                TextField("", text: $portText)
                    .accessibilityLabel("Port")
                    .textFieldStyle(.plain)
                    .font(Theme.code)
                    .focused($portFocused)
                    .fieldBox(focused: portFocused, invalid: !portValid, height: Theme.CONTROL)
                    .frame(width: 80)
                    .onChange(of: portText)
                    {
                        if let port = Int(portText), Self.PORTS.contains(port) { state.settings.serverPort = port }
                    }
            }
            option("API key", "When there is one, other programs must send it as \"Authorization: Bearer\" and the key. Empty means that no key is asked for.")
            {
                Group
                {
                    if keyShown { TextField("None", text: $state.settings.serverAPIKey) }
                    else { SecureField("None", text: $state.settings.serverAPIKey) }
                }
                .accessibilityLabel("API key")
                .textFieldStyle(.plain)
                .font(Theme.code)
                .focused($keyFocused)
                .fieldBox(focused: keyFocused, height: Theme.CONTROL)
                .frame(width: 160)
                IconButton(symbol: keyShown ? "eye.slash" : "eye", help: keyShown ? "Hide the key" : "Show the key") { keyShown.toggle() }
                IconButton(symbol: "dice", help: "Make a random key") { state.settings.serverAPIKey = DeveloperScreen.randomKey() }
            }
            option("Other devices on the network", state.settings.serverOnNetwork ? "" : "Off keeps it to this Mac.") //When it is on, the line under the row says so
            {
                PageSwitch(isOn: $state.settings.serverOnNetwork, name: "Other devices on the network")
            }
        }
        .disabled(!offered)
    }

    private func option<Control: View>(_ title: String, _ help: String, bad: Bool = false, @ViewBuilder control: () -> Control) -> some View
    {
        HStack(spacing: Theme.SPACE.m)
        {
            VStack(alignment: .leading, spacing: Theme.SPACE.xxs)
            {
                Text(title).font(Theme.body).foregroundStyle(offered ? Theme.text : Theme.secondary)
                if !help.isEmpty { PageText(help, colour: bad ? Theme.bad : Theme.tertiary, small: true) }
            }
            Spacer(minLength: Theme.SPACE.m)
            control()
        }
    }
}

private struct PreferredContextField: View
{
    @Binding var value: Int
    @State private var typed = ""
    @FocusState private var focused: Bool

    private static let WIDTH: CGFloat = 84

    var body: some View
    {
        HStack(spacing: Theme.SPACE.s)
        {
            TextField("", text: $typed)
                .labelsHidden()
                .textFieldStyle(.plain)
                .font(Theme.figure)
                .multilineTextAlignment(.trailing)
                .focused($focused)
                .frame(width: PreferredContextField.WIDTH)
                .fieldBox(focused: focused, height: Theme.CONTROL)
                .accessibilityLabel("How much of the chat it remembers, in tokens")
                .onSubmit { settle() }
            Menu
            {
                ForEach(ContextChoice.steps(upTo: ContextChoice.LONGEST_LISTED), id: \.self)
                { step in
                    Button(Figures.count(step)) { value = step }
                }
            }
            label: { Text("Common lengths") }
                .labelStyle(.titleOnly)
                .fixedSize()
        }
        .onAppear { typed = Figures.count(value) }
        .onChange(of: focused) { if !focused { settle() } }
        .onChange(of: value) { typed = Figures.count(value) }
        .onDisappear { settle() }
    }

    //Nonsense goes back to what it was
    private func settle()
    {
        if let length = ContextChoice.parse(typed) { value = ContextChoice.clamped(length, limit: ContextChoice.LONGEST) }
        typed = Figures.count(value)
    }
}
