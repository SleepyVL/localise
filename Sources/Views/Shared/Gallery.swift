import SwiftUI
import AppKit

//Draws every shared control in every state, so the look can be checked without using the app

struct GalleryView: View
{
    enum Page: String, CaseIterable
    {
        case tokens
        case controls
        case rows
        case blocks

        var height: CGFloat
        {
            switch self
            {
            case .tokens: return 760
            case .controls: return 1120
            case .rows: return 760
            case .blocks: return 860
            }
        }
    }

    static let WIDTH: CGFloat = 1280

    var page: Page

    var body: some View
    {
        Group
        {
            switch page
            {
            case .tokens: GalleryTokens()
            case .controls: GalleryControls()
            case .rows: GalleryRows()
            case .blocks: GalleryBlocks()
            }
        }
        .frame(width: Self.WIDTH, height: page.height, alignment: .topLeading)
        .background(Theme.window)
        .foregroundStyle(Theme.text)
        .tint(Theme.accent)
    }
}

private struct GalleryGroup<Content: View>: View
{
    var title: String
    @ViewBuilder var content: Content

    var body: some View
    {
        VStack(alignment: .leading, spacing: Theme.SPACE.m)
        {
            Text(title).font(Theme.heading).foregroundStyle(Theme.text)
            content
        }
    }
}

private struct Named<Content: View>: View
{
    var name: String
    var width: CGFloat = 130
    @ViewBuilder var content: Content

    var body: some View
    {
        HStack(spacing: Theme.SPACE.l)
        {
            Text(name).font(Theme.caption).foregroundStyle(Theme.tertiary).frame(width: width, alignment: .leading)
            content
        }
    }
}

private struct GalleryTokens: View
{
    private let surfaces: [(String, Color)] = [
        ("chrome", Theme.chrome), ("sidebar", Theme.sidebar), ("window", Theme.window),
        ("raised", Theme.raised), ("hover", Theme.hover), ("selected", Theme.selected)]
    private let lines: [(String, Color)] = [("line", Theme.line), ("lineStrong", Theme.lineStrong)]
    private let inks: [(String, Color)] = [
        ("text", Theme.text), ("secondary", Theme.secondary), ("tertiary", Theme.tertiary), ("disabled", Theme.disabled),
        ("accent", Theme.accent), ("good", Theme.good), ("warn", Theme.warn), ("bad", Theme.bad)]
    private let fills: [(String, Color)] = [
        ("accent", Theme.accent), ("accentPressed", Theme.accentPressed), ("onAccent", Theme.onAccent),
        ("good", Theme.good), ("warn", Theme.warn), ("bad", Theme.bad), ("scrim", Theme.scrim)]
    private let fonts: [(String, Font, String)] = [
        ("title", Theme.title, "Pane title 15 semibold"), ("heading", Theme.heading, "Engine log 13 semibold"),
        ("body", Theme.body, "Message text 13 regular"), ("label", Theme.label, "Row label 12 regular"),
        ("labelStrong", Theme.labelStrong, "Button label 12 medium"), ("caption", Theme.caption, "Second line 11 regular"),
        ("code", Theme.code, "read_file 12 mono"), ("figure", Theme.figure, "8,192 ctx · 41.8 tok/s 11 mono")]

