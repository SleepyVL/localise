import SwiftUI

//The app's own file tool, then the MCP servers in mcp.json

struct ToolsScreen: View
{
    enum Place
    {
        case list
        case adding
        case file
    }

    static let SHAPE_HINT = "{\"mcpServers\": {\"name\": {\"command\": \"...\", \"args\": []}}}"
    static let SHAPE_HELP = "A server reached over the network uses \"url\" (and optional \"headers\") in place of \"command\". What Cursor, VS Code and other apps use can be pasted in and is put into this shape when saved. Optional for each server: \"env\", \"cwd\" for the folder it starts in, \"timeout\" for how many seconds a tool call may take."

    @EnvironmentObject var state: AppState
    @State private var place = Self.opensOn
    static var opensOn = Place.list //The snapshots change this
    @State private var message: String?
    @State private var messageIsError = false

    @State private var confirmingSave = false

    private var edited: Bool { state.mcpDraft.edited }

    var body: some View
    {
        Group
        {
            switch place
            {
            case .list: list
            case .adding: AddToolPage(back: PageBack("Tools") { place = .list }, added: { added($0) })
            case .file: editor
            }
        }
        .onAppear { state.mcpDraft.follow(state.mcpConfig.text) }
        .onChange(of: state.mcpConfig) { state.mcpDraft.follow(state.mcpConfig.text) }
        .alert("The list of tools has changed since you began", isPresented: $confirmingSave)
        {
            Button("Save mine", role: .destructive) { save() }
            Button("Keep the list, lose my edits", role: .destructive) { revert() }
            Button("Cancel", role: .cancel) {}
        }
        message:
        {
            Text("A tool was added or switched while you had edits that were not saved. Saving yours undoes that.")
        }
    }

    private func added(_ said: String)
    {
        message = said
        messageIsError = false
        place = .list
    }

    private var list: some View
    {
        Page(title: "Tools", detail: "Tools let a model do things, not just talk. \(PageWords.asking(state.toolSettings))")
        {
            if let notice = state.toolNotice
            {
                PageNote(text: notice) { Button("Dismiss") { state.toolNotice = nil }.buttonStyle(StandardButtonStyle(small: true)) }
            }
            PageSection(title: "Built in") { FileToolRow() }
            PageSection(title: "Added by you")
            {
                if state.mcpStates.isEmpty
                {
                    PageText("Nothing yet. Tools for this and other apps are made as MCP servers, and there are many to be found.").padding(.vertical, Theme.SPACE.xl)
                    Hairline()
                }
                ForEach(state.mcpStates) { server in ServerRow(server: server) }
            }
            cost
            if let message
            {
                PageNote(text: message, colour: messageIsError ? Theme.bad : Theme.good, symbol: messageIsError ? "exclamationmark.octagon.fill" : "checkmark.circle.fill")
                {
                    Button("Dismiss") { self.message = nil }.buttonStyle(StandardButtonStyle(small: true))
                }
            }
            PageButtons
            {
                Button("Add a tool (MCP)") { place = .adding }.buttonStyle(StandardButtonStyle(large: true))
                Button(edited ? "Edit mcp.json, not saved" : "Edit mcp.json")
                {
                    message = nil
                    place = .file
                }
                .buttonStyle(StandardButtonStyle(large: true))
            }
            PageSection(title: "Answers and permissions")
            {
                PageRow(title: "Longest answer from a tool", detail: "A longer one is cut, and the model is told how much was left out, so one web page cannot fill a chat's memory.") { resultLimit }
                ForEach(state.toolSettings.alwaysAllowed)
                { entry in
                    PageRow(title: "\(entry.server): \(entry.tool)", detail: "Always allowed, so it runs without asking. That ends by itself if the tool or its server changes.")
                    {
                        Button("Ask again") { state.removeAlwaysAllowed(entry) }.buttonStyle(StandardButtonStyle(large: true))
                            .accessibilityLabel("Ask again for \(entry.tool) of \(entry.server)")
                    }
                }
            }
        }
    }

