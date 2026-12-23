import SwiftUI
import AppKit

//Only the name and description of a skill go in the system prompt. The model reads the rest when it needs it

struct SkillsScreen: View
{
    private enum Field
    {
        case name
        case description
        case instructions
    }

    enum Place
    {
        case list
        case skill
        case creating
        case editing
    }

    @EnvironmentObject var state: AppState
    @State private var selected: String?
    @State private var place = Self.opensOn
    static var opensOn = Place.list //The snapshots change this
    @State private var name = ""
    @State private var description = ""
    @State private var bodyText = ""
    @State private var message: String?
    @State private var problem: String?
    @State private var filter = ""
    @State private var deleting: Skill?
    @FocusState private var focus: Field?

    private var shown: [Skill]
    {
        if filter.isEmpty { return state.skills }
        return state.skills.filter { $0.name.localizedCaseInsensitiveContains(filter) || $0.description.localizedCaseInsensitiveContains(filter) }
    }

    private var current: Skill?
    {
        state.skills.first { $0.id == selected }
    }

    var body: some View
    {
        Group
        {
            switch place
            {
            case .creating, .editing: form
            case .skill:
                if let skill = current { page(skill) } else { list }
            case .list: list
            }
        }
        .onAppear
        {
            state.refreshSkills()
            if place == .skill && selected == nil { selected = state.skills.first?.id }
        }
        .alert("Delete \(deleting?.name ?? "this skill")?", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }))
        {
            Button("Delete", role: .destructive)
            {
                if let skill = deleting { remove(skill) }
                deleting = nil
            }
            Button("Cancel", role: .cancel) { deleting = nil }
        }
        message:
        {
            Text("Its folder is removed from disk. It cannot be undone.")
        }
    }

    private var summary: String
    {
        let on = state.enabledSkills
        if on.isEmpty { return "None is on, so nothing about skills is sent to the model." }
        return "\(on.count) of \(state.skills.count) on. Their names and what they are for take \(PageWords.share(state.skillTokenCost, of: state.loadedModel?.contextLength)). The rest is read only when it is needed."
    }

    @ViewBuilder
    private var list: some View
    {
        let (on, off) = (shown.filter { isOn($0) }, shown.filter { !isOn($0) })
        Page(title: "Skills", detail: "A skill is a set of instructions for a type of job. Switch on the ones you want and the model uses them when they fit.")
        {
            if state.skills.count > 8
            {
                SearchField(text: $filter, prompt: "Search \(state.skills.count) skills", height: SearchField.PAGE).padding(.top, Theme.SPACE.xl)
            }
            if let message { notice(message) }
            if state.skills.isEmpty
            {
                PageText("There are none on this Mac yet. A skill is a folder with a SKILL.md file in it: a name, one line saying when to use it, and instructions.").padding(.top, Theme.SPACE.xl)
            }
            else if shown.isEmpty { PageText("No skill mentions \"\(filter)\".").padding(.top, Theme.SPACE.xl) }
            PageList(order: (on + off).map(\.id), selection: $selected, onOpen: { open($0) }, onDelete: { id in deleting = state.skills.first { $0.id == id } })
            {
                if !on.isEmpty { PageSection(title: "On") { ForEach(on) { skill in row(skill).id(skill.id) } } }
                if !off.isEmpty { PageSection(title: "Off") { ForEach(off) { skill in row(skill).id(skill.id) } } }
            }
            if !state.skills.isEmpty { PageText(summary, colour: Theme.tertiary, small: true).padding(.top, Theme.SPACE.l) }
            PageButtons
            {
                Button("New skill") { startCreating() }.buttonStyle(StandardButtonStyle(large: true))
                Button("Add skills from this Mac…") { importFolder() }.buttonStyle(StandardButtonStyle(large: true))
            }
        }
    }

    private func notice(_ text: String) -> some View
    {
        PageNote(text: text, colour: Theme.accent, symbol: "info.circle.fill") { Button("Dismiss") { message = nil }.buttonStyle(StandardButtonStyle(small: true)) }
    }

    private func isOn(_ skill: Skill) -> Bool { state.settings.enabledSkills.contains(skill.folderName) }

    private func toggle(_ skill: Skill) -> some View
    {
        PageSwitch(isOn: Binding(get: { isOn(skill) }, set: { state.setSkill(skill.folderName, enabled: $0) }), name: PageWords.skill(skill.name))
            .help(isOn(skill) ? "On: its name and description go with every chat" : "Off: the model does not know about it")
    }

    private func row(_ skill: Skill) -> some View
    {
        ListRow(selected: selected == skill.id, height: Theme.PAGE_ROW, action: { open(skill.id) })
        {
            VStack(alignment: .leading, spacing: Theme.SPACE.xxs)
            {
                RowTitle(text: PageWords.skill(skill.name), font: Theme.body.weight(.medium), bright: true)
                Text(skill.description.isEmpty ? "No description" : PageWords.firstSentence(skill.description))
                    .font(Theme.label).foregroundStyle(Theme.tertiary).lineLimit(1).truncationMode(.tail)
            }
            Spacer(minLength: 60) //Room for the switch, which is drawn over the row so it gets its own clicks
        }
        .padding(.horizontal, -Theme.SPACE.s)
        .overlay(alignment: .trailing) { toggle(skill).padding(.trailing, Theme.SPACE.xs) }
        .overlay(alignment: .bottom) { Hairline() }
        .help(skill.description)
    }

    private func open(_ id: String)
    {
        selected = id
        place = .skill
    }

    private func page(_ skill: Skill) -> some View
    {
        Page(title: PageWords.skill(skill.name), detail: skill.description.isEmpty ? "It has no description, so the model cannot tell when to use it." : skill.description, back: PageBack("Skills") { place = .list })
        {
            if skill.description.count > SkillPrompt.DESCRIPTION_LIMIT
            {
                PageText("That is long, so the model is shown only the first \(SkillPrompt.DESCRIPTION_LIMIT) characters or so. Put when to use the skill first.", colour: Theme.tertiary, small: true)
                    .padding(.top, Theme.SPACE.s)
            }
            HStack(spacing: Theme.SPACE.m)
            {
                Text(isOn(skill) ? "On" : "Off").font(Theme.body).foregroundStyle(Theme.secondary).accessibilityHidden(true)
                toggle(skill)
                Spacer(minLength: 0)
                Button("Edit") { startEditing(skill) }.buttonStyle(StandardButtonStyle())
                Button("Show in Finder") { NSWorkspace.shared.open(skill.folder) }.buttonStyle(StandardButtonStyle()).help((skill.folder.path as NSString).abbreviatingWithTildeInPath)
                Button("Delete…") { deleting = skill }.buttonStyle(StandardButtonStyle(colour: Theme.bad))
            }
            .padding(.top, Theme.SPACE.xl)
            if let message { notice(message) }
            ForEach(skill.notes, id: \.self) { note in PageNote(text: note) }
            PageSection(title: "What it takes") { costs(skill).padding(.top, Theme.SPACE.m) }
            if !skill.files.isEmpty { PageSection(title: "Other files") { files(skill).padding(.top, Theme.SPACE.m) } }
            PageSection(title: "Instructions") { MarkdownView(text: skill.body).padding(.top, Theme.SPACE.l) }
        }
    }

    private func costs(_ skill: Skill) -> some View
    {
        let (line, whole) = (SkillPrompt.tokenEstimate(for: skill), SkillPrompt.bodyTokenEstimate(skill))
        return VStack(alignment: .leading, spacing: 0)
        {
            DetailRow("In every chat", isOn(skill) ? "about \(Figures.count(line)) tokens" : "nothing while it is off")
            DetailRow("When the model reads it", "about \(Figures.count(whole)) tokens")
            DetailRow("Name the model sees", skill.name, code: true)
            if let context = state.loadedModel?.contextLength, context > 0, whole > context / 2
            {
                PageText("Reading it takes more than half of the open model's memory for a chat, which is \(Figures.count(context)) tokens.", colour: Theme.warn, small: true).padding(.top, Theme.SPACE.xs)
            }
        }
    }

    private func files(_ skill: Skill) -> some View
    {
        VStack(alignment: .leading, spacing: Theme.SPACE.xs)
        {
            PageText("The model can read these when the instructions point to them. Localise never runs anything in a skill.", colour: Theme.tertiary, small: true)
            ForEach(skill.files.prefix(12), id: \.self)
            { file in
                Text(file).font(Theme.figure).foregroundStyle(Theme.secondary).lineLimit(1).truncationMode(.middle)
            }
            if skill.files.count > 12 { PageText("and \(skill.files.count - 12) more", colour: Theme.tertiary, small: true) }
        }
    }

    private var form: some View
    {
        Page(title: place == .creating ? "New skill" : "Edit skill", back: PageBack(place == .creating ? "Skills" : PageWords.skill(current?.name ?? "Skills")) { leaveForm() })
        {
            if let problem { PageNote(text: problem, colour: Theme.bad) }
            label("Name", "Short, such as meeting-notes")
            TextField("", text: $name, prompt: Text("short-name-like-this").foregroundStyle(Theme.tertiary)).textFieldStyle(.plain).font(Theme.code)
                .accessibilityLabel("Name")
                .focused($focus, equals: .name)
                .fieldBox(focused: focus == .name, height: Theme.BUTTON)
            label("When to use it", "One line. It is all the model sees until it opens the skill")
            TextField("", text: $description, prompt: Text("Use when the user asks for…").foregroundStyle(Theme.tertiary)).textFieldStyle(.plain).font(Theme.body)
                .accessibilityLabel("When to use it")
                .focused($focus, equals: .description)
                .fieldBox(focused: focus == .description, height: Theme.BUTTON)
            label("Instructions", "What the model should do")
            TextEditor(text: $bodyText)
                .accessibilityLabel("Instructions")
                .font(Theme.code)
                .scrollContentBackground(.hidden)
                .focused($focus, equals: .instructions)
                .frame(height: 300)
                .fieldBox(focused: focus == .instructions, padding: Theme.SPACE.m)
            PageButtons
            {
                Button("Save") { save() }
                    .buttonStyle(PrimaryButtonStyle(large: true))
                    .disabled(name.trimmingCharacters(in: .whitespaces).isEmpty || description.trimmingCharacters(in: .whitespaces).isEmpty)
                Button("Cancel") { leaveForm() }.buttonStyle(StandardButtonStyle(large: true)).keyboardShortcut(.cancelAction)
            }
        }
    }

    private func label(_ title: String, _ help: String) -> some View
    {
        VStack(alignment: .leading, spacing: Theme.SPACE.xxs)
        {
            Text(title).font(Theme.body.weight(.medium)).foregroundStyle(Theme.text)
            Text(help).font(Theme.label).foregroundStyle(Theme.tertiary)
        }
        .padding(.top, Theme.SPACE.xl)
        .padding(.bottom, Theme.SPACE.s)
        .accessibilityHidden(true)
    }

    private func leaveForm()
    {
        problem = nil
        place = place == .editing ? .skill : .list
    }

    private func startCreating()
    {
        (name, description, bodyText, problem, message) = ("", "", "", nil, nil)
        place = .creating
        focus = .name
    }

    private func startEditing(_ skill: Skill)
    {
        (name, description, bodyText, problem, message) = (skill.name, skill.description, skill.body, nil, nil)
        place = .editing
    }

    //What could not be saved stays in the form
    private func save()
    {
        if place == .creating
        {
            let before = Set(state.skills.map(\.id))
            problem = state.createSkill(name: name, description: description, body: bodyText)
            if problem != nil { return }
            //Names are not unique, so find the folder that was not there before
            selected = state.skills.first { !before.contains($0.id) }?.id ?? selected
            message = "Saved and switched on."
        }
        else if let skill = current
        {
            problem = state.updateSkill(skill, name: name, description: description, body: bodyText)
            if problem != nil { return }
        }
        place = current == nil ? .list : .skill
    }

    private func remove(_ skill: Skill)
    {
        let order = (shown.filter { isOn($0) } + shown.filter { !isOn($0) }).map(\.id)
        let next = KeyList<String, EmptyView>.step(from: skill.id, in: order, by: 1) ?? KeyList<String, EmptyView>.step(from: skill.id, in: order, by: -1)
        state.deleteSkill(skill)
        selected = next == skill.id ? nil : next
        place = .list
    }

    private func importFolder()
    {
        let panel = NSOpenPanel()
        panel.title = "Import skills"
        panel.message = "Choose one skill folder, or a folder that holds several."
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.showsHiddenFiles = true
        guard panel.runModal() == .OK, let url = panel.url else { return }
        message = state.importSkills(from: url)
        place = .list
    }
}