    var body: some View
    {
        VStack(alignment: .leading, spacing: Theme.SPACE.xxl)
        {
            GalleryGroup(title: "Surfaces, lines and colours")
            {
                HStack(spacing: Theme.SPACE.m) { ForEach(surfaces, id: \.0) { swatch($0.0, $0.1) } }
                HStack(spacing: Theme.SPACE.m)
                {
                    ForEach(lines, id: \.0) { swatch($0.0, $0.1) }
                    ForEach(fills, id: \.0) { swatch($0.0, $0.1) }
                }
                HStack(spacing: Theme.SPACE.m)
                {
                    ForEach([("tint good", Theme.good), ("tint warn", Theme.warn), ("tint bad", Theme.bad)], id: \.0)
                    { name, colour in
                        swatch(name, Theme.tint(colour))
                    }
                }
            }
            GalleryGroup(title: "Every text level on every surface")
            {
                VStack(spacing: 0)
                {
                    ForEach(surfaces, id: \.0)
                    { surface in
                        HStack(spacing: 0)
                        {
                            Text(surface.0).font(Theme.figure).foregroundStyle(Theme.tertiary).frame(width: 90, alignment: .leading)
                            ForEach(inks, id: \.0)
                            { ink in
                                Text("\(ink.0) 8,192").font(Theme.label).foregroundStyle(ink.1).frame(width: 140, alignment: .leading)
                            }
                        }
                        .padding(.horizontal, Theme.SPACE.l)
                        .frame(height: Theme.ROW)
                        .background(surface.1)
                    }
                }
                .overlay(Rectangle().strokeBorder(Theme.line, lineWidth: 1))
                HStack(spacing: Theme.SPACE.m)
                {
                    Text("On the accent").font(Theme.labelStrong).foregroundStyle(Theme.onAccent)
                        .padding(.horizontal, Theme.CONTROL_INSET).frame(height: Theme.CONTROL).background(Theme.accent)
                    ForEach([("good on its tint", Theme.good), ("warn on its tint", Theme.warn), ("bad on its tint", Theme.bad)], id: \.0)
                    { name, colour in
                        Text(name).font(Theme.label).foregroundStyle(colour)
                            .padding(.horizontal, Theme.CONTROL_INSET).frame(height: Theme.CONTROL).background(Theme.tint(colour))
                    }
                }
            }
            HStack(alignment: .top, spacing: 48)
            {
                GalleryGroup(title: "Type")
                {
                    ForEach(fonts, id: \.0)
                    { name, font, sample in
                        Named(name: name, width: 90) { Text(sample).font(font).kerning(name == "title" ? Theme.TITLE_KERNING : 0) }
                    }
                    Named(name: "micro", width: 90) { Text("Section title 10 semibold").microText().foregroundStyle(Theme.tertiary) }
                }
                GalleryGroup(title: "Spacing")
                {
                    ForEach([Theme.SPACE.xxs, Theme.SPACE.xs, Theme.SPACE.s, Theme.SPACE.m, Theme.SPACE.l, Theme.SPACE.xl, Theme.SPACE.xxl], id: \.self)
                    { gap in
                        Named(name: "\(Int(gap))", width: 24) { Rectangle().fill(Theme.accent).frame(width: gap, height: 10) }
                    }
                }
                GalleryGroup(title: "Radii")
                {
                    ForEach([Theme.RADIUS_SMALL, Theme.RADIUS, Theme.RADIUS_LARGE], id: \.self)
                    { radius in
                        Named(name: "\(Int(radius))", width: 24)
                        {
                            RoundedRectangle(cornerRadius: radius, style: .continuous)
                                .fill(Theme.raised)
                                .overlay(RoundedRectangle(cornerRadius: radius, style: .continuous).strokeBorder(Theme.lineStrong, lineWidth: 1))
                                .frame(width: 72, height: 36)
                        }
                    }
                }
                GalleryGroup(title: "Symbols")
                {
                    ForEach([("rail 16", Theme.ICON.rail), ("bar 13", Theme.ICON.bar), ("row 12", Theme.ICON.row),
                             ("inline 11", Theme.ICON.inline), ("small 10", Theme.ICON.small), ("empty 20", Theme.ICON.empty)], id: \.0)
                    { name, size in
                        Named(name: name, width: 60)
                        {
                            Image(systemName: "wrench.and.screwdriver").font(.system(size: size, weight: .medium)).foregroundStyle(Theme.secondary)
                        }
                    }
                }
            }
        }
        .padding(Theme.SPACE.xxl)
    }

    private func swatch(_ name: String, _ colour: Color) -> some View
    {
        VStack(alignment: .leading, spacing: Theme.SPACE.xs)
        {
            Rectangle().fill(colour).frame(width: 128, height: 36).overlay(Rectangle().strokeBorder(Theme.lineStrong, lineWidth: 1))
            Text(name).font(Theme.figure).foregroundStyle(Theme.secondary)
        }
    }
}

private struct GalleryControls: View
{
    private let states: [(String, ControlState?)] = [
        ("Idle", nil), ("Hover", .hover), ("Pressed", .pressed), ("Focused", .focused), ("Disabled", .disabled)]
    @State private var empty = ""
    @State private var filled = "qwen3"
    @State private var port = "8642"
    @State private var on = true
    @State private var amount = 0.7
    @State private var choice = 0