    @ViewBuilder
    private var cost: some View
    {
        let cost = state.toolTokenCost
        let context = state.loadedModel?.contextLength
        let heavy = cost * 2 > (context ?? .max)
        Group
        {
            if cost == 0 { PageText("No tools are on, so nothing about tools is sent to the model.", colour: Theme.tertiary, small: true) }
            else if let context
            {
                PageText("The tools that are on take \(PageWords.share(cost, of: context)): about \(Figures.count(cost)) of its \(Figures.count(context)) tokens, with every message."
                         + (heavy ? " That is more than half of it. Switch off the tools you do not need." : ""), colour: heavy ? Theme.warn : Theme.tertiary, small: true)
            }
            else { PageText("The tools that are on add about \(Figures.count(cost)) tokens to every message.", colour: Theme.tertiary, small: true) }
        }
        .padding(.top, Theme.SPACE.l)
    }

    //Includes any odd value from a file edited by hand
    private var limitChoices: [Int]
    {
        let current = state.toolSettings.resultLimitTokens
        return ToolResultLimit.CHOICES.contains(current) ? ToolResultLimit.CHOICES : [current] + ToolResultLimit.CHOICES
    }

    private var resultLimit: some View
    {
        Picker("Longest answer from a tool", selection: Binding(get: { state.toolSettings.resultLimitTokens }, set: { state.setResultLimit($0) }))
        {
            ForEach(limitChoices, id: \.self) { tokens in Text(ToolResultLimit.label(tokens)).tag(tokens) }
        }
        .labelsHidden()
        .fixedSize()
    }

    private var editor: some View
    {
        VStack(alignment: .leading, spacing: 0)
        {
            PageTop(title: "mcp.json", detail: "The list of tools you added, as a file. Other apps use the same shape, so a block from a tool's page can be pasted in.",
                    back: PageBack("Tools") { place = .list })
            TextEditor(text: $state.mcpDraft.text)
                .accessibilityLabel("The mcp.json file")
                .font(Theme.code)
                .scrollContentBackground(.hidden)
                .autocorrectionDisabled()
                .overlay(alignment: .topLeading)
                {
                    //A hint, only while the file is empty
                    if state.mcpDraft.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    {
                        Text(ToolsScreen.SHAPE_HINT).font(Theme.code).foregroundStyle(Theme.tertiary).padding(.leading, 5).allowsHitTesting(false)
                    }
                }
                .fieldBox(focused: false, padding: Theme.SPACE.m)
                .frame(maxHeight: .infinity)
                .padding(.top, Theme.SPACE.xl)
            if let message
            {
                PageText(message, colour: messageIsError ? Theme.bad : Theme.good).textSelection(.enabled).padding(.top, Theme.SPACE.l)
            }
            HStack(spacing: Theme.SPACE.m)
            {
                if edited { Button("Save") { if state.mcpDraft.isBehind(state.mcpConfig.text) { confirmingSave = true } else { save() } }.buttonStyle(PrimaryButtonStyle(large: true)).keyboardShortcut("s", modifiers: .command) }
                else { Button("Save") {}.buttonStyle(StandardButtonStyle(large: true)).disabled(true) }
                Button("Revert") { revert() }
                .buttonStyle(StandardButtonStyle(large: true))
                .disabled(!edited)
                Text(edited ? "Edited, not saved" : "Readable only by you").font(Theme.label).foregroundStyle(edited ? Theme.warn : Theme.tertiary)
                    .help("The file is kept private to your account because it can hold keys.")
            }
            .padding(.top, Theme.SPACE.l)
            FoldedText(name: "What can go in it", text: Self.SHAPE_HELP).padding(.top, Theme.SPACE.l)
        }
        .frame(maxWidth: Theme.PAGE_WIDTH, alignment: .leading)
        .padding(.horizontal, Theme.PAGE_INSET)
        .padding(.vertical, Theme.SPACE.xxl)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Theme.window)
    }

    private func save()
    {
        let error = state.saveMCP(text: state.mcpDraft.text)
        if error == nil { state.mcpDraft.take(state.mcpConfig.text) }
        message = error ?? "Saved. Servers are restarting."
        messageIsError = error != nil
    }

    private func revert()
    {
        state.mcpDraft.take(state.mcpConfig.text)
        message = nil
    }
}

private struct FoldedText: View
{
    var name: String
    var text: String
    @State private var open = false

    var body: some View
    {
        VStack(alignment: .leading, spacing: Theme.SPACE.s)
        {
            FoldButton(name: name, open: $open)
            if open { PageText(text, small: true) }
        }
    }
}

