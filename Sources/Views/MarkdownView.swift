import SwiftUI

//Blocks are drawn in groups, so adding text only redraws the last group

final class MarkdownCache
{
    private var stream = MarkdownStream()
    private var text: String?
    private var streaming = false

    func blocks(for text: String, streaming: Bool) -> [MarkdownBlock]
    {
        if text != self.text || streaming != self.streaming
        {
            stream.update(text, streaming: streaming)
            self.text = text
            self.streaming = streaming
        }
        return stream.blocks
    }
}

struct MarkdownView: View
{
    static let GROUP = 16 //Blocks drawn as one piece

    static func lastGroupStart(_ count: Int) -> Int
    {
        max(0, (count - 1) / GROUP * GROUP)
    }

    var text: String
    var streaming = false
    @State private var cache = MarkdownCache()

    var body: some View
    {
        let blocks = cache.blocks(for: text, streaming: streaming)
        VStack(alignment: .leading, spacing: 0)
        {
            ForEach(Array(stride(from: 0, to: blocks.count, by: MarkdownView.GROUP)), id: \.self)
            { start in
                let end = min(start + MarkdownView.GROUP, blocks.count)
                MarkdownGroupView(blocks: Array(blocks[start..<end]), before: start == 0 ? nil : blocks[start - 1],
                                  unfinished: streaming && end == blocks.count)
                    .equatable() //A group that has not changed is not drawn again
                    .geometryGroup() //Without this every group is drawn again when one changes
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct MarkdownGroupView: View, Equatable
{
    var blocks: [MarkdownBlock]
    var before: MarkdownBlock? //Decides the gap over the first block
    var unfinished: Bool

    var body: some View
    {
        VStack(alignment: .leading, spacing: 0)
        {
            ForEach(Array(blocks.enumerated()), id: \.offset)
            { index, block in
                let previous = index == 0 ? before : blocks[index - 1]
                MarkdownBlockView(block: block, unfinished: unfinished && index == blocks.count - 1)
                    .equatable()
                    .padding(.top, previous.map { MarkdownGroupView.gap(after: $0, before: block) } ?? 0)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    static func gap(after previous: MarkdownBlock, before block: MarkdownBlock) -> CGFloat
    {
        if case .listItem = previous, case .listItem = block { return Theme.SPACE.xs }
        if case .heading = block { return Theme.SPACE.l }
        return Theme.SPACE.m
    }
}

enum MarkdownText
{
    static func inline(_ text: String, unfinished: Bool = false) -> AttributedString
    {
        let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        var result = AttributedString()
        for segment in MarkdownInline.segments(unfinished ? MarkdownInline.closeOpenMarks(text) : text)
        {
            switch segment
            {
            case .text(let plain):
                var piece = (try? AttributedString(markdown: plain, options: options)) ?? AttributedString(plain)
                let codeRanges = piece.runs.filter { $0.inlinePresentationIntent?.contains(.code) == true }.map { $0.range }
                for range in codeRanges
                {
                    piece[range].font = Theme.code
                }
                let linkRanges = piece.runs.filter { $0.link != nil }.map { $0.range }
                for range in linkRanges
                {
                    piece[range].foregroundColor = Theme.accent
                    piece[range].underlineStyle = .single
                }
                result += piece
            case .math(let source):
                //LaTeX is never run through the Markdown reader
                var piece = AttributedString(source)
                piece.font = Theme.code
                piece.foregroundColor = Theme.secondary
                result += piece
            }
        }
        return result
    }

    static func styled(_ text: String, unfinished: Bool = false) -> (text: Text, hasCode: Bool)
    {
        let whole = inline(text, unfinished: unfinished)
        var result = Text(verbatim: "")
        var hasCode = false
        for run in whole.runs
        {
            let piece = Text(AttributedString(whole[run.range]))
            let isCode = run.inlinePresentationIntent?.contains(.code) == true
            hasCode = hasCode || isCode
            result = result + (isCode ? piece.customAttribute(CodeChip()) : piece)
        }
        return (result, hasCode)
    }
}

struct CodeChip: TextAttribute
{
}

//A background colour on the text has square corners and touches the letters
struct CodeChips: TextRenderer
{
    static let SIDE: CGFloat = 2

    var displayPadding: EdgeInsets
    {
        EdgeInsets(top: 1, leading: CodeChips.SIDE, bottom: 1, trailing: CodeChips.SIDE)
    }

    func draw(layout: Text.Layout, in context: inout GraphicsContext)
    {
        for line in layout
        {
            //Runs of the same code share a box
            var box: CGRect?
            for run in line
            {
                if run[CodeChip.self] != nil
                {
                    let bounds = run.typographicBounds.rect
                    if let open = box, abs(open.maxX - bounds.minX) < 1
                    {
                        box = open.union(bounds)
                    }
                    else
                    {
                        fill(box, in: &context)
                        box = bounds
                    }
                }
                else
                {
                    fill(box, in: &context)
                    box = nil
                }
            }
            fill(box, in: &context)
        }
    }

    private func fill(_ box: CGRect?, in context: inout GraphicsContext)
    {
        guard let box else { return }
        let chip = box.insetBy(dx: -CodeChips.SIDE, dy: -1)
        context.fill(Path(roundedRect: chip, cornerRadius: Theme.RADIUS_SMALL, style: .continuous), with: .color(Theme.raised))
    }
}

//Selectable text ignores a text renderer, so a hidden copy behind it draws the boxes
struct InlineText<Styled: View>: View
{
    var source: (text: Text, hasCode: Bool)
    var style: (Text) -> Styled

    var body: some View
    {
        style(source.text)
            .textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)
            .background(alignment: .topLeading)
            {
                if source.hasCode
                {
                    style(source.text)
                        .textRenderer(CodeChips())
                        .fixedSize(horizontal: false, vertical: true)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
    }
}

struct MarkdownBlockView: View, Equatable
{
    var block: MarkdownBlock
    var unfinished: Bool

    var body: some View
    {
        switch block
        {
        case .paragraph(let text):
            prose(text)

        case .heading(let level, let text):
            InlineText(source: MarkdownText.styled(text, unfinished: unfinished))
            {
                $0.font(level <= 2 ? Theme.title : Theme.heading)
                    .kerning(level <= 2 ? Theme.TITLE_KERNING : 0)
                    .foregroundStyle(Theme.text)
            }

        case .code(let language, let text):
            CodeBlock(language: language, code: text, unfinished: unfinished)

        case .listItem(let indent, let marker, let text):
            HStack(alignment: .firstTextBaseline, spacing: Theme.SPACE.s)
            {
                Text(marker).font(Theme.reading.monospacedDigit()).foregroundStyle(Theme.tertiary).frame(minWidth: 16, alignment: .trailing)
                prose(text)
            }
            .padding(.leading, CGFloat(indent) * 20)

        case .quote(let text):
            HStack(alignment: .top, spacing: 10)
            {
                Rectangle().fill(Theme.lineStrong).frame(width: 2)
                prose(text, colour: Theme.secondary)
            }
            .fixedSize(horizontal: false, vertical: true)

        case .table(let header, let alignments, let rows):
            TableBlock(header: header, alignments: alignments, rows: rows)

        case .math(let source):
            //LaTeX is shown as code so it can be read and copied
            ScrollView(.horizontal, showsIndicators: false)
            {
                Text(source).font(Theme.code).lineSpacing(3).foregroundStyle(Theme.secondary).textSelection(.enabled)
                    .fixedSize(horizontal: true, vertical: true)
                    .padding(.horizontal, Theme.CONTROL_INSET)
                    .padding(.vertical, Theme.SPACE.m)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Theme.sidebar, in: RoundedRectangle(cornerRadius: Theme.RADIUS, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: Theme.RADIUS, style: .continuous).strokeBorder(Theme.line, lineWidth: 1))

        case .rule:
            Hairline().padding(.vertical, Theme.SPACE.xs)
        }
    }

    private func prose(_ text: String, colour: Color = Theme.text) -> some View
    {
        InlineText(source: MarkdownText.styled(text, unfinished: unfinished))
        {
            $0.font(Theme.reading)
                .lineSpacing(5)
                .foregroundStyle(colour)
        }
    }
}

struct CodeBlock: View
{
    var language: String
    var code: String
    var unfinished = false //Still being written, so it cannot be saved or opened yet
    @State private var copied = false
    @State private var saved = false
    @State private var problem: String?

    var body: some View
    {
        let shape = RoundedRectangle(cornerRadius: Theme.RADIUS, style: .continuous)
        VStack(alignment: .leading, spacing: 0)
        {
            HStack(spacing: Theme.SPACE.m)
            {
                Text(language.isEmpty ? "text" : language).font(Theme.figure).foregroundStyle(Theme.tertiary).lineLimit(1)
                if let problem { Text(problem).font(Theme.caption).foregroundStyle(Theme.bad).lineLimit(1).truncationMode(.middle).help(problem) }
                Spacer(minLength: 0)
                if !unfinished
                {
                    if CodeFile.opensInBrowser(language: language, code: code)
                    {
                        Button("Open in browser") { attempt { try CodeActions.open(language: language, code: code) } }
                            .buttonStyle(BareButtonStyle(colour: Theme.accent)).font(Theme.caption)
                    }
                    IconButton(symbol: saved ? "checkmark" : "square.and.arrow.down", help: saved ? "Saved" : "Save as a file…", colour: saved ? Theme.good : Theme.secondary)
                    {
                        attempt
                        {
                            guard try CodeActions.save(language: language, code: code) else { return }
                            saved = true
                            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { withAnimation(Theme.FADE) { saved = false } }
                        }
                    }
                }
                IconButton(symbol: copied ? "checkmark" : "doc.on.doc", help: copied ? "Copied" : "Copy", colour: copied ? Theme.good : Theme.secondary)
                {
                    Clipboard.copy(code)
                    copied = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { withAnimation(Theme.FADE) { copied = false } }
                }
            }
            .padding(.leading, Theme.CONTROL_INSET)
            .padding(.trailing, Theme.SPACE.xs)
            .frame(height: Theme.CONTROL)
            Hairline()
            ScrollView(.horizontal, showsIndicators: true)
            {
                Text(code).font(Theme.code).lineSpacing(3).foregroundStyle(Theme.text).textSelection(.enabled)
                    .fixedSize(horizontal: true, vertical: true) //Never wrap a line of code
                    .padding(.horizontal, Theme.CONTROL_INSET)
                    .padding(.vertical, Theme.SPACE.m)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.sidebar, in: shape)
        .clipShape(shape)
        .overlay(shape.strokeBorder(Theme.line, lineWidth: 1))
    }

    private func attempt(_ action: () throws -> Void)
    {
        do
        {
            problem = nil
            try action()
        }
        catch { problem = error.localizedDescription }
    }
}

struct TableBlock: View
{
    var header: [String]
    var alignments: [ColumnAlignment]
    var rows: [[String]]

    var body: some View
    {
        let columns = max(header.count, rows.map { $0.count }.max() ?? 0, 1)
        Grid(alignment: .topLeading, horizontalSpacing: 0, verticalSpacing: 0)
        {
            GridRow
            {
                ForEach(0..<columns, id: \.self)
                { column in
                    cell(column < header.count ? header[column] : "", column: column, isHeader: true)
                }
            }
            Rectangle().fill(Theme.lineStrong).frame(height: 1).gridCellColumns(columns).gridCellUnsizedAxes(.horizontal)
            ForEach(Array(rows.enumerated()), id: \.offset)
            { _, row in
                GridRow
                {
                    ForEach(0..<columns, id: \.self)
                    { column in
                        cell(column < row.count ? row[column] : "", column: column, isHeader: false)
                    }
                }
                Rectangle().fill(Theme.line).frame(height: 1).gridCellColumns(columns).gridCellUnsizedAxes(.horizontal)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private func alignment(_ column: Int) -> ColumnAlignment
    {
        column < alignments.count ? alignments[column] : .leading
    }

    private func cell(_ text: String, column: Int, isHeader: Bool) -> some View
    {
        let side = alignment(column)
        return InlineText(source: MarkdownText.styled(text))
        {
            $0.font(isHeader ? Theme.labelStrong : Theme.label)
                .foregroundStyle(Theme.text)
                .multilineTextAlignment(side == .centre ? .center : (side == .trailing ? .trailing : .leading))
        }
            .padding(.horizontal, Theme.SPACE.l)
            .padding(.vertical, Theme.SPACE.s)
            .frame(maxWidth: .infinity, alignment: side == .centre ? .center : (side == .trailing ? .trailing : .leading))
    }
}
