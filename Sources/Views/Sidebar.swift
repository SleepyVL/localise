import SwiftUI

struct Sidebar: View
{
    static let ITEM: CGFloat = 32
    static let NEW_CHAT: CGFloat = 36
    static let SIDE: CGFloat = 8 //Between the rows and the sidebar's edges
    static let TITLE_INSET: CGFloat = 16 //Where the words of a row begin

    @EnvironmentObject var state: AppState

    var body: some View
    {
        VStack(alignment: .leading, spacing: 0)
        {
            HStack
            {
                Spacer() //Room for the window's own buttons
                IconButton(symbol: "sidebar.left", help: "Hide sidebar", size: .top) { state.togglePanel(.sidebar, animated: true) }
            }
            .padding(.trailing, Theme.SPACE.l)
            .frame(height: Theme.BAR_HEIGHT)

            NewChatButton()
                .padding(.horizontal, Theme.SPACE.l)
                .padding(.top, Theme.SPACE.xxs)
                .padding(.bottom, Theme.CONTROL_INSET)

            VStack(spacing: Theme.SPACE.xxs)
            {
                ForEach(Screen.listed) { SidebarItem(screen: $0, count: count(of: $0)) }
            }
            .padding(.horizontal, Sidebar.SIDE)

            ChatList()

            if let news = state.updateNews { UpdateCard(news: news) }
            SidebarDownloads()
            Hairline()
            SidebarItem(screen: .settings)
                .padding(Sidebar.SIDE)
        }
        .frame(maxHeight: .infinity, alignment: .top)
        .background(Theme.sidebar)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Sidebar")
    }

    //Nil shows nothing
    private func count(of screen: Screen) -> String?
    {
        switch screen
        {
        case .models: return state.models.isEmpty ? nil : "\(state.models.count)"
        case .tools: return state.toolsOn > 0 ? "\(state.toolsOn) on" : nil
        case .skills: return state.enabledSkills.isEmpty ? nil : "\(state.enabledSkills.count) on"
        default: return nil
        }
    }
}

private struct NewChatButton: View
{
    @EnvironmentObject var state: AppState

    var body: some View
    {
        Button
        {
            state.screen = .chat
            state.newConversation()
        }
        label:
        {
            HStack(spacing: Theme.SPACE.m)
            {
                Image(systemName: "plus").font(.system(size: Theme.ICON.bar, weight: .medium))
                Text("New chat").font(Theme.body.weight(.medium))
                Spacer(minLength: 0)
                Text("Cmd N").font(Theme.figure).foregroundStyle(Theme.tertiary)
            }
            .foregroundStyle(Theme.text)
            .padding(.horizontal, Theme.CONTROL_INSET)
        }
        .buttonStyle(SidebarButtonStyle(height: Sidebar.NEW_CHAT, raised: true))
        .focusEffectDisabled()
        .help("New chat (Cmd N)")
        .accessibilityLabel("New chat")
    }
}

struct SidebarItem: View
{
    @EnvironmentObject var state: AppState
    var screen: Screen
    var count: String? = nil