    var body: some View
    {
        VStack(alignment: .leading, spacing: Theme.SPACE.xxl)
        {
            GalleryGroup(title: "Buttons in every state")
            {
                HStack(spacing: 0)
                {
                    Text("").frame(width: 142)
                    ForEach(states, id: \.0) { Text($0.0).microText().foregroundStyle(Theme.tertiary).frame(width: 150, alignment: .leading) }
                }
                stateRow("Primary") { Button("Load") { }.buttonStyle(PrimaryButtonStyle(forced: $0)) }
                stateRow("Primary, small") { Button("Download") { }.buttonStyle(PrimaryButtonStyle(small: true, forced: $0)) }
                stateRow("Standard") { Button("Close") { }.buttonStyle(StandardButtonStyle(forced: $0)) }
                stateRow("Standard, small") { Button("Download") { }.buttonStyle(StandardButtonStyle(small: true, forced: $0)) }
                stateRow("Standard, warning") { Button("Open anyway") { }.buttonStyle(StandardButtonStyle(colour: Theme.warn, forced: $0)) }
                stateRow("Standard, capsule")
                {
                    Button { } label: { Label("Jump to latest", systemImage: "arrow.down") }.buttonStyle(StandardButtonStyle(capsule: true, forced: $0))
                }
                stateRow("Bare, boxed") { Button("Show log") { }.buttonStyle(BareButtonStyle(boxed: true, forced: $0)) }
                stateRow("Bare") { Button("4 tools") { }.buttonStyle(BareButtonStyle(forced: $0)).font(Theme.caption) }
                stateRow("Bare, link") { Button("Reset") { }.buttonStyle(BareButtonStyle(colour: Theme.accent, forced: $0)).font(Theme.caption) }
                stateRow("Icon, top bar") { IconButton(symbol: "sidebar.right", help: "Hide settings panel", size: .bar, forced: $0) { } }
                stateRow("Icon, header") { IconButton(symbol: "plus", help: "New skill", size: .header, forced: $0) { } }
                stateRow("Icon, row") { IconButton(symbol: "doc.on.doc", help: "Copy", forced: $0) { } }
                stateRow("Icon, delete") { IconButton(symbol: "trash", help: "Delete", hoverColour: Theme.bad, forced: $0) { } }
                stateRow("Send") { SendButton(forced: $0) { } }
                stateRow("Stop") { SendButton(stopping: true, forced: $0) { } }
            }
            HStack(alignment: .top, spacing: 48)
            {
                GalleryGroup(title: "Fields")
                {
                    Named(name: "Search, empty") { SearchField(text: $empty, prompt: "Search chats").frame(width: 220) }
                    Named(name: "Search, 26 pt") { SearchField(text: $filled, prompt: "Search Hugging Face", height: Theme.CONTROL).frame(width: 220) }
                    Named(name: "Search, busy") { SearchField(text: $filled, prompt: "", height: Theme.CONTROL, busy: true).frame(width: 220) }
                    Named(name: "Field") { field(focused: false, invalid: false) }
                    Named(name: "Field, focused") { field(focused: true, invalid: false) }
                    Named(name: "Field, invalid") { field(focused: false, invalid: true) }
                    Named(name: "Field, strong") { Text("Message Qwen3-8B").font(Theme.body).foregroundStyle(Theme.tertiary).frame(width: 150, alignment: .leading)
                        .fieldBox(focused: false, strong: true, height: Theme.CONTROL, radius: Theme.RADIUS_LARGE) }
                }
                GalleryGroup(title: "Native controls, tinted")
                {
                    Named(name: "Switch", width: 70) { Toggle("", isOn: $on).toggleStyle(.switch).controlSize(.mini).labelsHidden() }
                    Named(name: "Slider", width: 70) { Slider(value: $amount).controlSize(.mini).frame(width: 150) }
                    Named(name: "Pop-up", width: 70)
                    {
                        Picker("", selection: $choice) { Text("Auto (8,192)").tag(0); Text("4,096").tag(1) }
                            .labelsHidden().controlSize(.small).frame(width: 150)
                    }
                    Named(name: "Spinner", width: 70) { ProgressView().controlSize(.mini) }
                }
                GalleryGroup(title: "Status")
                {
                    Named(name: "Ability", width: 80)
                    {
                        AbilityLabel(text: "Think", symbol: "brain", tone: .blue, help: "") { }
                        AbilityLabel(text: "Think", symbol: "brain", tone: .off, help: "") { }
                        AbilityLabel(text: "Vision", symbol: "eye", tone: .amber, help: "")
                        AbilityLabel(text: "Vision", symbol: "eye", tone: .dimmed, help: "") { }
                        AbilityLabel(text: "4 tools", symbol: "wrench.and.screwdriver", tone: .plain, help: "") { }
                        AbilityLabel(text: "4 tools", symbol: "wrench.and.screwdriver", tone: .plain, short: "4", size: .short, help: "") { }
                        AbilityLabel(text: "Vision", symbol: "eye", tone: .amber, size: .symbol, help: "")
                    }
                    Named(name: "Marks", width: 80) { AbilityMarks(abilities: GalleryData.abilities) }
                    Named(name: "Badge", width: 80)
                    {
                        Badge(text: "Fits", colour: Theme.good)
                        Badge(text: "Edited", colour: Theme.warn)
                        Badge(text: "Too big", colour: Theme.bad)
                    }
                    Named(name: "Fit, in a row", width: 80)
                    {
                        FitBadge(fit: .fits)
                        FitBadge(fit: .partly)
                        FitBadge(fit: .tooBig)
                        FitBadge(fit: .loaded)
                        FitBadge(fit: .unreadable)
                    }
                    Named(name: "Fit, alone", width: 80)
                    {
                        FitBadge(fit: .fits, chip: true)
                        FitBadge(fit: .partly, chip: true)
                        FitBadge(fit: .tooBig, chip: true)
                    }
                    Named(name: "Status word", width: 80)
                    {
                        StatusWord(text: "Waiting for you", colour: Theme.warn)
                        StatusWord(text: "Running", colour: Theme.secondary, busy: true)
                        StatusWord(text: "Done", colour: Theme.good)
                        StatusWord(text: "Failed", colour: Theme.bad)
                    }
                    Named(name: "Dot", width: 80)
                    {
                        StatusDot(colour: Theme.disabled, ring: true)
                        StatusDot(colour: Theme.tertiary, ring: true)
                        StatusDot(colour: Theme.warn, ring: true)
                        StatusDot(colour: Theme.accent)
                        StatusDot(colour: Theme.good)
                        StatusDot(colour: Theme.bad)
                    }
                }
            }
            GalleryGroup(title: "Bars, meters and the pulse trace")
            {
                HStack(alignment: .top, spacing: 48)
                {
                    VStack(alignment: .leading, spacing: Theme.SPACE.m)
                    {
                        Named(name: "Strip, progress") { strip(.progress(0.42)) }
                        Named(name: "Strip, memory 38%") { strip(.level(0.38)) }
                        Named(name: "Strip, memory 90%") { strip(.level(0.9)) }
                        Named(name: "Strip, over budget") { strip(.level(1.2)) }
                    }
                    VStack(alignment: .leading, spacing: Theme.SPACE.m)
                    {
                        Named(name: "Progress, 3 pt") { ProgressLine(fraction: 0.42).frame(width: 120) }
                        Named(name: "Memory, 4 pt") { ProgressLine(fraction: 0.38, colour: Theme.good, height: 4).frame(width: 120) }
                        Named(name: "Context meter") { ContextMeter(used: 1204, limit: 8192) }
                        Named(name: "Context, 85%") { ContextMeter(used: 6963, limit: 8192) }
                        Named(name: "Context, 97%") { ContextMeter(used: 7946, limit: 8192) }
                    }
                    VStack(alignment: .leading, spacing: Theme.SPACE.m)
                    {
                        Named(name: "Pulse, writing", width: 100)
                        {
                            PulseTrace(samples: GalleryData.speeds)
                            Text("41.8 tok/s").font(Theme.figure).foregroundStyle(Theme.secondary)
                        }
                        Named(name: "Pulse, starting", width: 100) { PulseTrace(samples: Array(GalleryData.speeds.prefix(9))) }
                        Named(name: "Pulse, idle", width: 100)
                        {
                            PulseTrace(samples: [])
                            Text("40.6 tok/s").font(Theme.figure).foregroundStyle(Theme.tertiary)
                        }
                    }
                }
            }
        }
        .padding(Theme.SPACE.xxl)
    }

