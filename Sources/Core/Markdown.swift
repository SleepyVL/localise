import Foundation

//Text arrives a few characters at a time, so unfinished code and tables are drawn too

enum ColumnAlignment: Equatable
{
    case leading
    case centre
    case trailing
}

enum MarkdownBlock: Equatable
{
    case paragraph(String)
    case heading(level: Int, text: String)
    case code(language: String, text: String)
    case listItem(indent: Int, marker: String, text: String) //The marker is empty for another paragraph of the item above
    case quote(String)
    case table(header: [String], alignments: [ColumnAlignment], rows: [[String]])
    case math(String) //LaTeX between \[ \] or $$ $$
    case rule
}

enum MarkdownParser
{
    struct Result
    {
        var blocks: [MarkdownBlock] = []
        var starts: [Int] = []
        var listContexts: [[Int]] = [] //The indents of the open list levels as each block began
        var lastIsTentative = false //The last block is a guess that more text may change
    }

    static func blocks(_ text: String, streaming: Bool = false) -> [MarkdownBlock]
    {
        parse(lines: lines(of: text), streaming: streaming, listContext: []).blocks
    }

    static func lines(of text: String) -> [Substring]
    {
        //Swift counts \r\n as one character, so it is replaced first
        let plain = text.utf8.contains(13) ? text.replacingOccurrences(of: "\r\n", with: "\n") : text
        return plain.split(separator: "\n", omittingEmptySubsequences: false)
    }

