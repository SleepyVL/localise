import SwiftUI

//The parts that every screen except the chat is made of

struct PageBack
{
    var title: String
    var action: () -> Void

    init(_ title: String, _ action: @escaping () -> Void)
    {
        self.title = title
        self.action = action
    }
}

struct Page<Content: View>: View
{
    var title: String
    var detail: String? = nil
    var back: PageBack? = nil
    @ViewBuilder var content: Content

    var body: some View
    {
        PageScroll
        {
            PageTop(title: title, detail: detail, back: back)
            content
        }
    }
}

//The column alone, for a page that draws its own top
struct PageScroll<Content: View>: View
{
    @ViewBuilder var content: Content

    var body: some View
    {
        ScrollViewReader
        { proxy in
            ScrollView
            {
                VStack(alignment: .leading, spacing: 0) { content }
                    .frame(maxWidth: Theme.PAGE_WIDTH, alignment: .leading)
                    .padding(.horizontal, Theme.PAGE_INSET)
                    .padding(.top, Theme.SPACE.xxl)
                    .padding(.bottom, 2 * Theme.SPACE.xxl)
                    .frame(maxWidth: .infinity)
            }
            .environment(\.pageScroll, PageScrollAction { id in proxy.scrollTo(id) })
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Theme.window)
    }
}

struct PageTop: View
{
    var title: String
    var detail: String? = nil
    var back: PageBack? = nil

    var body: some View
    {
        VStack(alignment: .leading, spacing: 0)
        {
            if let back { BackButton(back: back).padding(.bottom, Theme.SPACE.m) }
            Text(title).font(Theme.pageTitle).kerning(-0.3).foregroundStyle(Theme.text).accessibilityAddTraits(.isHeader)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
            if let detail { PageText(detail).padding(.top, Theme.SPACE.s) }
        }
    }
}

struct BackButton: View
{
    var back: PageBack

    var body: some View
    {
        Button(action: back.action)
        {
            HStack(spacing: Theme.SPACE.xs)
            {
                Image(systemName: "chevron.left").font(.system(size: Theme.ICON.small, weight: .semibold))
                Text(back.title).font(Theme.body)
            }
        }
        .buttonStyle(BareButtonStyle(colour: Theme.accent))
        .accessibilityLabel("Back to \(back.title)")
        .help("Back to \(back.title)")
    }
}

struct PageText: View
{
    var text: String
    var colour: Color = Theme.secondary
    var small = false

    init(_ text: String, colour: Color = Theme.secondary, small: Bool = false)
    {
        self.text = text
        self.colour = colour
        self.small = small
    }

    var body: some View
    {
        Text(text).font(small ? Theme.label : Theme.body).foregroundStyle(colour).lineSpacing(small ? 1 : 2)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: 520, alignment: .leading)
    }
}

struct PageSection<Content: View>: View
{
    var title: String
    @ViewBuilder var content: Content

    var body: some View
    {
        VStack(alignment: .leading, spacing: 0)
        {
            Text(title).font(Theme.heading).foregroundStyle(Theme.text).accessibilityAddTraits(.isHeader)
                .padding(.top, 28).padding(.bottom, Theme.SPACE.m)
            Hairline()
            content
        }
    }
}

//Passing folded adds a Details button that opens the rest under the row
struct PageRow<Trailing: View, Folded: View>: View
{
    var symbol: String? = nil
    var title: String
    var detail: String? = nil
    var detailColour: Color = Theme.tertiary
    var readsPictures = false
    var foldName = "Details"
    var isOpen: Binding<Bool>? = nil //When given, there is no Details button and something else opens the row
    var folded: (() -> Folded)?
    @ViewBuilder var trailing: Trailing
    @State private var open = false
    @Environment(\.foldsOpen) private var foldsOpen

    init(symbol: String? = nil, title: String, detail: String? = nil, detailColour: Color = Theme.tertiary, readsPictures: Bool = false,
         foldName: String = "Details", isOpen: Binding<Bool>? = nil, @ViewBuilder folded: @escaping () -> Folded, @ViewBuilder trailing: () -> Trailing)
    {
        self.symbol = symbol
        self.title = title
        self.detail = detail
        self.detailColour = detailColour
        self.readsPictures = readsPictures
        self.foldName = foldName
        self.isOpen = isOpen
        self.folded = folded
        self.trailing = trailing()
    }