    private func stateRow<Control: View>(_ name: String, @ViewBuilder control: @escaping (ControlState?) -> Control) -> some View
    {
        HStack(spacing: 0)
        {
            Text(name).font(Theme.caption).foregroundStyle(Theme.tertiary).frame(width: 142, alignment: .leading)
            ForEach(states, id: \.0)
            { state in
                control(state.1).frame(width: 150, alignment: .leading)
            }
        }
        .frame(height: 30)
    }

    private func field(focused: Bool, invalid: Bool) -> some View
    {
        TextField("", text: $port).textFieldStyle(.plain).font(Theme.code).frame(width: 56)
            .fieldBox(focused: focused, invalid: invalid, height: Theme.CONTROL_SMALL)
    }

    //Stands in for the model bar's field
    private func strip(_ mode: BarStrip.Mode) -> some View
    {
        let shape = RoundedRectangle(cornerRadius: Theme.RADIUS, style: .continuous)
        return Theme.raised
            .frame(width: 220, height: Theme.CONTROL)
            .overlay(alignment: .bottom) { BarStrip(mode: mode) }
            .clipShape(shape)
            .overlay(shape.strokeBorder(Theme.lineStrong, lineWidth: 1))
    }
}

private struct GalleryRows: View
{
    @State private var query = ""
    @State private var selection: Int? = 1
    private let columns = [
        DataColumn("File", .fill(min: 200)), DataColumn("Quant", .fixed(84)), DataColumn("Size", .fixed(76), trailing: true),
        DataColumn("Fit", .fixed(96)), DataColumn("", .fixed(150), trailing: true)]

