import SwiftUI
import AppKit
import UniformTypeIdentifiers

struct ImportButton: View
{
    @EnvironmentObject var state: AppState
    var title: String
    var link = false
    @State private var importing: URL?

    var body: some View
    {
        Group
        {
            if link { Button(title) { chooseFile() }.buttonStyle(BareButtonStyle(colour: Theme.accent)) }
            else { Button(title) { chooseFile() }.buttonStyle(StandardButtonStyle(large: true)) }
        }
        .disabled(state.isImporting)
        .confirmationDialog("Add \(importing?.lastPathComponent ?? "")", isPresented: Binding(get: { importing != nil }, set: { if !$0 { importing = nil } }))
        {
            Button("Copy it in") { bringIn(.copy) }
            Button("Move it in") { bringIn(.move) }
        }
        message:
        {
            Text("Copying leaves the original where it is. Moving takes it out of its present folder and needs no extra disk space. A model split into several files comes in whole either way.")
        }
    }

    private func chooseFile()
    {
        let panel = NSOpenPanel()
        panel.title = "Add a model file"
        panel.message = "Choose a model file, which ends in .gguf. For a model split into several files, choose any one of them."
        panel.allowedContentTypes = [UTType(filenameExtension: "gguf") ?? .data]
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        importing = url
    }

    private func bringIn(_ mode: ImportMode)
    {
        guard let url = importing else { return }
        importing = nil
        Task { await state.importModel(from: url, mode: mode) }
    }
}

struct ImportNotice: View
{
    @EnvironmentObject var state: AppState

    var body: some View
    {
        if state.isImporting { StatusWord(text: "Adding the file", colour: Theme.secondary, busy: true).padding(.top, Theme.SPACE.l) }
        if let model = state.models.first(where: { $0.url.path == state.importedModel?.path })
        {
            PageNote(text: "\(state.name(of: model)) was added.", colour: Theme.good, symbol: "checkmark.circle.fill")
            {
                Button("Open")
                {
                    state.importedModel = nil
                    state.screen = .chat
                    state.choose(model)
                }
                .buttonStyle(StandardButtonStyle(small: true))
                .help("Open it and go to the chat")
                Button("Dismiss") { state.importedModel = nil }.buttonStyle(StandardButtonStyle(small: true))
            }
        }
        if let notice = state.modelNotice
        {
            PageNote(text: notice, colour: Theme.bad)
            {
                Button("Dismiss") { state.modelNotice = nil }.buttonStyle(StandardButtonStyle(small: true))
            }
        }
    }
}