    static func parse(lines: [Substring], streaming: Bool, listContext: [Int]) -> Result
    {
        var result = Result()
        var paragraph: [String] = []
        var paragraphStart = 0
        var lists = listContext
        var index = 0

        func add(_ block: MarkdownBlock, at line: Int, context: [Int])
        {
            result.blocks.append(block)
            result.starts.append(line)
            result.listContexts.append(context)
        }

        func flush()
        {
            if !paragraph.isEmpty
            {
                add(.paragraph(paragraph.joined(separator: "\n")), at: paragraphStart, context: lists)
                paragraph = []
            }
        }

        while index < lines.count
        {
            let line = lines[index]
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            let isLast = index == lines.count - 1
            let indent = leadingSpaces(line)

            if let fence = fenceOpening(trimmed)
            {
                flush()
                let start = index
                let contextBefore = lists
                if indent < 2 { lists = [] }
                var code: [String] = []
                index += 1
                while index < lines.count
                {
                    let inner = lines[index].trimmingCharacters(in: .whitespaces)
                    if isFenceClosing(inner, fence: fence.marker) { break }
                    //The closing fence may still be arriving, so its first half is not shown as code
                    if streaming, index == lines.count - 1, !inner.isEmpty, inner.count < fence.marker.count,
                       inner.allSatisfy({ $0 == fence.marker.first }) { break }
                    code.append(dropIndent(lines[index], upTo: indent))
                    index += 1
                }
                index += 1
                add(.code(language: fence.language, text: code.joined(separator: "\n")), at: start, context: contextBefore)
                continue
            }
            //One or two marks at the end may be the start of a fence, so wait for the rest
            if streaming, isLast, !trimmed.isEmpty, trimmed.count < 3, trimmed.allSatisfy({ $0 == "`" }) || trimmed.allSatisfy({ $0 == "~" })
            {
                index += 1
                continue
            }

            if trimmed.isEmpty
            {
                flush()
                index += 1
                continue
            }

            if let opening = mathOpening(trimmed)
            {
                flush()
                let start = index
                let contextBefore = lists
                if indent < 2 { lists = [] }
                let rest = String(trimmed.dropFirst(opening.open.count))
                if let end = rest.range(of: opening.close)
                {
                    add(.math(rest[..<end.lowerBound].trimmingCharacters(in: .whitespaces)), at: start, context: contextBefore)
                    index += 1
                    continue
                }
                var body: [String] = rest.trimmingCharacters(in: .whitespaces).isEmpty ? [] : [rest]
                index += 1
                while index < lines.count
                {
                    let inner = lines[index].trimmingCharacters(in: .whitespaces)
                    if let end = inner.range(of: opening.close)
                    {
                        let before = inner[..<end.lowerBound].trimmingCharacters(in: .whitespaces)
                        if !before.isEmpty { body.append(before) }
                        break
                    }
                    body.append(inner)
                    index += 1
                }
                index += 1
                add(.math(body.joined(separator: "\n")), at: start, context: contextBefore)
                continue
            }

            if let heading = heading(trimmed)
            {
                flush()
                lists = []
                add(heading, at: index, context: [])
            }
            else if isRule(trimmed)
            {
                flush()
                lists = []
                add(.rule, at: index, context: [])
            }
            else if trimmed.hasPrefix(">")
            {
                flush()
                lists = []
                let start = index
                var quoted: [String] = []
                while index < lines.count, lines[index].trimmingCharacters(in: .whitespaces).hasPrefix(">")
                {
                    let inner = lines[index].trimmingCharacters(in: .whitespaces).dropFirst()
                    quoted.append(inner.trimmingCharacters(in: .whitespaces))
                    index += 1
                }
                add(.quote(quoted.joined(separator: "\n")), at: start, context: [])
                continue
            }
            else if let table = tableStart(lines, at: index, streaming: streaming)
            {
                flush()
                lists = []
                let start = index
                let header = cells(trimmed)
                var rows: [[String]] = []
                index += table.dividerPresent ? 2 : 1
                if table.tentative { index = lines.count } //Only the header and maybe half a divider has arrived
                while index < lines.count
                {
                    let row = lines[index].trimmingCharacters(in: .whitespaces)
                    if row.isEmpty || !row.contains("|") { break }
                    rows.append(cells(row))
                    index += 1
                }
                var alignments = table.alignments
                while alignments.count < header.count { alignments.append(.leading) }
                add(.table(header: header, alignments: alignments, rows: rows), at: start, context: [])
                result.lastIsTentative = table.tentative
                continue
            }
            else if let item = listItem(line)
            {
                flush()
                let contextBefore = lists
                //Deeper than the level above opens a level, shallower closes levels
                while let last = lists.last, item.indent < last - 1 { lists.removeLast() }
                if lists.isEmpty || item.indent > lists[lists.count - 1] + 1 { lists.append(item.indent) }
                let depth = lists.count - 1
                var text = item.text
                let start = index
                while index + 1 < lines.count
                {
                    let next = lines[index + 1]
                    let nextTrimmed = next.trimmingCharacters(in: .whitespaces)
                    if nextTrimmed.isEmpty || startsBlock(lines, at: index + 1, streaming: streaming) { break }
                    text += "\n" + nextTrimmed
                    index += 1
                }
                add(.listItem(indent: depth, marker: item.marker, text: text), at: start, context: contextBefore)
            }
            else if !lists.isEmpty, indent >= 2, paragraph.isEmpty
            {
                let contextBefore = lists
                var text = trimmed
                let start = index
                while index + 1 < lines.count
                {
                    let nextTrimmed = lines[index + 1].trimmingCharacters(in: .whitespaces)
                    if nextTrimmed.isEmpty || startsBlock(lines, at: index + 1, streaming: streaming) { break }
                    text += "\n" + nextTrimmed
                    index += 1
                }
                add(.listItem(indent: lists.count - 1, marker: "", text: text), at: start, context: contextBefore)
            }
            else
            {
                if paragraph.isEmpty
                {
                    paragraphStart = index
                    lists = []
                }
                paragraph.append(trimmed)
            }
            index += 1
        }
        if !paragraph.isEmpty { result.lastIsTentative = false }
        flush()
        return result
    }