    var body: some View
    {
        VStack(alignment: .leading, spacing: 0)
        {
            HStack(spacing: Theme.SPACE.l)
            {
                if let symbol
                {
                    Image(systemName: symbol).font(.system(size: Theme.ICON.bar)).foregroundStyle(Theme.secondary).frame(width: 20)
                        .accessibilityHidden(true)
                }
                VStack(alignment: .leading, spacing: Theme.SPACE.xxs)
                {
                    HStack(spacing: Theme.SPACE.m)
                    {
                        Text(title).font(Theme.body.weight(.medium)).foregroundStyle(Theme.text).lineLimit(1).truncationMode(.middle).help(title)
                        if readsPictures { ReadsPictures() }
                    }
                    if let detail
                    {
                        Text(detail).font(Theme.label).foregroundStyle(detailColour).lineLimit(3).fixedSize(horizontal: false, vertical: true)
                    }
                    if folded != nil && isOpen == nil { FoldButton(name: foldName, about: title, open: $open).padding(.top, Theme.SPACE.xxs) }
                }
                Spacer(minLength: 0)
                HStack(spacing: Theme.SPACE.l) { trailing }
            }
            if foldsOpen || (isOpen?.wrappedValue ?? open), let folded
            {
                FadeIn { folded() }
                    .padding(.leading, symbol == nil ? 0 : 20 + Theme.SPACE.l)
                    .padding(.top, Theme.SPACE.m)
                    .padding(.bottom, Theme.SPACE.xs)
            }
        }
        .padding(.horizontal, Theme.SPACE.xs)
        .padding(.vertical, Theme.SPACE.l)
        .frame(maxWidth: .infinity, minHeight: Theme.PAGE_ROW, alignment: .leading)
        .overlay(alignment: .bottom) { Hairline() }
    }
}

extension PageRow where Folded == EmptyView
{
    init(symbol: String? = nil, title: String, detail: String? = nil, detailColour: Color = Theme.tertiary, readsPictures: Bool = false,
         @ViewBuilder trailing: () -> Trailing)
    {
        self.symbol = symbol
        self.title = title
        self.detail = detail
        self.detailColour = detailColour
        self.readsPictures = readsPictures
        self.folded = nil
        self.trailing = trailing()
    }
}

struct FoldButton: View
{
    var name: String
    var about = "" //What it belongs to, for VoiceOver
    @Binding var open: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View
    {
        Button { open.toggle() }
        label:
        {
            HStack(spacing: Theme.SPACE.xs)
            {
                Image(systemName: "chevron.right").font(.system(size: 9, weight: .semibold))
                    .rotationEffect(.degrees(open ? 90 : 0))
                    .animation(reduceMotion ? nil : Theme.QUICK, value: open)
                Text(name).font(Theme.label)
            }
        }
        .buttonStyle(BareButtonStyle())
        .accessibilityLabel(about.isEmpty ? name : "\(name), \(about)")
        .accessibilityValue(open ? "Open" : "Closed")
    }
}

struct ReadsPictures: View
{
    var body: some View
    {
        AbilityLabel(text: "Reads pictures", symbol: "eye", tone: .amber, help: "You can add pictures to your messages with this model.")
    }
}

struct VerdictWords: View
{
    var text: String
    var colour: Color
    var help = ""

    init(_ text: String, colour: Color, help: String = "")
    {
        self.text = text
        self.colour = colour
        self.help = help
    }

    init(_ verdict: RunVerdict, help: String = "")
    {
        self.init(verdict.words, colour: verdict.colour, help: help)
    }

    var body: some View
    {
        HStack(spacing: Theme.SPACE.s)
        {
            Circle().fill(colour).frame(width: Theme.DOT, height: Theme.DOT).accessibilityHidden(true)
            Text(text).font(Theme.label).foregroundStyle(colour).lineLimit(1)
        }
        .fixedSize()
        .help(help)
    }
}