private struct AddToolPage: View
{
    @EnvironmentObject var state: AppState
    var back: PageBack
    var added: (String) -> Void
    @State private var pasted = ""
    @State private var name = ""
    @State private var problem: String?
    @FocusState private var focus: Int?

    var body: some View
    {
        Page(title: "Add a tool", detail: "Paste what the tool's own page gives you for MCP: a block of JSON, a command such as npx -y some-tool, or an address that starts with https. A whole mcp.json from another app works too.", back: back)
        {
            TextEditor(text: $pasted)
                .accessibilityLabel("What the tool's page gives you")
                .font(Theme.code)
                .scrollContentBackground(.hidden)
                .autocorrectionDisabled()
                .focused($focus, equals: 0)
                .frame(height: 130)
                .fieldBox(focused: focus == 0, padding: Theme.SPACE.m)
                .padding(.top, Theme.SPACE.xl)
            Text("Name").font(Theme.body.weight(.medium)).foregroundStyle(Theme.text).padding(.top, Theme.SPACE.xl).padding(.bottom, Theme.SPACE.s)
            TextField("", text: $name, prompt: Text("Left empty, it is taken from the command or the address").foregroundStyle(Theme.tertiary))
                .accessibilityLabel("Name")
                .textFieldStyle(.plain).font(Theme.body)
                .focused($focus, equals: 1)
                .fieldBox(focused: focus == 1, height: Theme.BUTTON)
                .frame(maxWidth: 420)
            PageText("A block of JSON brings its own name.", colour: Theme.tertiary, small: true).padding(.top, Theme.SPACE.s)
            if let problem { PageNote(text: problem, colour: Theme.bad) }
            PageNote(text: "Adding it starts it at once. A tool that is a program runs on this Mac with everything you can do yourself, so only add ones you trust.")
            PageButtons
            {
                Button("Add it")
                {
                    switch state.addServers(pasted, name: name)
                    {
                    case .success(let said): added(said)
                    case .failure(let refused): problem = refused.text
                    }
                }
                .buttonStyle(PrimaryButtonStyle(large: true))
                .disabled(pasted.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                Button("Cancel") { back.action() }.buttonStyle(StandardButtonStyle(large: true)).keyboardShortcut(.cancelAction)
            }
        }
        .onAppear { focus = 0 }
    }
}

private struct ServerRow: View
{
    @EnvironmentObject var state: AppState
    var server: MCPManager.ServerState
    @State private var showingDetail = false

    private var name: String { server.server.name }

    var body: some View
    {
        PageRow(symbol: "powerplug", title: name, detail: PageWords.server(server, context: state.loadedModel?.contextLength), detailColour: failed ? Theme.bad : Theme.tertiary,
                foldName: failed ? "What went wrong" : "What it can do", folded: { details })
        {
            if server.status == .starting { ProgressView().controlSize(.small).accessibilityLabel("Starting") }
            PageSwitch(isOn: Binding(get: { !server.server.disabled }, set: { state.setServer(name, enabled: $0) }), name: name)
                .help(server.server.disabled ? "Start this server" : "Stop this server")
        }
    }

    private var failed: Bool
    {
        if case .failed = server.status { return true }
        return false
    }