    private static func startsBlock(_ lines: [Substring], at index: Int, streaming: Bool) -> Bool
    {
        let line = lines[index]
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        if fenceOpening(trimmed) != nil || mathOpening(trimmed) != nil || heading(trimmed) != nil || isRule(trimmed) { return true }
        if trimmed.hasPrefix(">") || listItem(line) != nil { return true }
        return tableStart(lines, at: index, streaming: streaming) != nil
    }

    private static func leadingSpaces(_ line: Substring) -> Int
    {
        var spaces = 0
        for character in line
        {
            if character == " " { spaces += 1 }
            else if character == "\t" { spaces += 4 }
            else { break }
        }
        return spaces
    }

    private static func dropIndent(_ line: Substring, upTo count: Int) -> String
    {
        var remaining = count
        var rest = line
        while remaining > 0, rest.first == " "
        {
            rest = rest.dropFirst()
            remaining -= 1
        }
        return String(rest)
    }

    private static func fenceOpening(_ line: String) -> (marker: String, language: String)?
    {
        guard let first = line.first, first == "`" || first == "~" else { return nil }
        let marker = String(line.prefix { $0 == first })
        guard marker.count >= 3 else { return nil }
        let language = line.dropFirst(marker.count).trimmingCharacters(in: .whitespaces)
        if first == "`", language.contains("`") { return nil } //That is inline code, not a fence
        return (marker, language.split(separator: " ").first.map(String.init) ?? "")
    }

    private static func isFenceClosing(_ line: String, fence: String) -> Bool
    {
        guard let first = fence.first, line.count >= fence.count else { return false }
        return line.allSatisfy { $0 == first }
    }

    private static func mathOpening(_ line: String) -> (open: String, close: String)?
    {
        if line.hasPrefix("\\[") { return ("\\[", "\\]") }
        if line.hasPrefix("$$") { return ("$$", "$$") }
        return nil
    }

    private static func heading(_ line: String) -> MarkdownBlock?
    {
        let hashes = line.prefix { $0 == "#" }.count
        guard hashes >= 1, hashes <= 6, line.dropFirst(hashes).hasPrefix(" ") else { return nil }
        var text = line.dropFirst(hashes).trimmingCharacters(in: .whitespaces)
        if text.hasSuffix("#"), let space = text.lastIndex(of: " "), text[text.index(after: space)...].allSatisfy({ $0 == "#" })
        {
            text = text[..<space].trimmingCharacters(in: .whitespaces)
        }
        return .heading(level: hashes, text: text)
    }

    private static func isRule(_ line: String) -> Bool
    {
        let compact = line.replacingOccurrences(of: " ", with: "")
        guard compact.count >= 3, let first = compact.first, "-*_".contains(first) else { return false }
        return compact.allSatisfy { $0 == first }
    }

    private static func listItem(_ line: Substring) -> (indent: Int, marker: String, text: String)?
    {
        let spaces = leadingSpaces(line)
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        for bullet in ["- ", "* ", "+ "] where trimmed.hasPrefix(bullet)
        {
            let text = String(trimmed.dropFirst(2)).trimmingCharacters(in: .whitespaces)
            if text.hasPrefix("[ ] ") { return (spaces, "☐", String(text.dropFirst(4))) }
            if text.hasPrefix("[x] ") || text.hasPrefix("[X] ") { return (spaces, "☑", String(text.dropFirst(4))) }
            return (spaces, "•", text)
        }
        let digits = trimmed.prefix { $0.isASCII && $0.isNumber }
        let rest = trimmed.dropFirst(digits.count)
        if !digits.isEmpty, digits.count <= 4, rest.hasPrefix(". ") || rest.hasPrefix(") ")
        {
            return (spaces, "\(digits).", String(rest.dropFirst(2)).trimmingCharacters(in: .whitespaces))
        }
        return nil
    }