    var body: some View
    {
        HStack(alignment: .top, spacing: 0)
        {
            VStack(spacing: 0)
            {
                SubHeader(inset: Theme.SPACE.m, divided: false)
                {
                    SearchField(text: $query, prompt: "Search chats")
                }
                trailing:
                {
                    IconButton(symbol: "square.and.pencil", help: "New chat", size: .header) { }
                }
                KeyList(order: Array(0 ..< GalleryData.chats.count), selection: $selection)
                {
                    ListGroupTitle(text: "Today")
                    ForEach(0 ..< 3, id: \.self) { chatRow($0, forced: $0 == 2 ? .hover : nil) }
                    ListGroupTitle(text: "Earlier")
                    ForEach(3 ..< GalleryData.chats.count, id: \.self) { chatRow($0, forced: nil) }
                    ListGroupTitle(text: "With a switch")
                    SwitchRow(isOn: .constant(true), selected: false, switchHelp: "Stop this server", action: { })
                    {
                        StatusDot(colour: Theme.good)
                        VStack(alignment: .leading, spacing: Theme.SPACE.xxs)
                        {
                            RowTitle(text: "files", font: Theme.labelStrong, bright: true)
                            Text("Running · 3 tools").font(Theme.caption).foregroundStyle(Theme.tertiary).lineLimit(1)
                        }
                    }
                    controls: { IconButton(symbol: "arrow.clockwise", help: "Restart this server") { } }
                    SwitchRow(isOn: .constant(false), selected: false, switchHelp: "Start this server", forced: .hover, action: { })
                    {
                        StatusDot(colour: Theme.tertiary, ring: true)
                        VStack(alignment: .leading, spacing: Theme.SPACE.xxs)
                        {
                            RowTitle(text: "a-server-with-a-long-name-that-has-to-be-cut-short", font: Theme.labelStrong, bright: true)
                            Text("Off").font(Theme.caption).foregroundStyle(Theme.tertiary).lineLimit(1)
                        }
                    }
                    ListGroupTitle(text: "Two lines, ruled")
                    ForEach(0 ..< 3, id: \.self)
                    { index in
                        ListRow(selected: index == 0, height: Theme.ROW_TALL, hairline: true, forced: index == 1 ? .hover : nil, action: { })
                        {
                            VStack(alignment: .leading, spacing: Theme.SPACE.xxs)
                            {
                                RowTitle(text: GalleryData.models[index].0, font: Theme.labelStrong, bright: true)
                                RowFigure(text: GalleryData.models[index].1)
                            }
                            Spacer(minLength: 0)
                            FitBadge(fit: GalleryData.models[index].2)
                        }
                    }
                }
            }
            .frame(width: Theme.LIST_WIDTH)
            .background(Theme.sidebar)
            Hairline(vertical: true)

            VStack(spacing: 0)
            {
                PaneHeader(title: "Qwen3-8B-GGUF", prefix: "unsloth/", subtitle: "Fit is checked against 18.0 GB of this Mac's memory.")
                {
                    Button("Open on Hugging Face") { }.buttonStyle(StandardButtonStyle(small: true))
                }
                DataTableHeader(columns: columns)
                ForEach(GalleryData.files.indices, id: \.self)
                { index in
                    let file = GalleryData.files[index]
                    DataTableRow(forced: index == 1 ? .hover : nil)
                    {
                        DataCell(columns[0])
                        {
                            Text(file.name).font(Theme.code)
                            if index == 1 { Text("Best that fits").font(Theme.caption).foregroundStyle(Theme.accent) }
                        }
                        DataCell(columns[1]) { Text(file.quant).font(Theme.figure).foregroundStyle(Theme.secondary) }
                        DataCell(columns[2]) { Text(file.size).font(Theme.figure) }
                        DataCell(columns[3]) { FitBadge(fit: file.fit) }
                        DataCell(columns[4])
                        {
                            if index == 0 { Text("Downloaded").font(Theme.caption).foregroundStyle(Theme.good) }
                            else if index == 1 { Button("Download") { }.buttonStyle(PrimaryButtonStyle(small: true)) }
                            else if index == 2
                            {
                                Text("42%").font(Theme.figure).foregroundStyle(Theme.secondary)
                                ProgressLine(fraction: 0.42).frame(width: 64)
                            }
                            else { Button("Download") { }.buttonStyle(StandardButtonStyle(small: true)) }
                        }
                    }
                }
                SubHeader
                {
                    Text("Engine log").font(Theme.heading)
                    Text("212 lines").font(Theme.figure).foregroundStyle(Theme.tertiary)
                }
                trailing:
                {
                    Button("Copy") { }.buttonStyle(StandardButtonStyle(small: true))
                }
                .padding(.top, Theme.SPACE.xxl)
                Spacer(minLength: 0)
                VStack(spacing: 0)
                {
                    Hairline()
                    HStack(spacing: Theme.SPACE.m)
                    {
                        Text("Downloads").microText().foregroundStyle(Theme.tertiary)
                        Text("2").font(Theme.figure).foregroundStyle(Theme.tertiary)
                        Spacer()
                    }
                    .padding(.horizontal, Theme.SPACE.xl)
                    .frame(height: Theme.ROW)
                    DownloadLine(name: "Qwen3-8B-Q8_0.gguf", status: "3.7 of 8.7 GB · 24 MB/s · 3 min left", fraction: 0.42)
                    {
                        IconButton(symbol: "pause.fill", help: "Pause") { }
                        IconButton(symbol: "xmark", help: "Cancel and delete the part file") { }
                    }
                    DownloadLine(name: "gemma-3-12b-it-Q5_K_M.gguf", status: "Paused at 1.2 of 8.4 GB", statusColour: Theme.warn, fraction: 0.14, barColour: Theme.warn)
                    {
                        IconButton(symbol: "play.fill", help: "Resume") { }
                        IconButton(symbol: "xmark", help: "Cancel and delete the part file") { }
                    }
                }
                .background(Theme.sidebar)
            }
            .frame(maxWidth: .infinity)
            Hairline(vertical: true)

            VStack(alignment: .leading, spacing: 0)
            {
                SectionHeader(title: "Memory", divided: false)
                FitBadge(fit: .fits, chip: true).padding(.bottom, Theme.SPACE.xs)
                MemoryBreakdown(estimate: GalleryData.estimate, budget: GalleryData.budget)
                SectionHeader(title: "Sampling")
                {
                    Button("Reset") { }.buttonStyle(BareButtonStyle(colour: Theme.accent))
                }
                KeyValueRow(label: "Temperature", value: "0.70", valueColour: Theme.tertiary)
                KeyValueRow(label: "Top-p", value: "0.90")
                SectionHeader(title: "Sent with each message")
                KeyValueRow(label: "Tools", value: "4 definitions")
                KeyValueRow(label: "Skills", value: "2 names · about 86 tokens")
                SectionHeader(title: "Engine")
                KeyValueRow(label: "Name", value: "macos-arm64-metal", labelWidth: 96)
                KeyValueRow(label: "Backend", value: "metal", labelWidth: 96)
                KeyValueRow(label: "Port")
                {
                    Text("8642").font(Theme.code).frame(width: 56, alignment: .leading).fieldBox(focused: false, height: Theme.CONTROL_SMALL)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, Theme.SPACE.l)
            .padding(.top, Theme.SPACE.xs)
            .frame(width: Theme.INSPECTOR_WIDTH)
            .background(Theme.sidebar)
        }
    }

    private func chatRow(_ index: Int, forced: ControlState?) -> some View
    {
        ListRow(selected: selection == index, forced: forced, action: { selection = index })
        {
            RowTitle(text: GalleryData.chats[index].0)
            Spacer(minLength: 0)
            RowFigure(text: GalleryData.chats[index].1)
        }
        .id(index)
    }
}

private struct GalleryBlocks: View
{
    var body: some View
    {
        HStack(alignment: .top, spacing: 0)
        {
            VStack(alignment: .leading, spacing: Theme.SPACE.m)
            {
                Text("Blocks in the transcript").font(Theme.heading)
                DisclosureBlock
                {
                    Text("Reasoning").font(Theme.labelStrong).foregroundStyle(Theme.secondary)
                    Text("36 words").font(Theme.figure).foregroundStyle(Theme.tertiary)
                }
                content: { EmptyView() }
                DisclosureBlock(startsOpen: true)
                {
                    Text("Reasoning").font(Theme.labelStrong).foregroundStyle(Theme.secondary)
                    Text("36 words").font(Theme.figure).foregroundStyle(Theme.tertiary)
                }
                content:
                {
                    Text("The user wants a ring buffer. A fixed array, a head index and a count are enough. Overwrite the oldest value when it is full, and keep the explanation short.")
                        .font(Theme.label).foregroundStyle(Theme.secondary).lineSpacing(3)
                }
                ToolCard(server: "files", tool: "write_file", arguments: GalleryData.writeArguments, status: .waiting)
                ToolCard(server: "files", tool: "read_file", arguments: GalleryData.readArguments, status: .running)
                ToolCard(server: "files", tool: "read_file", arguments: GalleryData.readArguments, status: .done, result: GalleryData.result)
                ToolCard(server: "files", tool: "write_file", arguments: GalleryData.writeArguments, status: .denied)
                ToolCard(server: "search", tool: "web_search", arguments: "{\"query\":\"llama.cpp flash attention vulkan\"}", status: .failed, result: "The server did not answer.")
                ToolCard(server: "files", tool: "list_folder", arguments: "", status: .queued)
                ToolCard(server: "files", tool: "write_file", arguments: GalleryData.writeArguments, status: .notRun, note: "Not run, because an earlier call was denied.")
                ToolCard(server: "files", tool: "read_file", arguments: GalleryData.readArguments, status: .done, statusWord: "Done in 0.4 s", result: GalleryData.result,
                         note: "This result is long. The model is sent the first part of it.", noteColour: Theme.warn, startsOpen: true)
                NoticeStrip(text: "The engine stopped answering. Reload the model and try again.", symbol: "exclamationmark.triangle.fill", block: true)
                {
                    Button("Retry") { }.buttonStyle(StandardButtonStyle(small: true))
                }
                Text("The failure strip").font(Theme.heading).padding(.top, Theme.SPACE.l)
                NoticeStrip(text: "llama-server exited with code 1: failed to allocate 11.6 GB on the graphics card")
                {
                    Button("Show log") { }.buttonStyle(StandardButtonStyle(small: true))
                    Button("Dismiss") { }.buttonStyle(StandardButtonStyle(small: true))
                }
                .padding(.horizontal, -Theme.SPACE.xxl)
                Spacer(minLength: 0)
            }
            .padding(Theme.SPACE.xxl)
            .frame(width: 700)
            Hairline(vertical: true)
            VStack(spacing: 0)
            {
                EmptyBlock(title: "No models yet", detail: "Download one from Hugging Face, or import a GGUF file you already have.", mark: true)
                {
                    Button("Browse models") { }.buttonStyle(PrimaryButtonStyle())
                    Button("Import a GGUF file…") { }.buttonStyle(StandardButtonStyle())
                }
                facts:
                {
                    SectionTitle(text: "This Mac").padding(.bottom, Theme.SPACE.xs)
                    KeyValueRow(label: "Memory", value: "24 GB")
                    KeyValueRow(label: "Engine", value: "Metal b10809")
                    KeyValueRow(label: "Room for models", value: "18.0 GB")
                }
                .frame(height: 440)
                Hairline()
                EmptyBlock(title: "No skills yet", detail: "A skill is a folder with a SKILL.md file: a name, one line saying when to use it, and instructions.", placement: .corner)
                {
                    Button("New skill") { }.buttonStyle(PrimaryButtonStyle())
                    Button("Import…") { }.buttonStyle(StandardButtonStyle())
                }
                .background(Theme.sidebar)
            }
        }
    }
}

//Made up figures for the gallery
private enum GalleryData
{
    static var abilities: ModelAbilities
    {
        var all = ModelAbilities()
        all.vision = .ready
        all.thinks = true
        all.usesTools = true
        return all
    }