    @ViewBuilder
    private var details: some View
    {
        VStack(alignment: .leading, spacing: Theme.SPACE.m)
        {
            HStack(spacing: Theme.SPACE.l)
            {
                PageText(AppState.describe(server.server), small: true).fixedSize()
                if !server.server.disabled { Button("Restart") { state.restartServer(name) }.buttonStyle(StandardButtonStyle(small: true)).accessibilityLabel("Restart \(name)") }
            }
            if case .failed(let reason) = server.status
            {
                //A short reason is already shown in the row
                if reason.count > 180 { PageText(reason, colour: Theme.bad, small: true).textSelection(.enabled) }
                if !server.detail.isEmpty
                {
                    FoldButton(name: "What it printed, and where Localise looked", open: $showingDetail)
                    if showingDetail
                    {
                        Text(server.detail).font(Theme.figure).foregroundStyle(Theme.secondary)
                            .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            if server.tools.isEmpty && !failed
            {
                PageText(server.status == .starting ? "Starting" : server.server.disabled ? "Switch it on to see what it can do." : "It offers no tools.", small: true)
            }
            ForEach(server.tools) { tool in toolRow(tool) }
        }
    }

    private func toolRow(_ tool: MCPTool) -> some View
    {
        let isOn = !server.server.disabledTools.contains(tool.name)
        return HStack(spacing: Theme.SPACE.l)
        {
            VStack(alignment: .leading, spacing: Theme.SPACE.xxs)
            {
                HStack(spacing: Theme.SPACE.m)
                {
                    Text(tool.name).font(Theme.code).foregroundStyle(isOn ? Theme.text : Theme.tertiary).lineLimit(1).truncationMode(.middle)
                    Text("\(Figures.count(TokenEstimate.tool(tool, server: name))) tokens").font(Theme.figure).foregroundStyle(Theme.tertiary).fixedSize()
                }
                if !tool.description.isEmpty
                {
                    Text(tool.description).font(Theme.label).foregroundStyle(Theme.tertiary).lineLimit(2).fixedSize(horizontal: false, vertical: true)
                }
            }
            .help(tool.description)
            Spacer(minLength: 0)
            PageSwitch(isOn: Binding(get: { isOn }, set: { state.setTool(tool.name, server: name, enabled: $0) }), name: tool.name)
                .controlSize(.mini)
                .help(isOn ? "Stop offering this tool to the model" : "Offer this tool to the model")
        }
    }
}

private struct FileToolRow: View
{
    @EnvironmentObject var state: AppState
    @State private var open = false

    private var files: FileSettings { state.toolSettings.files }

    private var line: String
    {
        guard files.on else { return "Off. Lets a model read and save files in folders you choose" }
        return "Read and save in: " + files.folders.map { ($0 as NSString).lastPathComponent }.joined(separator: ", ")
    }

    private var wide: Bool
    {
        let home = FilePlace.real(NSHomeDirectory()) ?? NSHomeDirectory()
        return files.folders.contains { FilePlace.isInside(home, $0) }
    }

    var body: some View
    {
        PageRow(symbol: "doc", title: "Files", detail: line, isOpen: Binding(get: { open && files.on }, set: { open = $0 }), folded: { details })
        {
            if files.on
            {
                Button("Folders") { open.toggle() }.buttonStyle(StandardButtonStyle(large: true))
                    .accessibilityValue(open ? "Open" : "Closed")
            }
            PageSwitch(isOn: Binding(get: { files.on }, set: { state.setFileTool($0) }), name: "Files")
                .help(files.on ? "Stop offering files to the model" : "Let models use files in folders you choose")
        }
    }

    private var details: some View
    {
        VStack(alignment: .leading, spacing: Theme.SPACE.m)
        {
            ForEach(files.folders, id: \.self)
            { folder in
                HStack(spacing: Theme.SPACE.m)
                {
                    Text((folder as NSString).abbreviatingWithTildeInPath).font(Theme.code).foregroundStyle(Theme.text).lineLimit(1).truncationMode(.middle).help(folder)
                    Spacer(minLength: 0)
                    Button("Take away") { state.removeFileFolder(folder) }.buttonStyle(StandardButtonStyle(small: true))
                        .accessibilityLabel("Take \((folder as NSString).lastPathComponent) away")
                }
            }
            Button("Add a folder…") { state.chooseFileFolder() }.buttonStyle(StandardButtonStyle())
            HStack(spacing: Theme.SPACE.m)
            {
                Text("Ask before saving").font(Theme.body).foregroundStyle(Theme.text)
                Spacer(minLength: 0)
                PageSwitch(isOn: Binding(get: { !files.saveWithoutAsking }, set: { state.toolSettings.files.saveWithoutAsking = !$0 }), name: "Ask before saving")
                    .help(files.saveWithoutAsking ? "Show me each file before it is saved" : "Save in these folders without asking")
            }
            PageText("Models can read these folders without asking. They cannot delete or run anything, and the old version of a file they change goes to the Trash.", small: true)
            if wide { PageText("One of these holds your whole home folder. Hidden files and your Library are still asked about every time.", colour: Theme.warn, small: true) }
            PageText("It takes \(PageWords.share(FileTools.tokenEstimate(files), of: state.loadedModel?.contextLength)) while it is on.", colour: Theme.tertiary, small: true)
        }
    }
}