    var body: some View
    {
        let selected = state.screen == screen || (screen == .settings && state.screen == .developer) //Developer is opened from Settings
        Button { state.screen = screen }
        label:
        {
            HStack(spacing: Theme.CONTROL_INSET)
            {
                Image(systemName: screen.symbol).font(.system(size: Theme.ICON.bar)).frame(width: Theme.ICON.rail)
                Text(screen.rawValue).font(selected ? Theme.body.weight(.medium) : Theme.body)
                Spacer(minLength: 0)
                if let count { Text(count).font(Theme.caption).foregroundStyle(selected ? Theme.secondary : Theme.tertiary).monospacedDigit() }
            }
            .padding(.horizontal, Theme.SPACE.m)
        }
        .buttonStyle(SidebarButtonStyle(height: Sidebar.ITEM, selected: selected))
        .focusEffectDisabled()
        .help(screen.tip)
        .accessibilityLabel(screen.rawValue)
        .accessibilityValue(count ?? "")
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

private struct SidebarButtonStyle: ButtonStyle
{
    var height: CGFloat
    var selected = false
    var raised = false

    func makeBody(configuration: Configuration) -> some View
    {
        SidebarBox(configuration: configuration, height: height, selected: selected, raised: raised)
    }
}

private struct SidebarBox: View
{
    let configuration: ButtonStyleConfiguration
    var height: CGFloat
    var selected: Bool
    var raised: Bool
    @Environment(\.isFocused) private var isFocused
    @State private var hovering = false

    var body: some View
    {
        let shape = RoundedRectangle(cornerRadius: Theme.RADIUS, style: .continuous)
        let lit = selected || hovering || configuration.isPressed
        configuration.label
            .lineLimit(1)
            .foregroundStyle(lit ? Theme.text : Theme.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .frame(height: height)
            .background(selected || configuration.isPressed ? Theme.selected : (hovering ? Theme.hover : (raised ? Theme.raised : .clear)), in: shape)
            .overlay(shape.strokeBorder(raised ? Theme.lineStrong : .clear, lineWidth: 1))
            .overlay(FocusRing(shown: isFocused))
            .contentShape(shape)
            .onHover { hovering = $0 }
    }
}

private struct SidebarDownloads: View
{
    @EnvironmentObject var state: AppState

    var body: some View
    {
        let running = state.downloads.filter { $0.state.isActive }
        let stopped = state.downloads.filter { $0.state.isStopped }
        if let first = running.first ?? stopped.first { SidebarDownload(first: first, all: running.isEmpty ? stopped : running) }
    }
}

private struct SidebarDownload: View
{
    @EnvironmentObject var state: AppState
    @ObservedObject var first: DownloadItem //Only the first is watched, the others are counted when it moves
    var all: [DownloadItem]

    var body: some View
    {
        let received = all.reduce(Int64(0)) { $0 + $1.receivedBytes }
        let total = all.reduce(Int64(0)) { $0 + $1.totalBytes }
        let done = total > 0 ? min(1, Double(received) / Double(total)) : 0
        let failed = all.filter { if case .failed = $0.state { return true } else { return false } }.count
        let words = DownloadSummary.line(name: ModelNames.readable(first.name), count: all.count, running: first.state.isActive, waiting: first.state == .waiting, failed: failed)
        VStack(spacing: 0)
        {
            Hairline()
            Button { state.screen = .models }
            label:
            {
                VStack(alignment: .leading, spacing: Theme.SPACE.s)
                {
                    HStack(spacing: Theme.SPACE.m)
                    {
                        Text(words).font(Theme.caption).truncationMode(.middle)
                        Spacer(minLength: 0)
                        if total > 0 { Text("\(Int(done * 100))%").font(Theme.figure) }
                    }
                    ProgressLine(fraction: done, colour: failed > 0 ? Theme.bad : first.state.isActive ? Theme.accent : Theme.tertiary)
                }
                .padding(.horizontal, Theme.SPACE.m)
            }
            .buttonStyle(SidebarButtonStyle(height: Theme.ROW_DOUBLE))
            .focusEffectDisabled()
            .padding(.horizontal, Sidebar.SIDE)
            .padding(.vertical, Theme.SPACE.xs)
            .help(words + (all.count == 1 ? " (\(first.name))" : "") + ". Click to open My models.")
            .accessibilityLabel(words)
            .accessibilityValue(total > 0 ? "\(Int(done * 100)) per cent" : "")
        }
    }
}

struct ChatList: View
{
    static let SEARCH_PROMPT = "Search chats" //Find looks for the field by these words, so keep them the same

    @EnvironmentObject var state: AppState
    @State private var query = ""
    @State private var renaming: UUID?
    @State private var renameText = ""
    @State private var deleting: UUID? //Waiting for a yes to delete
    @FocusState private var renameFocused: Bool

    var body: some View
    {
        let searching = !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let groups = ChatGroups.grouped(state.conversations.filter { $0.matches(query) })
        VStack(alignment: .leading, spacing: 0)
        {
            HStack(spacing: 0)
            {
                Text("Chats").font(Theme.caption.weight(.semibold)).foregroundStyle(Theme.tertiary).accessibilityAddTraits(.isHeader)
                Spacer(minLength: 0)
                if !state.conversations.isEmpty
                {
                    IconButton(symbol: state.searchingChats ? "xmark" : "magnifyingglass", help: state.searchingChats ? "Close the search" : "Search chats (Cmd F)")
                    {
                        if state.searchingChats { state.searchingChats = false } else { state.findChats() }
                    }
                }
            }
            .padding(.leading, Sidebar.TITLE_INSET)
            .padding(.trailing, Theme.SPACE.l)
            .padding(.top, Theme.SPACE.l)
            .frame(height: Theme.TABLE_HEADER + Theme.SPACE.l)

            if state.searchingChats
            {
                SearchField(text: $query, prompt: ChatList.SEARCH_PROMPT, height: Theme.CONTROL)
                    .onExitCommand { state.searchingChats = false }
                    .padding(.horizontal, Theme.SPACE.l)
                    .padding(.top, Theme.SPACE.xs)
            }

            if groups.isEmpty
            {
                Text(searching ? "No chats match." : "Your chats will appear here.")
                    .font(Theme.caption)
                    .foregroundStyle(Theme.tertiary)
                    .padding(.leading, Sidebar.TITLE_INSET)
                    .padding(.top, Theme.SPACE.m)
            }
            else
            {
                KeyList(order: groups.flatMap { $0.chats.map { $0.id } },
                        //Nothing is selected on other screens, so Delete cannot remove a chat you cannot see
                        selection: Binding(get: { state.screen == .chat ? state.currentID : nil }, set: { if let id = $0 { state.showChat(id, fromList: true) } }), onDelete: { deleting = $0 })
                {
                    ForEach(groups, id: \.title)
                    { group in
                        Text(group.title).font(Theme.caption).foregroundStyle(Theme.tertiary)
                            .padding(.leading, Sidebar.TITLE_INSET)
                            .frame(height: Theme.TABLE_HEADER, alignment: .bottom)
                            .padding(.bottom, Theme.SPACE.xs)
                            .accessibilityAddTraits(.isHeader)
                        ForEach(group.chats)
                        { conversation in
                            row(conversation, searching: searching)
                        }
                    }
                }
            }
        }
        .frame(maxHeight: .infinity, alignment: .top)
        .onChange(of: state.searchingChats) { if !state.searchingChats { query = "" } }
        .confirmationDialog("Delete \(deleting.flatMap { id in state.conversations.first { $0.id == id }?.title }.map { "\"\($0)\"" } ?? "this chat")?", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
                            titleVisibility: .visible)
        {
            Button("Delete", role: .destructive)
            {
                if let id = deleting { state.deleteConversation(id) }
                deleting = nil
            }
            Button("Cancel", role: .cancel) { deleting = nil }
        }
        message:
        {
            Text("It cannot be undone.")
        }
    }

    @ViewBuilder
    private func row(_ conversation: Conversation, searching: Bool) -> some View
    {
        if renaming == conversation.id
        {
            //Return saves, Escape cancels
            let shape = RoundedRectangle(cornerRadius: Theme.RADIUS, style: .continuous)
            TextField("", text: $renameText)
                .textFieldStyle(.plain)
                .font(Theme.body)
                .foregroundStyle(Theme.text)
                .focused($renameFocused)
                .onSubmit { finishRename(save: true) }
                .onExitCommand { finishRename(save: false) }
                .onChange(of: renameFocused) { if !renameFocused { finishRename(save: true) } }
                .padding(.horizontal, Theme.SPACE.m)
                .frame(height: Theme.TABLE_ROW)
                .background(Theme.raised, in: shape)
                .overlay(shape.strokeBorder(Theme.accent, lineWidth: 1))
                .padding(.horizontal, Sidebar.SIDE)
                .id(conversation.id)
        }
        else
        {
            //Shows where in the chat the words were found
            let snippet = searching ? conversation.snippet(for: query) : nil
            let count = conversation.messages.filter { $0.role != .tool }.count
            ListRow(selected: state.screen == .chat && conversation.id == state.currentID, height: snippet == nil ? Theme.TABLE_ROW : Theme.ROW_TALL,
                    action: { state.showChat(conversation.id) }, onDoubleClick: { startRename(conversation) })
            {
                if let snippet
                {
                    VStack(alignment: .leading, spacing: 1)
                    {
                        RowTitle(text: conversation.title, font: Theme.body)
                        RowFigure(text: snippet, font: Theme.caption)
                    }
                }
                else
                {
                    RowTitle(text: conversation.title, font: Theme.body)
                }
                Spacer(minLength: 0)
                if state.generatingID == conversation.id { StatusDot(colour: Theme.accent) }
            }
            .padding(.horizontal, Theme.SPACE.xxs)
            .id(conversation.id)
            .help("\(conversation.updated.formatted(date: .long, time: .shortened)), \(count) message\(count == 1 ? "" : "s")")
            .contextMenu
            {
                Button("Rename") { startRename(conversation) }
                Button("Delete…", role: .destructive) { deleting = conversation.id }
            }
        }
    }

    private func startRename(_ conversation: Conversation)
    {
        renameText = conversation.title
        renaming = conversation.id
        DispatchQueue.main.async { renameFocused = true }
    }

    private func finishRename(save: Bool)
    {
        guard let id = renaming else { return }
        renaming = nil
        if save { state.renameConversation(id, to: renameText) }
    }
}