    static let chats: [(String, String)] = [
        ("Ring buffer in Swift", "58m"), ("Explain attention heads like I am ten", "2h"), ("Why is my SwiftUI list slow when it scrolls", "1d"),
        ("Regex for UK postcodes", "3d"), ("Proxmox backup plan", "2w"), ("Summarise this lecture transcript", "3w")]
    static let models: [(String, String, Fit)] = [
        ("Qwen3-8B-Q4_K_M", "Q4_K_M  5.0 GB", .loaded), ("gemma-3-12b-it-Q5_K_M", "Q5_K_M  8.4 GB", .fits),
        ("Llama-3.3-70B-Instruct", "Q4_K_M  42.5 GB", .tooBig)]
    static let files: [(name: String, quant: String, size: String, fit: Fit)] = [
        ("Qwen3-8B-Q4_K_M.gguf", "Q4_K_M", "5.0 GB", .fits), ("Qwen3-8B-Q6_K.gguf", "Q6_K", "6.7 GB", .fits),
        ("Qwen3-8B-Q8_0.gguf", "Q8_0", "8.7 GB", .fits), ("BF16/Qwen3-8B-BF16.gguf", "BF16", "16.4 GB", .partly),
        ("F32/Qwen3-8B-F32.gguf", "F32", "32.8 GB", .tooBig)]
    static let budget = MemoryBudget(ramBytes: 24_000_000_000, gpuBytes: 18_000_000_000, unified: true)
    static let estimate = LoadEstimate(contextLength: 8192, gpuLayers: 37, totalLayers: 37, weightsBytes: 5_000_000_000,
                                       contextBytes: 1_200_000_000, overheadBytes: 537_000_000, gpuBytes: 6_800_000_000,
                                       ramBytes: 0, verdict: .fitsOnGPU)
    static let readArguments = "{\"path\":\"notes/todo.md\"}"
    static let writeArguments = "{\"path\":\"notes/todo.md\",\"content\":\"# Downloader\\n- show the time remaining\"}"
    static let result = "# Downloader\n- [x] resume after a restart\n- [ ] show the time remaining\n- [ ] retry when the connection drops"
    static let speeds: [Double] = (0 ..< 48).map
    { index in
        let position = Double(index)
        let wobble: Double = 6 * sin(position * 0.7) + 3 * cos(position * 1.9)
        let start: Double = index < 3 ? position * 10 - 30 : 0
        return 36 + wobble + start
    }
}

//The window stays off screen, so this can run while the Mac is in use
@MainActor
enum Gallery
{
    //A normal window is pushed back onto the screen
    private final class OffscreenWindow: NSWindow
    {
        override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect
        {
            frameRect
        }
    }

