import SwiftUI

struct RootView: View
{
    @EnvironmentObject var state: AppState

    var body: some View
    {
        HStack(spacing: 0)
        {
            if state.sidebarVisible
            {
                Sidebar().frame(width: Theme.SIDEBAR_WIDTH)
                Hairline(vertical: true)
            }
            VStack(spacing: 0)
            {
                TopBar().zIndex(1) //Screens reach up under the title bar, so this goes on top
                if case .failed(let reason) = state.loadState
                {
                    FailureBanner(reason: reason)
                }
                else
                {
                    SetupBanner()
                    if let notice = state.planNotice
                    {
                        NoticeStrip(text: notice, colour: Theme.warn, symbol: "exclamationmark.triangle.fill")
                        {
                            Button("Dismiss") { state.planNotice = nil }.buttonStyle(StandardButtonStyle(small: true))
                        }
                    }
                }
                if !state.sidebarVisible, let news = state.updateNews { UpdateStrip(news: news) }
                //A wide screen is cut off instead of pushing the sidebar out
                screen.frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading).clipped()
            }
            .frame(minWidth: 0, maxWidth: .infinity)
        }
        .overlay
        {
            if let page = state.picker
            {
                (page == .menu ? Color.clear : Theme.scrim).contentShape(Rectangle()).onTapGesture { state.closePicker() }.accessibilityHidden(true)
            }
        }
        .background(Theme.window)
        .background(WindowHook())
        //Resizing never animates a panel
        .onGeometryChange(for: Bool.self) { $0.size.width < PanelLayout.WIDE_FROM } action: { state.setNarrow($0) }
        .foregroundStyle(Theme.text)
        .accentTint()
        .sheet(item: $state.viewedPicture) { PictureViewer(picture: $0).environmentObject(state) }
        .sheet(item: $state.viewedDocument) { DocumentViewer(document: $0).environmentObject(state) }
        .sheet(item: $state.pendingApproval)
        { approval in
            ToolApprovalSheet(approval: approval)
        }
        .sheet(isPresented: loadWarningShown)
        {
            LoadWarningSheet()
        }
        .sheet(item: $state.shownNews) { UpdateSheet(news: $0).environmentObject(state) }
        .alert(state.updateAnswer ?? "", isPresented: Binding(get: { state.updateAnswer != nil }, set: { if !$0 { state.updateAnswer = nil } }))
        {
            Button("OK") { state.updateAnswer = nil }
        }
        .modifier(PresetDialogs(state: state))
    }

    @ViewBuilder
    private var screen: some View
    {
        switch state.screen
        {
        case .chat: ChatScreen()
        case .discover: DiscoverScreen()
        case .models: ModelsScreen()
        case .tools: ToolsScreen()
        case .skills: SkillsScreen()
        case .developer: DeveloperScreen()
        case .settings: SettingsScreen()
        }
    }

    private var loadWarningShown: Binding<Bool>
    {
        Binding(
            get: { if case .needsConfirmation = state.loadState { return true } else { return false } },
            set: { shown in if !shown { state.declineLoad() } })
    }
}