    //While streaming, a line that starts with a bar is taken as a table straight away
    private static func tableStart(_ lines: [Substring], at index: Int, streaming: Bool)
        -> (alignments: [ColumnAlignment], dividerPresent: Bool, tentative: Bool)?
    {
        let trimmed = lines[index].trimmingCharacters(in: .whitespaces)
        guard trimmed.contains("|") else { return nil }
        if index + 1 < lines.count
        {
            let next = lines[index + 1].trimmingCharacters(in: .whitespaces)
            if let alignments = tableDivider(next), index + 2 < lines.count || !streaming || dividerLooksWhole(next, columns: cells(trimmed).count)
            {
                return (alignments, true, false)
            }
            if streaming, index + 2 == lines.count, trimmed.hasPrefix("|"), next.allSatisfy({ "|-: ".contains($0) })
            {
                return ([], true, true)
            }
            return nil
        }
        if streaming, trimmed.hasPrefix("|") { return ([], false, true) }
        return nil
    }

    private static func tableDivider(_ line: String) -> [ColumnAlignment]?
    {
        guard line.contains("-"), line.contains("|"), line.allSatisfy({ "|-: ".contains($0) }) else { return nil }
        var alignments: [ColumnAlignment] = []
        for cell in cells(line)
        {
            guard cell.contains("-") else { return nil }
            let left = cell.hasPrefix(":")
            let right = cell.hasSuffix(":")
            alignments.append(left && right ? .centre : (right ? .trailing : .leading))
        }
        return alignments
    }

    //While streaming, a divider on the last line may still be growing
    private static func dividerLooksWhole(_ line: String, columns: Int) -> Bool
    {
        cells(line).count >= columns && (line.hasSuffix("|") || !line.hasPrefix("|"))
    }

    //"\|" is a bar inside a cell, and <br> is a line break
    static func cells(_ line: String) -> [String]
    {
        var trimmed = line.trimmingCharacters(in: .whitespaces)
        if trimmed.hasPrefix("|") { trimmed.removeFirst() }
        if trimmed.hasSuffix("|"), !trimmed.hasSuffix("\\|") { trimmed.removeLast() }
        var cells: [String] = []
        var current = ""
        var escaped = false
        var inCode = false
        for character in trimmed
        {
            if escaped
            {
                if character != "|" { current.append("\\") }
                current.append(character)
                escaped = false
            }
            else if character == "\\" { escaped = true }
            else if character == "`"
            {
                inCode.toggle()
                current.append(character)
            }
            else if character == "|", !inCode
            {
                cells.append(current)
                current = ""
            }
            else { current.append(character) }
        }
        if escaped { current.append("\\") }
        cells.append(current)
        return cells.map
        {
            $0.trimmingCharacters(in: .whitespaces)
                .replacingOccurrences(of: "<br>", with: "\n").replacingOccurrences(of: "<br/>", with: "\n").replacingOccurrences(of: "<br />", with: "\n")
        }
    }
}

//Only the last block is parsed again, so long replies do not get slower
struct MarkdownStream
{
    private(set) var blocks: [MarkdownBlock] = []
    private(set) var settledCount = 0
    private(set) var lastParsedCharacters = 0
    private var whole = ""
    private var tail = ""
    private var tailContext: [Int] = []

    mutating func update(_ text: String, streaming: Bool)
    {
        if !whole.isEmpty, text.utf8.count >= whole.utf8.count, text.utf8.starts(with: whole.utf8)
        {
            tail += String(text.utf8.dropFirst(whole.utf8.count)) ?? ""
        }
        else
        {
            blocks = []
            settledCount = 0
            tail = text
            tailContext = []
        }
        whole = text

        let lines = MarkdownParser.lines(of: tail)
        let parsed = MarkdownParser.parse(lines: lines, streaming: streaming, listContext: tailContext)
        lastParsedCharacters = tail.count
        blocks.removeSubrange(settledCount...)
        blocks.append(contentsOf: parsed.blocks)

        //When the last block is a guess, the one before it stays open too
        let open = parsed.lastIsTentative ? 2 : 1
        let settling = parsed.blocks.count - open
        if settling > 0
        {
            settledCount += settling
            let startLine = parsed.starts[settling]
            tailContext = parsed.listContexts[settling]
            tail = lines[startLine...].joined(separator: "\n")
        }
    }
}

