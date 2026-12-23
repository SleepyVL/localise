import SwiftUI

//Everything that decides what the call will do must be shown in full
struct ToolApprovalSheet: View
{
    @EnvironmentObject var state: AppState
    static let SETTLE = 0.5 //Seconds before Allow works

    var approval: ToolApproval
    @State private var shown = Date()

    var body: some View
    {
        Group
        {
            if let file = approval.file { FileApproval(file: file, allow: allow) }
            else { tool }
        }
        .task(id: approval.id) { shown = Date() }
    }

    //This can come up while typing, so a Return meant for the chat must not allow it
    private func allow(_ choice: ApprovalChoice)
    {
        if Date().timeIntervalSince(shown) >= Self.SETTLE { state.resolveApproval(choice) }
    }

    private var tool: some View
    {
        VStack(alignment: .leading, spacing: Theme.SPACE.l)
        {
            HStack(spacing: Theme.SPACE.m)
            {
                Image(systemName: "wrench.and.screwdriver").font(.system(size: Theme.ICON.bar)).foregroundStyle(Theme.secondary)
                    .frame(width: 28, height: 28)
                    .background(Theme.raised, in: RoundedRectangle(cornerRadius: Theme.RADIUS, style: .continuous))
                Text("Let the model use this tool?").titleText().foregroundStyle(Theme.text)
            }

            VStack(alignment: .leading, spacing: 0)
            {
                fact("Tool", approval.tool, after: "")
                fact("From", approval.server, after: approval.serverDetail)
            }

            if !approval.description.isEmpty
            {
                VStack(alignment: .leading, spacing: Theme.SPACE.xs)
                {
                    SectionTitle(text: "What its maker says it does")
                    //Plain text on purpose, the server wrote this so it is never formatted
                    HuggingScroll(maxHeight: 64)
                    {
                        Text(ArgumentReview.reveal(approval.description).text).font(Theme.caption).foregroundStyle(Theme.secondary)
                            .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                    }
                    Text("Written by the tool's server. Go by what is sent, below, not by this.").font(Theme.caption).foregroundStyle(Theme.tertiary)
                }
            }

            VStack(alignment: .leading, spacing: Theme.SPACE.xs)
            {
                SectionTitle(text: "What it is sent")
                HuggingScroll(maxHeight: 200)
                {
                    VStack(alignment: .leading, spacing: Theme.SPACE.m)
                    {
                        if approval.review.rows.isEmpty
                        {
                            Text("None").font(Theme.code).foregroundStyle(Theme.tertiary)
                        }
                        ForEach(approval.review.rows)
                        { row in
                            argument(row)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(Theme.SPACE.m)
                }
                .frame(minHeight: 44, alignment: .top)
                .background(Theme.window, in: RoundedRectangle(cornerRadius: Theme.RADIUS, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: Theme.RADIUS, style: .continuous).strokeBorder(Theme.line, lineWidth: 1))
            }

            ForEach(approval.review.warnings, id: \.self)
            { warning in
                NoticeStrip(text: warning, colour: Theme.warn, symbol: "exclamationmark.triangle.fill", block: true)
            }

            Text("A tool on this Mac can do anything that you can.").font(Theme.caption).foregroundStyle(Theme.tertiary)

            HStack(spacing: Theme.SPACE.m)
            {
                Button("Deny") { state.resolveApproval(.deny) }.buttonStyle(StandardButtonStyle()).keyboardShortcut(.cancelAction)
                Spacer()
                Button("Always allow") { allow(.alwaysAllow) }.buttonStyle(StandardButtonStyle())
                    .help("Stop asking for \(approval.tool) on \(approval.server), until the tool or the server changes")
                Button("Allow once") { allow(.allowOnce) }.buttonStyle(PrimaryButtonStyle()).keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 480)
        .background(Theme.sidebar)
        .interactiveDismissDisabled() //Must be answered with a button
    }

    private func fact(_ label: String, _ value: String, after: String) -> some View
    {
        HStack(alignment: .firstTextBaseline, spacing: Theme.SPACE.m)
        {
            Text(label).font(Theme.label).foregroundStyle(Theme.secondary).frame(width: 64, alignment: .leading)
            Text(ArgumentReview.reveal(value).text).font(Theme.code).foregroundStyle(Theme.text).textSelection(.enabled)
                .lineLimit(1).truncationMode(.middle)
            if !after.isEmpty { Text(after).font(Theme.caption).foregroundStyle(Theme.tertiary).lineLimit(1).truncationMode(.middle) }
            Spacer(minLength: 0)
        }
        .frame(height: Theme.VALUE_ROW)
    }

    //Never shortened, a long value scrolls
    private func argument(_ row: ArgumentReview.Row) -> some View
    {
        VStack(alignment: .leading, spacing: Theme.SPACE.xxs)
        {
            HStack(spacing: Theme.SPACE.s)
            {
                Text(row.name).font(Theme.codeStrong).foregroundStyle(Theme.secondary)
                if row.characters > 300
                {
                    Text("\(Figures.count(row.characters)) characters").font(Theme.figure).foregroundStyle(Theme.warn)
                }
            }
            Text(row.value.isEmpty ? "(empty text)" : row.value).font(Theme.code).foregroundStyle(row.value.isEmpty ? Theme.tertiary : Theme.text)
                .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
        }
    }
}

private struct FileApproval: View
{
    @EnvironmentObject var state: AppState
    var file: FileReview
    var allow: (ApprovalChoice) -> Void

    var body: some View
    {
        VStack(alignment: .leading, spacing: Theme.SPACE.l)
        {
            HStack(spacing: Theme.SPACE.m)
            {
                Image(systemName: "folder").font(.system(size: Theme.ICON.bar)).foregroundStyle(Theme.secondary)
                    .frame(width: 28, height: 28)
                    .background(Theme.raised, in: RoundedRectangle(cornerRadius: Theme.RADIUS, style: .continuous))
                Text(file.title).titleText().foregroundStyle(Theme.text)
            }

            VStack(alignment: .leading, spacing: Theme.SPACE.xs)
            {
                Text(file.path).font(Theme.code).foregroundStyle(Theme.text).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                Text(file.note).font(Theme.caption).foregroundStyle(Theme.secondary)
            }

            ForEach(Array(file.pieces.enumerated()), id: \.offset)
            { _, piece in
                VStack(alignment: .leading, spacing: Theme.SPACE.xs)
                {
                    SectionTitle(text: piece.name)
                    //Drawn a line at a time, because the file can be very long
                    HuggingScroll(maxHeight: file.pieces.count > 1 ? 120 : 260)
                    {
                        LazyVStack(alignment: .leading, spacing: 0)
                        {
                            ForEach(Array(piece.text.components(separatedBy: "\n").enumerated()), id: \.offset)
                            { _, line in
                                Text(line.isEmpty ? " " : line).font(Theme.code).foregroundStyle(Theme.text).textSelection(.enabled)
                                    .fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, alignment: .leading)
                            }
                        }
                        .padding(Theme.SPACE.m)
                    }
                    .frame(minHeight: 44, alignment: .top)
                    .background(Theme.window, in: RoundedRectangle(cornerRadius: Theme.RADIUS, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: Theme.RADIUS, style: .continuous).strokeBorder(Theme.line, lineWidth: 1))
                }
            }

            ForEach(file.warnings, id: \.self)
            { warning in
                NoticeStrip(text: warning, colour: Theme.warn, symbol: "exclamationmark.triangle.fill", block: true)
            }

            HStack(spacing: Theme.SPACE.m)
            {
                Button("Deny") { state.resolveApproval(.deny) }.buttonStyle(StandardButtonStyle()).keyboardShortcut(.cancelAction)
                Spacer()
                if file.canAlways
                {
                    Button("Always allow saving") { allow(.alwaysAllow) }.buttonStyle(StandardButtonStyle())
                        .help("Stop asking before anything is saved or changed in the folders you chose. The Tools screen has the switch for it.")
                }
                Button("Allow once") { allow(.allowOnce) }.buttonStyle(PrimaryButtonStyle()).keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 560)
        .background(Theme.sidebar)
        .interactiveDismissDisabled() //Must be answered with a button
    }
}
