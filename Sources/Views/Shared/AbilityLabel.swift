import SwiftUI

struct AbilityLabel: View
{
    enum Tone
    {
        case blue
        case amber
        case plain
        case off //Can be switched on
        case dimmed //Not available right now

        var words: Color
        {
            switch self
            {
            case .blue: return Theme.labelBlue
            case .amber: return Theme.labelAmber
            case .plain, .off: return Theme.secondary
            case .dimmed: return Theme.tertiary
            }
        }

        var fill: Color
        {
            switch self
            {
            case .blue: return Theme.labelBlueFill
            case .amber: return Theme.labelAmberFill
            case .plain: return Theme.hover
            case .off, .dimmed: return .clear
            }
        }
    }

    enum Size
    {
        case whole
        case short
        case symbol
    }

    static let HEIGHT: CGFloat = 20

    var text: String
    var symbol: String
    var tone: Tone
    var short: String? = nil
    var size: Size = .whole
    var help: String
    var action: (() -> Void)? = nil
    @State private var hovering = false
    @FocusState private var focused: Bool

    var body: some View
    {
        if let action
        {
            Button(action: action) { label }
                .buttonStyle(.plain)
                .focused($focused)
                .focusEffectDisabled()
                .overlay(FocusRing(shown: focused, radius: Theme.RADIUS_SMALL))
                .onHover { hovering = $0 }
                .help(help)
                .accessibilityLabel(text)
        }
        else
        {
            label.help(help).accessibilityElement(children: .ignore).accessibilityLabel(text)
        }
    }

    private var label: some View
    {
        let shape = RoundedRectangle(cornerRadius: Theme.RADIUS_SMALL, style: .continuous)
        let outlined = tone == .off || tone == .dimmed
        return HStack(spacing: Theme.SPACE.xs)
        {
            Image(systemName: symbol).font(.system(size: Theme.ICON.small, weight: .medium))
            if let words { Text(words).font(Theme.captionStrong).lineLimit(1) }
        }
        .foregroundStyle(hovering && outlined ? Theme.text : tone.words)
        .padding(.horizontal, words == nil ? Theme.SPACE.xs : Theme.SPACE.s)
        .frame(minWidth: AbilityLabel.HEIGHT)
        .frame(height: AbilityLabel.HEIGHT)
        .background(hovering && (outlined || tone == .plain) ? Theme.selected : tone.fill, in: shape)
        .overlay(shape.strokeBorder(outlined ? Theme.lineStrong : .clear, style: StrokeStyle(lineWidth: 1, dash: tone == .dimmed ? [3, 2] : [])))
        .contentShape(shape)
        .fixedSize()
    }

    private var words: String?
    {
        switch size
        {
        case .whole: return text
        case .short: return short ?? text
        case .symbol: return nil
        }
    }
}

struct AbilityMarks: View
{
    static let SIDE: CGFloat = 16

    var abilities: ModelAbilities

    var body: some View
    {
        if !abilities.isEmpty
        {
            HStack(spacing: Theme.SPACE.xs)
            {
                switch abilities.vision
                {
                case .ready: mark("eye", .amber, "Vision: reads pictures")
                case .fileMissing: mark("eye", .dimmed, "Made to read pictures, but its picture file is not here")
                case .none: EmptyView()
                }
                if abilities.thinks { mark("brain", .blue, "Thinks before it answers") }
                if abilities.usesTools { mark("wrench.and.screwdriver", .plain, "Can use tools") }
            }
            .fixedSize()
        }
    }

    private func mark(_ symbol: String, _ tone: AbilityLabel.Tone, _ help: String) -> some View
    {
        let shape = RoundedRectangle(cornerRadius: Theme.RADIUS_SMALL, style: .continuous)
        return Image(systemName: symbol)
            .font(.system(size: 9, weight: .medium))
            .foregroundStyle(tone.words)
            .frame(width: AbilityMarks.SIDE + 2, height: AbilityMarks.SIDE)
            .background(tone.fill, in: shape)
            .overlay(shape.strokeBorder(tone == .dimmed ? Theme.lineStrong : .clear, style: StrokeStyle(lineWidth: 1, dash: [3, 2])))
            .help(help)
            .accessibilityLabel(help)
    }
}