extension RunVerdict
{
    var colour: Color
    {
        switch self
        {
        case .well: return Theme.good
        case .slowly: return Theme.warn
        case .fits: return Theme.secondary
        case .tooBig, .tooBigAsSet: return Theme.bad
        }
    }
}

struct PageSwitch: View
{
    @Binding var isOn: Bool
    var name: String

    var body: some View
    {
        Toggle(name, isOn: $isOn).toggleStyle(.switch).controlSize(.small).labelsHidden().tint(Theme.accent)
    }
}

struct PageButtons<Content: View>: View
{
    @ViewBuilder var content: Content

    var body: some View
    {
        HStack(spacing: Theme.SPACE.m) { content }.padding(.top, Theme.SPACE.xl + Theme.SPACE.xxs)
    }
}

struct PageNote<Actions: View>: View
{
    var text: String
    var colour: Color = Theme.warn
    var symbol = "exclamationmark.triangle.fill"
    @ViewBuilder var actions: Actions

    var body: some View
    {
        NoticeStrip(text: text, colour: colour, symbol: symbol, block: true) { actions }.padding(.top, Theme.SPACE.l)
    }
}

extension PageNote where Actions == EmptyView
{
    init(text: String, colour: Color = Theme.warn, symbol: String = "exclamationmark.triangle.fill")
    {
        self.init(text: text, colour: colour, symbol: symbol) { EmptyView() }
    }
}

//Draws every row open, for the snapshots
private struct FoldsOpenKey: EnvironmentKey
{
    static let defaultValue = false
}

struct PageScrollAction
{
    var to: (AnyHashable) -> Void = { _ in }
}

private struct PageScrollKey: EnvironmentKey
{
    static let defaultValue = PageScrollAction()
}

extension EnvironmentValues
{
    var foldsOpen: Bool
    {
        get { self[FoldsOpenKey.self] }
        set { self[FoldsOpenKey.self] = newValue }
    }

    var pageScroll: PageScrollAction
    {
        get { self[PageScrollKey.self] }
        set { self[PageScrollKey.self] = newValue }
    }
}

//Arrow keys, Return and Delete for rows inside a page
struct PageList<ID: Hashable, Content: View>: View
{
    var order: [ID]
    @Binding var selection: ID?
    var onOpen: (ID) -> Void
    var onDelete: ((ID) -> Void)? = nil
    @ViewBuilder var content: Content
    @FocusState private var focused: Bool
    @Environment(\.pageScroll) private var scroll

    var body: some View
    {
        LazyVStack(alignment: .leading, spacing: 0) { content }
            .environment(\.takeListFocus, ListFocusAction { focused = true })
            .focusable()
            .focusEffectDisabled()
            .focused($focused)
            .overlay(FocusRing(shown: focused && selection == nil, radius: Theme.RADIUS))
            .onKeyPress(.upArrow, phases: [.down, .repeat]) { _ in move(-1) }
            .onKeyPress(.downArrow, phases: [.down, .repeat]) { _ in move(1) }
            .onKeyPress(.return)
            {
                guard let selection else { return .ignored }
                onOpen(selection)
                return .handled
            }
            .onDeleteCommand(perform: onDelete == nil ? nil : { if let selection { onDelete?(selection) } })
    }

    private func move(_ offset: Int) -> KeyPress.Result
    {
        guard let next = KeyList<ID, EmptyView>.step(from: selection, in: order, by: offset) else { return .ignored }
        selection = next
        scroll.to(AnyHashable(next))
        return .handled
    }
}

struct DetailRow: View
{
    static let LABEL: CGFloat = 170

    var label: String
    var value: String
    var code = false

    init(_ label: String, _ value: String, code: Bool = false)
    {
        self.label = label
        self.value = value
        self.code = code
    }

    var body: some View
    {
        HStack(alignment: .firstTextBaseline, spacing: Theme.SPACE.l)
        {
            Text(label).font(Theme.label).foregroundStyle(Theme.tertiary).frame(width: Self.LABEL, alignment: .leading)
            Text(value).font(code ? Theme.code : Theme.label).foregroundStyle(Theme.secondary).textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.vertical, 3)
        .accessibilityElement(children: .combine)
    }
}