    static let appearances: [(name: String, appearance: NSAppearance.Name, contrast: Bool)] = [
        ("dark", .darkAqua, false), ("light", .aqua, false), ("dark-contrast", .darkAqua, true), ("light-contrast", .aqua, true)]

    static func run(folder: URL)
    {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory) //No Dock icon and no stealing the keyboard
        Task
        { @MainActor in
            await render(to: folder)
            exit(0)
        }
        app.run()
    }

    static func render(to folder: URL) async
    {
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for look in appearances
        {
            Theme.contrastOverride = look.contrast ? true : nil
            for page in GalleryView.Page.allCases
            {
                //Increase Contrast only changes hairlines and captions, so two pages are enough
                if look.contrast && page != .tokens && page != .rows { continue }
                await save(GalleryView(page: page), size: NSSize(width: GalleryView.WIDTH, height: page.height),
                           appearance: look.appearance, to: folder.appendingPathComponent("gallery-\(page.rawValue)-\(look.name).png"))
            }
        }
        Theme.contrastOverride = nil
        print("Saved the gallery to \(folder.path)")
    }

    static func save<Content: View>(_ view: Content, size: NSSize, appearance: NSAppearance.Name, to file: URL) async
    {
        let window = OffscreenWindow(contentRect: NSRect(x: -6000, y: -6000, width: size.width, height: size.height),
                                     styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: appearance)
        let host = NSHostingView(rootView: view)
        host.sizingOptions = []
        host.frame = NSRect(origin: .zero, size: size)
        window.contentView = host
        window.orderBack(nil)
        try? await Task.sleep(nanoseconds: 400_000_000) //Lets the view settle
        host.layoutSubtreeIfNeeded()
        if let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds)
        {
            host.cacheDisplay(in: host.bounds, to: bitmap)
            if let data = bitmap.representation(using: .png, properties: [:])
            {
                try? data.write(to: file)
                print("saved \(file.lastPathComponent)  \(bitmap.pixelsWide)x\(bitmap.pixelsHigh)")
            }
        }
        window.close()
    }
}