enum InlineSegment: Equatable
{
    case text(String)
    case math(String)
}

enum MarkdownInline
{
    //Takes maths out first, as Markdown would eat its backslashes and underscores
    static func segments(_ text: String) -> [InlineSegment]
    {
        guard text.contains("\\(") || text.contains("$") else { return [.text(text)] }
        var segments: [InlineSegment] = []
        var plain = ""
        let characters = Array(text)
        var index = 0

        func closing(of mark: [Character], from start: Int) -> Int?
        {
            var position = start
            while position + mark.count <= characters.count
            {
                if characters[position] == "\n", mark.count == 1 { return nil } //$ maths stays on one line
                if Array(characters[position..<position + mark.count]) == mark { return position }
                position += 1
            }
            return nil
        }

        while index < characters.count
        {
            let character = characters[index]
            if character == "`"
            {
                if let end = closing(of: ["`"], from: index + 1)
                {
                    plain += String(characters[index...end])
                    index = end + 1
                    continue
                }
            }
            else if character == "\\", index + 1 < characters.count, characters[index + 1] == "("
            {
                if let end = closing(of: ["\\", ")"], from: index + 2)
                {
                    if !plain.isEmpty { segments.append(.text(plain)) }
                    plain = ""
                    segments.append(.math(String(characters[(index + 2)..<end]).trimmingCharacters(in: .whitespaces)))
                    index = end + 2
                    continue
                }
            }
            else if character == "$", index + 1 < characters.count
            {
                let double = characters[index + 1] == "$"
                let start = index + (double ? 2 : 1)
                if start < characters.count, let end = closing(of: double ? ["$", "$"] : ["$"], from: start), end > start
                {
                    let inner = String(characters[start..<end])
                    //"$5 and $10" are prices, not maths
                    let looksLikeMaths = double || (!(inner.first?.isWhitespace ?? true) && !(inner.first?.isNumber ?? true)
                                                    && !(inner.last?.isWhitespace ?? true)
                                                    && !(end + 1 < characters.count && characters[end + 1].isNumber))
                    if looksLikeMaths
                    {
                        if !plain.isEmpty { segments.append(.text(plain)) }
                        plain = ""
                        segments.append(.math(inner.trimmingCharacters(in: .whitespaces)))
                        index = end + (double ? 2 : 1)
                        continue
                    }
                }
            }
            plain.append(character)
            index += 1
        }
        if !plain.isEmpty { segments.append(.text(plain)) }
        return segments
    }

    //Closes marks that are still arriving, so they do not flash on screen
    static func closeOpenMarks(_ text: String) -> String
    {
        var result = text
        if let open = result.range(of: "](", options: .backwards), !result[open.upperBound...].contains(")"),
           let bracket = result[..<open.lowerBound].lastIndex(of: "[")
        {
            let words = result[result.index(after: bracket)..<open.lowerBound]
            result = String(result[..<bracket]) + words
        }
        var backticks = 0
        var stars = 0
        var previous: Character = " "
        var inCode = false
        var index = result.startIndex
        while index < result.endIndex
        {
            let character = result[index]
            if character == "`", previous != "\\"
            {
                backticks += 1
                inCode.toggle()
            }
            else if character == "*", !inCode, previous != "\\"
            {
                let next = result.index(after: index)
                if next < result.endIndex, result[next] == "*"
                {
                    stars += 1
                    index = next
                }
            }
            previous = character
            index = result.index(after: index)
        }
        if backticks % 2 == 1 { return result + "`" }
        if stars % 2 == 1
        {
            if result.hasSuffix("**") { return String(result.dropLast(2)) }
            //One asterisk at the end is the first half of the closing pair
            return result + (result.hasSuffix("*") ? "*" : "**")
        }
        return result
    }
}
