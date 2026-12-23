import SwiftUI

enum ToolStatus
{
    case waiting //Waiting for approval
    case queued //Behind another call of the same reply
    case running
    case done
    case denied
    case failed
    case notRun //The turn ended before it was reached

    var word: String
    {
        switch self
        {
        case .waiting: return "Waiting for you"
        case .queued: return "Queued"
        case .running: return "Running"
        case .done: return "Done"
        case .denied: return "Denied"
        case .failed: return "Failed"
        case .notRun: return "Not run"
        }
    }

    var colour: Color
    {
        switch self
        {
        case .waiting, .denied: return Theme.warn
        case .running: return Theme.secondary
        case .queued, .notRun: return Theme.tertiary
        case .done: return Theme.good
        case .failed: return Theme.bad
        }
    }
}

struct ToolCard: View
{
    static let RESULT_LIMIT = 6000 //Characters drawn
    static let RESULT_HEIGHT: CGFloat = 220

    var server: String? = nil
    var tool: String
    var arguments: String
    var status: ToolStatus
    var statusWord: String? = nil //Shown instead of the usual word, the colour stays
    var result: String? = nil
    var note: String? = nil
    var noteColour: Color = Theme.tertiary
    var startsOpen = false

    var body: some View
    {
        DisclosureBlock(startsOpen: startsOpen)
        {
            if let server
            {
                Text("\(server) ›").font(Theme.code).foregroundStyle(Theme.tertiary).layoutPriority(1)
            }
            Text(tool).font(Theme.codeStrong).foregroundStyle(Theme.text).layoutPriority(1)
            Text(Self.preview(arguments)).font(Theme.figure).foregroundStyle(Theme.tertiary).truncationMode(.tail)
            Spacer(minLength: Theme.SPACE.m)
            StatusWord(text: statusWord ?? status.word, colour: status.colour, busy: status == .running).layoutPriority(2)
        }
        content:
        {
            VStack(alignment: .leading, spacing: Theme.SPACE.s)
            {
                if !arguments.isEmpty
                {
                    SectionTitle(text: "Arguments")
                    Text(JSONValue.parse(arguments)?.text(pretty: true) ?? arguments)
                        .font(Theme.code).foregroundStyle(Theme.text).lineSpacing(3).textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let result
                {
                    SectionTitle(text: "Result").padding(.top, arguments.isEmpty ? 0 : Theme.SPACE.s)
                    HuggingScroll(maxHeight: Self.RESULT_HEIGHT)
                    {
                        Text(String(result.prefix(Self.RESULT_LIMIT)))
                            .font(Theme.code)
                            .foregroundStyle(Theme.text)
                            .lineSpacing(3)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                if let note
                {
                    Text(note).font(Theme.caption).foregroundStyle(noteColour).fixedSize(horizontal: false, vertical: true)
                }
                else if let result, result.count > Self.RESULT_LIMIT
                {
                    Text("Shortened here. The model received all of it.").font(Theme.caption).foregroundStyle(Theme.tertiary)
                }
            }
        }
    }

    //{"path":"notes/todo.md"} becomes path: "notes/todo.md"
    static func preview(_ arguments: String) -> String
    {
        var text = arguments.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        if text.hasPrefix("{") && text.hasSuffix("}") { text = String(text.dropFirst().dropLast()) }
        text = text.trimmingCharacters(in: .whitespaces)
        //Keys lose their quotes; values keep theirs
        text = text.replacingOccurrences(of: "\"([A-Za-z_][A-Za-z0-9_]*)\" ?: ?", with: "$1: ", options: .regularExpression)
        text = text.replacingOccurrences(of: ", ?([A-Za-z_][A-Za-z0-9_]*: )", with: ", $1", options: .regularExpression)
        return String(text.prefix(200))
    }
}
