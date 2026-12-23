import Foundation

//Only names and descriptions go in the system prompt, and the model reads the rest with a tool
//Security: a skill is only text to read, nothing in its folder is ever run

struct Skill: Equatable, Identifiable
{
    var folderName: String
    var name: String
    var description: String
    var body: String
    var folder: URL
    var notes: [String] = []
    var files: [String] = []
    var largestFile = 0

    var id: String { folderName }
}

enum SkillError: Error, LocalizedError
{
    case noName
    case unreadable(String)

    var errorDescription: String?
    {
        switch self
        {
        case .noName: return "Give the skill a name."
        case .unreadable(let name): return "The skill \"\(name)\" was saved but could not be read back."
        }
    }
}

enum SkillParser
{
    struct Parsed: Equatable
    {
        var fields: [String: String]
        var body: String
        //Kept word for word, so editing a skill does not lose another app's settings
        var otherLines: [String] = []
    }

    static func parse(_ text: String) -> Parsed?
    {
        var lines = normalised(text).components(separatedBy: "\n")
        while let first = lines.first, first.trimmingCharacters(in: .whitespaces).isEmpty { lines.removeFirst() }
        guard let first = lines.first, isFence(first) else { return nil }
        guard let end = lines.dropFirst().firstIndex(where: { isFence($0) }) else { return nil }
        let header = Array(lines[1..<end])
        let body = lines[(end + 1)...].joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        let entries = entries(header)
        var fields: [String: String] = [:]
        var others: [String] = []
        for entry in entries
        {
            if fields[entry.key] == nil { fields[entry.key] = entry.value }
            if entry.key != "name" && entry.key != "description" { others.append(contentsOf: entry.lines) }
        }
        return Parsed(fields: fields, body: body, otherLines: others)
    }

    //Some Windows editors add an invisible mark at the start
    static func normalised(_ text: String) -> String
    {
        var result = text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        if result.hasPrefix("\u{FEFF}") { result.removeFirst() }
        return result
    }

    //A "---" inside an indented value does not end the header
    private static func isFence(_ line: String) -> Bool
    {
        line.hasPrefix("---") && line.trimmingCharacters(in: .whitespaces) == "---"
    }

    static func fields(_ lines: [String]) -> [String: String]
    {
        var result: [String: String] = [:]
        for entry in entries(lines) where result[entry.key] == nil { result[entry.key] = entry.value }
        return result
    }

    struct Entry: Equatable
    {
        var key: String
        var value: String
        var lines: [String]
    }

    //Only the parts of YAML that skill headers use
    static func entries(_ lines: [String]) -> [Entry]
    {
        var result: [Entry] = []
        var index = 0
        var pendingComments: [String] = []
        while index < lines.count
        {
            let line = lines[index]
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            let indented = line.hasPrefix(" ") || line.hasPrefix("\t")
            guard !indented, !trimmed.isEmpty, !trimmed.hasPrefix("#"), let split = splitKey(trimmed) else
            {
                //A comment stays with the key that follows it
                if !trimmed.isEmpty { pendingComments.append(line) }
                index += 1
                continue
            }

            var below: [String] = []
            var next = index + 1
            while next < lines.count
            {
                let candidate = lines[next]
                let blank = candidate.trimmingCharacters(in: .whitespaces).isEmpty
                if !(candidate.hasPrefix(" ") || candidate.hasPrefix("\t") || blank) { break }
                below.append(candidate)
                next += 1
            }
            var value = ""
            var used = below.count
            let start = split.value
            if let block = blockStyle(start)
            {
                value = blockValue(below, folded: block == ">")
            }
            else if let quote = start.first, quote == "\"" || quote == "'"
            {
                //A quoted value may carry on over lines that are not indented
                var rest = below
                var extra = next
                while extra < lines.count, closingQuote(in: ([start] + rest).joined(separator: "\n"), quote: quote) == nil
                {
                    rest.append(lines[extra])
                    extra += 1
                }
                let whole = ([start] + rest).joined(separator: "\n")
                if closingQuote(in: whole, quote: quote) != nil
                {
                    value = quotedValue(whole, quote: quote)
                    used = rest.count
                }
                else
                {
                    //Never closed, so it does not swallow the rest of the header
                    value = plainValue(start, below)
                }
            }
            else
            {
                value = plainValue(start, below)
            }

            var own = Array(lines[index...(index + used)])
            while let last = own.last, last.trimmingCharacters(in: .whitespaces).isEmpty, own.count > 1 { own.removeLast() }
            result.append(Entry(key: split.key, value: value.trimmingCharacters(in: .whitespacesAndNewlines), lines: pendingComments + own))
            pendingComments = []
            index += used + 1
        }
        return result
    }

    //Splits at the first colon with a space after it, so "http://" is left alone
    private static func splitKey(_ line: String) -> (key: String, value: String)?
    {
        var search = line.startIndex
        while let colon = line[search...].firstIndex(of: ":")
        {
            let after = line.index(after: colon)
            if after == line.endIndex || line[after] == " " || line[after] == "\t"
            {
                var key = String(line[..<colon]).trimmingCharacters(in: .whitespaces)
                if key.count >= 2, let first = key.first, first == key.last, first == "\"" || first == "'"
                {
                    key = String(key.dropFirst().dropLast())
                }
                if key.isEmpty || key.hasPrefix("- ") { return nil }
                return (key, String(line[after...]).trimmingCharacters(in: .whitespaces))
            }
            search = after
        }
        return nil
    }

    //Such as "|", ">", "|-" or ">2-"
    private static func blockStyle(_ value: String) -> Character?
    {
        guard let first = value.first, first == "|" || first == ">" else { return nil }
        let rest = value.dropFirst().prefix { $0 != " " && $0 != "\t" }
        guard rest.allSatisfy({ $0 == "+" || $0 == "-" || $0.isNumber }) else { return nil }
        let tail = value.dropFirst(1 + rest.count).trimmingCharacters(in: .whitespaces)
        return tail.isEmpty || tail.hasPrefix("#") ? first : nil
    }

    //"|" keeps its line breaks and ">" joins lines into paragraphs
    private static func blockValue(_ lines: [String], folded: Bool) -> String
    {
        let indent = lines.first(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty }).map { leadingSpace($0) } ?? 0
        let stripped = lines.map { line -> String in
            line.trimmingCharacters(in: .whitespaces).isEmpty ? "" : String(line.dropFirst(min(indent, leadingSpace(line))))
        }
        if !folded { return stripped.joined(separator: "\n") }
        var text = ""
        var previousPlain = false
        for line in stripped
        {
            let plain = !line.isEmpty && !line.hasPrefix(" ") && !line.hasPrefix("\t")
            if text.isEmpty { text = line }
            else if plain && previousPlain { text += " " + line }
            else if line.isEmpty && previousPlain { text += "\n" }
            else if line.isEmpty { text += "\n" }
            else if previousPlain { text += "\n" + line }
            else { text += (text.hasSuffix("\n") ? "" : "\n") + line }
            previousPlain = plain
        }
        return text
    }

    private static func leadingSpace(_ line: String) -> Int
    {
        line.prefix { $0 == " " || $0 == "\t" }.count
    }

    private static func plainValue(_ start: String, _ below: [String]) -> String
    {
        let rest = below.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty && !$0.hasPrefix("#") }
        if start.isEmpty, !rest.isEmpty, rest.allSatisfy({ $0.hasPrefix("- ") || $0 == "-" })
        {
            return rest.map { unquoted(String($0.dropFirst()).trimmingCharacters(in: .whitespaces)) }.joined(separator: ", ")
        }
        return ([start] + rest).filter { !$0.isEmpty }.joined(separator: " ")
    }

    private static func closingQuote(in text: String, quote: Character) -> String.Index?
    {
        var index = text.index(after: text.startIndex)
        while index < text.endIndex
        {
            let character = text[index]
            if quote == "\"", character == "\\"
            {
                index = text.index(after: index)
                if index < text.endIndex { index = text.index(after: index) }
                continue
            }
            if character == quote
            {
                let after = text.index(after: index)
                if quote == "'", after < text.endIndex, text[after] == "'"
                {
                    index = text.index(after: after)
                    continue
                }
                return index
            }
            index = text.index(after: index)
        }
        return nil
    }

    private static func quotedValue(_ text: String, quote: Character) -> String
    {
        guard let close = closingQuote(in: text, quote: quote) else { return text }
        let inner = String(text[text.index(after: text.startIndex)..<close])
        //Inside quotes a line break is a space and a blank line is a line break
        var folded = ""
        let parts = inner.components(separatedBy: "\n")
        var blanks = 0
        var joined = true
        for (position, part) in parts.enumerated()
        {
            var piece = part
            let last = position == parts.count - 1
            if position > 0 { piece = String(piece.drop { $0 == " " || $0 == "\t" }) }
            var carriesOn = false
            if !last
            {
                //A lone backslash at the end joins the next line with no space
                let slashes = piece.reversed().prefix { $0 == "\\" }.count
                if quote == "\"", slashes % 2 == 1
                {
                    piece.removeLast()
                    carriesOn = true
                }
                else
                {
                    while let end = piece.last, end == " " || end == "\t" { piece.removeLast() }
                }
            }
            if position > 0, piece.isEmpty, !carriesOn, !last { blanks += 1; continue }
            if !joined { folded += blanks > 0 ? String(repeating: "\n", count: blanks) : " " }
            blanks = 0
            folded += piece
            joined = carriesOn
        }
        if quote == "'" { return folded.replacingOccurrences(of: "''", with: "'") }
        return unescaped(folded)
    }

    private static func unescaped(_ text: String) -> String
    {
        var result = ""
        var characters = Array(text)[...]
        while let character = characters.popFirst()
        {
            guard character == "\\", let code = characters.popFirst() else { result.append(character); continue }
            switch code
            {
            case "n": result.append("\n")
            case "t": result.append("\t")
            case "r": result.append("\r")
            case "0": result.append("\0")
            case "e": result.append("\u{1B}")
            case "x", "u", "U":
                let length = code == "x" ? 2 : (code == "u" ? 4 : 8)
                let digits = String(characters.prefix(length))
                if digits.count == length, let number = UInt32(digits, radix: 16), let scalar = Unicode.Scalar(number)
                {
                    result.unicodeScalars.append(scalar)
                    characters = characters.dropFirst(length)
                }
                else
                {
                    result.append("\\")
                    result.append(code)
                }
            default: result.append(code) //Covers \" \\ \/ and "\ "
            }
        }
        return result
    }

    private static func unquoted(_ value: String) -> String
    {
        guard value.count >= 2, let first = value.first, first == value.last, first == "\"" || first == "'" else { return value }
        return quotedValue(value, quote: first)
    }

    static func quoted(_ value: String) -> String
    {
        var text = ""
        for scalar in value.unicodeScalars
        {
            switch scalar
            {
            case "\\": text += "\\\\"
            case "\"": text += "\\\""
            case "\n": text += "\\n"
            case "\t": text += "\\t"
            case "\r": text += "\\r"
            default:
                if scalar.value < 0x20 || scalar.value == 0x7F { text += String(format: "\\x%02X", scalar.value) }
                else { text.unicodeScalars.append(scalar) }
            }
        }
        return "\"" + text + "\""
    }

    private static func written(_ value: String) -> String
    {
        let plain = !value.isEmpty && value.unicodeScalars.allSatisfy {
            CharacterSet.alphanumerics.contains($0) || $0 == "-" || $0 == "_" || $0 == " " || $0 == "."
        } && value == value.trimmingCharacters(in: .whitespaces) && value.first?.isLetter == true
        return plain ? value : quoted(value)
    }

    static func compose(name: String, description: String, body: String, otherLines: [String] = []) -> String
    {
        let oneLine = description.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }.joined(separator: " ")
        var header = ["name: \(written(name.trimmingCharacters(in: .whitespacesAndNewlines)))", "description: \(quoted(oneLine))"]
        header.append(contentsOf: otherLines)
        return "---\n\(header.joined(separator: "\n"))\n---\n\n\(body.trimmingCharacters(in: .whitespacesAndNewlines))\n"
    }

    static func folderName(for name: String) -> String
    {
        let mapped = name.lowercased().map { $0.isASCII && ($0.isLetter || $0.isNumber) ? $0 : "-" }
        let collapsed = String(mapped).split(separator: "-").joined(separator: "-")
        return collapsed.isEmpty ? "skill" : collapsed
    }

    static func descriptionFromBody(_ body: String) -> String
    {
        var words: [String] = []
        var inCode = false
        for line in body.components(separatedBy: "\n")
        {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("```") { inCode.toggle(); continue }
            if inCode || trimmed.hasPrefix("#") || trimmed.hasPrefix("|") || trimmed.hasPrefix("<") { continue }
            if trimmed.isEmpty
            {
                if !words.isEmpty { break }
                continue
            }
            words.append(trimmed)
        }
        return SkillPrompt.shortened(words.joined(separator: " "), to: 200)
    }
}

//Security: the model picks the file name, so only text files inside the skill's folder are read
enum SkillFiles
{
    static let MAX_BYTES = 1_000_000
    //Working files of other programs, never instructions
    static let SKIPPED_FOLDERS: Set<String> = [".git", "node_modules", "__pycache__", ".venv", "venv", ".build", ".svn"]
    static let LISTED_LIMIT = 200

    enum Problem: Error, Equatable
    {
        case badPath
        case outside
        case missing
        case notAFile
        case tooLarge(Int)
        case notText

        func text(_ path: String, skill: String) -> String
        {
            switch self
            {
            case .badPath:
                return "\"\(path)\" is not a usable path. Give a path inside the skill \"\(skill)\", such as \"reference/notes.md\", with no \"..\" and no leading \"/\"."
            case .outside: return "\"\(path)\" leads outside the skill \"\(skill)\", so it was not read."
            case .missing: return "The skill \"\(skill)\" has no file called \"\(path)\"."
            case .notAFile: return "\"\(path)\" in the skill \"\(skill)\" is a folder, not a file."
            case .tooLarge(let bytes): return "\"\(path)\" is too large to read (\(bytes / 1000) kB)."
            case .notText: return "\"\(path)\" is not a text file, so it cannot be read."
            }
        }
    }

    static func realPath(_ url: URL) -> String?
    {
        guard let pointer = realpath(url.path, nil) else { return nil }
        defer { free(pointer) }
        return String(cString: pointer)
    }

    static func locate(_ path: String, in skill: Skill) -> Result<URL, Problem>
    {
        let cleaned = path.trimmingCharacters(in: .whitespacesAndNewlines)
        if cleaned.isEmpty || cleaned.hasPrefix("/") || cleaned.hasPrefix("~") || cleaned.contains("\0") || cleaned.contains("\\")
        {
            return .failure(.badPath)
        }
        let parts = cleaned.split(separator: "/", omittingEmptySubsequences: true).map(String.init).filter { $0 != "." }
        if parts.isEmpty || parts.contains("..") { return .failure(.badPath) }
        guard let base = realPath(skill.folder) else { return .failure(.missing) }
        let target = parts.reduce(skill.folder) { $0.appendingPathComponent($1) }
        guard let real = realPath(target) else
        {
            //A link that points nowhere counts as outside the folder
            var info = stat()
            return .failure(lstat(target.path, &info) == 0 ? .outside : .missing)
        }
        //Security: compared after links are followed, so a link cannot lead out of the folder
        guard real.hasPrefix(base + "/") else { return .failure(.outside) }
        var info = stat()
        guard stat(real, &info) == 0 else { return .failure(.missing) }
        guard info.st_mode & S_IFMT == S_IFREG else { return .failure(.notAFile) }
        if info.st_size > Int64(MAX_BYTES) { return .failure(.tooLarge(Int(info.st_size))) }
        return .success(URL(fileURLWithPath: real))
    }

    static func text(_ path: String, in skill: Skill) -> Result<String, Problem>
    {
        switch locate(path, in: skill)
        {
        case .failure(let problem): return .failure(problem)
        case .success(let url):
            guard let data = try? Data(contentsOf: url) else { return .failure(.missing) }
            if data.count > MAX_BYTES { return .failure(.tooLarge(data.count)) }
            guard !data.contains(0), let text = String(data: data, encoding: .utf8) else { return .failure(.notText) }
            return .success(SkillParser.normalised(text))
        }
    }

    //Links and files that are not text are left out
    static func list(_ folder: URL) -> [String]
    {
        survey(folder).files
    }

    static func survey(_ folder: URL) -> (files: [String], largest: Int)
    {
        var found: [String] = []
        var largest = 0
        func walk(_ directory: URL, _ prefix: String, _ depth: Int)
        {
            guard depth < 6, found.count < LISTED_LIMIT else { return }
            let keys: [URLResourceKey] = [.isSymbolicLinkKey, .isDirectoryKey, .isRegularFileKey, .fileSizeKey]
            let children = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: keys)) ?? []
            for child in children.sorted(by: { $0.lastPathComponent < $1.lastPathComponent })
            {
                let name = child.lastPathComponent
                guard let values = try? child.resourceValues(forKeys: Set(keys)), values.isSymbolicLink != true else { continue }
                if values.isDirectory == true
                {
                    if !SKIPPED_FOLDERS.contains(name) && !name.hasPrefix(".") { walk(child, prefix + name + "/", depth + 1) }
                    continue
                }
                guard values.isRegularFile == true, !name.hasPrefix("."), (values.fileSize ?? 0) <= MAX_BYTES else { continue }
                if prefix.isEmpty && name == "SKILL.md" { continue }
                if BINARY_ENDINGS.contains(child.pathExtension.lowercased()) { continue }
                if found.count < LISTED_LIMIT
                {
                    found.append(prefix + name)
                    largest = max(largest, values.fileSize ?? 0)
                }
            }
        }
        walk(folder, "", 0)
        return (found, largest)
    }

    static let BINARY_ENDINGS: Set<String> = ["png", "jpg", "jpeg", "gif", "webp", "pdf", "zip", "gz", "tar", "ttf", "otf", "woff",
                                              "woff2", "mp3", "mp4", "mov", "wav", "ico", "icns", "pyc", "so", "dylib", "bin"]
}

final class SkillStore
{
    let folder: URL

    var importMaxBytes = 20_000_000
    var importMaxFiles = 1000

    init(folder: URL = AppInfo.skillsFolder)
    {
        self.folder = folder
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    static func read(folder: URL) -> Skill?
    {
        let file = folder.appendingPathComponent("SKILL.md")
        guard let data = try? Data(contentsOf: file) else { return nil }
        //Bad bytes show as marks, so the rest can still be read
        let text = String(data: data, encoding: .utf8) ?? String(decoding: data, as: UTF8.self)
        var notes: [String] = []
        var fields: [String: String] = [:]
        var body = ""
        if let parsed = SkillParser.parse(text)
        {
            fields = parsed.fields
            body = parsed.body
        }
        else
        {
            //No header means the whole file is the instructions
            let plain = SkillParser.normalised(text).trimmingCharacters(in: .whitespacesAndNewlines)
            if plain.isEmpty || plain.hasPrefix("---") { return nil }
            body = plain
            notes.append("This skill has no header, so it is named after its folder.")
        }

        var name = (fields["name"] ?? "").components(separatedBy: .newlines).joined(separator: " ").trimmingCharacters(in: .whitespaces)
        if name.isEmpty
        {
            name = folder.lastPathComponent
            if !fields.isEmpty { notes.append("This skill has no name in its header, so it is named after its folder.") }
        }
        guard !name.isEmpty else { return nil }
        var description = (fields["description"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if description.isEmpty
        {
            description = SkillParser.descriptionFromBody(body)
            notes.append(description.isEmpty
                ? "This skill has no description, so the model cannot tell when to use it. Add one with Edit."
                : "This skill has no description, so its first lines are used instead. Add one with Edit.")
        }
        if body.isEmpty { notes.append("This skill has no instructions.") }
        let others = SkillFiles.survey(folder)
        return Skill(folderName: folder.lastPathComponent, name: name, description: description, body: body, folder: folder,
                     notes: notes, files: others.files, largestFile: others.largest)
    }

    func list() -> [Skill]
    {
        let children = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        return children.compactMap { SkillStore.read(folder: $0) }.sorted { $0.name.lowercased() < $1.name.lowercased() }
    }

    @discardableResult
    func create(name: String, description: String, body: String) throws -> Skill
    {
        let cleanName = name.components(separatedBy: .newlines).joined(separator: " ").trimmingCharacters(in: .whitespaces)
        if cleanName.isEmpty { throw SkillError.noName }
        var target = folder.appendingPathComponent(SkillParser.folderName(for: cleanName), isDirectory: true)
        var counter = 2
        while FileManager.default.fileExists(atPath: target.path)
        {
            target = folder.appendingPathComponent("\(SkillParser.folderName(for: cleanName))-\(counter)", isDirectory: true)
            counter += 1
        }
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        let text = SkillParser.compose(name: cleanName, description: description, body: body)
        try text.write(to: target.appendingPathComponent("SKILL.md"), atomically: true, encoding: .utf8)
        guard let skill = SkillStore.read(folder: target) else { throw SkillError.unreadable(cleanName) }
        return skill
    }

    func update(_ skill: Skill, name: String, description: String, body: String) throws
    {
        let cleanName = name.components(separatedBy: .newlines).joined(separator: " ").trimmingCharacters(in: .whitespaces)
        if cleanName.isEmpty { throw SkillError.noName }
        let file = skill.folder.appendingPathComponent("SKILL.md")
        let existing = (try? String(contentsOf: file, encoding: .utf8)).flatMap { SkillParser.parse($0) }
        let text = SkillParser.compose(name: cleanName, description: description, body: body, otherLines: existing?.otherLines ?? [])
        try text.write(to: file, atomically: true, encoding: .utf8)
    }

    func delete(_ skill: Skill) throws
    {
        //Never delete anything but a folder directly inside the skills folder
        let parent = skill.folder.deletingLastPathComponent().standardizedFileURL.path
        guard parent == folder.standardizedFileURL.path, !skill.folderName.isEmpty, skill.folderName != ".", skill.folderName != ".." else { return }
        try FileManager.default.removeItem(at: skill.folder)
    }

    struct ImportOutcome: Equatable
    {
        var added: [String] = []
        var skipped: [String] = []
        var leftOut = 0

        var message: String
        {
            var parts: [String] = []
            if added.isEmpty { parts.append(skipped.isEmpty ? "No skills were found there." : "No new skills were imported.") }
            else { parts.append("Imported \(added.count) skill\(added.count == 1 ? "" : "s"). \(added.count == 1 ? "It is" : "They are") switched off until you turn \(added.count == 1 ? "it" : "them") on.") }
            if !skipped.isEmpty { parts.append("Skipped: " + skipped.prefix(5).joined(separator: "; ") + (skipped.count > 5 ? "; and \(skipped.count - 5) more" : "") + ".") }
            if leftOut > 0 { parts.append("\(leftOut) file\(leftOut == 1 ? " was" : "s were") left out (links and working folders are not copied).") }
            return parts.joined(separator: " ")
        }
    }

    //The originals are never moved or changed
    func importFrom(_ source: URL) throws -> [String]
    {
        try importSkills(from: source).added
    }

    func importSkills(from source: URL) throws -> ImportOutcome
    {
        var sources: [URL] = []
        if FileManager.default.fileExists(atPath: source.appendingPathComponent("SKILL.md").path)
        {
            sources = [source]
        }
        else
        {
            let children = (try? FileManager.default.contentsOfDirectory(at: source, includingPropertiesForKeys: nil)) ?? []
            sources = children.filter { FileManager.default.fileExists(atPath: $0.appendingPathComponent("SKILL.md").path) }
        }

        var outcome = ImportOutcome()
        for item in sources.sorted(by: { $0.lastPathComponent < $1.lastPathComponent })
        {
            //The folder that was picked may be a link
            let real = item.resolvingSymlinksInPath()
            let name = item.lastPathComponent
            guard SkillStore.read(folder: real) != nil else
            {
                outcome.skipped.append("\(name) (its SKILL.md could not be read)")
                continue
            }
            let target = folder.appendingPathComponent(name, isDirectory: true)
            if FileManager.default.fileExists(atPath: target.path)
            {
                outcome.skipped.append("\(name) (already here)")
                continue
            }
            do
            {
                outcome.leftOut += try copySkill(from: real, to: target)
                outcome.added.append(name)
            }
            catch let error as CopyProblem
            {
                try? FileManager.default.removeItem(at: target)
                outcome.skipped.append("\(name) (\(error.reason))")
            }
        }
        return outcome
    }

    private struct CopyProblem: Error
    {
        var reason: String
    }

    //Security: links are not copied, or the model could read whatever they point at
    private func copySkill(from source: URL, to target: URL) throws -> Int
    {
        var leftOut = 0
        var bytes = 0
        var files = 0
        func copy(_ from: URL, _ to: URL, _ depth: Int) throws
        {
            guard depth < 12 else { throw CopyProblem(reason: "its folders go too deep") }
            try FileManager.default.createDirectory(at: to, withIntermediateDirectories: true)
            let keys: Set<URLResourceKey> = [.isSymbolicLinkKey, .isDirectoryKey, .isRegularFileKey, .fileSizeKey]
            for child in try FileManager.default.contentsOfDirectory(at: from, includingPropertiesForKeys: Array(keys))
            {
                let name = child.lastPathComponent
                let values = try child.resourceValues(forKeys: keys)
                if values.isSymbolicLink == true || name == ".DS_Store" { leftOut += name == ".DS_Store" ? 0 : 1; continue }
                if values.isDirectory == true
                {
                    if SkillFiles.SKIPPED_FOLDERS.contains(name) { leftOut += 1; continue }
                    try copy(child, to.appendingPathComponent(name, isDirectory: true), depth + 1)
                    continue
                }
                guard values.isRegularFile == true else { leftOut += 1; continue }
                bytes += values.fileSize ?? 0
                files += 1
                if bytes > importMaxBytes { throw CopyProblem(reason: "it is larger than \(importMaxBytes / 1_000_000) MB") }
                if files > importMaxFiles { throw CopyProblem(reason: "it holds more than \(importMaxFiles) files") }
                let data = try Data(contentsOf: child)
                try data.write(to: to.appendingPathComponent(name))
            }
        }
        do { try copy(source, target, 0) }
        catch let problem as CopyProblem { throw problem }
        catch { throw CopyProblem(reason: "it could not be copied: \(error.localizedDescription)") }
        return leftOut
    }
}

enum SkillPrompt
{
    static let TOOL_NAME = "load_skill"
    static let FILE_TOOL_NAME = "read_skill_file"
    //Characters. A few long descriptions could fill a small context
    static let DESCRIPTION_LIMIT = 400
    static let LISTED_FILES = 30

    static func handles(_ toolName: String) -> Bool
    {
        toolName == TOOL_NAME || toolName == FILE_TOOL_NAME
    }

    //Small models call a skill's own name as a tool, which means load it
    static func handles(_ toolName: String, skills: [Skill]) -> Bool
    {
        handles(toolName) || find(toolName, in: skills) != nil
    }

    static func shortened(_ text: String, to limit: Int) -> String
    {
        let flat = text.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }.joined(separator: " ")
        guard flat.count > limit else { return flat }
        var cut = String(flat.prefix(limit))
        if let space = cut.lastIndex(of: " "), cut.distance(from: cut.startIndex, to: space) > limit / 2 { cut = String(cut[..<space]) }
        return cut.trimmingCharacters(in: CharacterSet(charactersIn: " ,;:")) + "..."
    }

    static func line(_ skill: Skill) -> String
    {
        let description = shortened(skill.description, to: DESCRIPTION_LIMIT)
        return description.isEmpty ? "- \(skill.name)\n" : "- \(skill.name): \(description)\n"
    }

    //Names the tool outright, as small models take a skill's name for a tool
    static func catalogue(_ skills: [Skill]) -> String
    {
        if skills.isEmpty { return "" }
        var text = "You have skills: sets of instructions for particular kinds of task. "
        text += "Before starting a task that matches one, call the tool \(TOOL_NAME) with that skill's name as \"name\", then follow what it returns. "
        text += "The names below are skills, not tools.\n\nSkills:\n"
        for skill in skills { text += line(skill) }
        return text
    }

    private static func budget(_ limitTokens: Int) -> Int
    {
        limitTokens > 0 ? max(400, Int(Double(limitTokens) * TokenEstimate.TEXT_CHARACTERS_PER_TOKEN)) : Int.max
    }

    static func needsParts(_ skill: Skill, limitTokens: Int) -> Bool
    {
        skill.body.count + 2 > budget(limitTokens)
    }

    private static func nameProperty(_ skills: [Skill]) -> JSONValue
    {
        .object(["type": .string("string"), "enum": .array(skills.map { .string($0.name) })])
    }

    private static let START_LINE = JSONValue.object(["type": .string("integer"), "description": .string("Line to start from, when told to read on")])

    //Small models make mistakes when offered too much, so only the tools needed are sent
    static func tools(_ skills: [Skill], limitTokens: Int = ToolResultLimit.DEFAULT_TOKENS) -> [ToolSpec]
    {
        if skills.isEmpty { return [] }
        var loaderProperties: [String: JSONValue] = ["name": nameProperty(skills)]
        if skills.contains(where: { needsParts($0, limitTokens: limitTokens) }) { loaderProperties["start_line"] = START_LINE }
        let loader = ToolSpec(name: TOOL_NAME, description: "\(TOOL_NAME): call with a skill's name to get its full instructions.",
                              parameters: .object(["type": .string("object"), "properties": .object(loaderProperties),
                                                   "required": .array([.string("name")])]))
        let withFiles = skills.filter { !$0.files.isEmpty }
        if withFiles.isEmpty { return [loader] }
        var readerProperties: [String: JSONValue] = [
            "name": nameProperty(withFiles),
            "path": .object(["type": .string("string"), "description": .string("Path inside the skill's folder")])
        ]
        if withFiles.contains(where: { $0.largestFile + 2 > budget(limitTokens) }) { readerProperties["start_line"] = START_LINE }
        let reader = ToolSpec(name: FILE_TOOL_NAME, description: "\(FILE_TOOL_NAME): read a text file from a skill's folder. It cannot run anything.",
                              parameters: .object(["type": .string("object"), "properties": .object(readerProperties),
                                                   "required": .array([.string("name"), .string("path")])]))
        return [loader, reader]
    }

    private static func find(_ wanted: String, in skills: [Skill]) -> Skill?
    {
        skills.first { $0.name.caseInsensitiveCompare(wanted) == .orderedSame } ?? skills.first { $0.folderName == wanted }
    }

    static func run(arguments: String, skills: [Skill], limitTokens: Int = ToolResultLimit.DEFAULT_TOKENS) -> ToolOutcome
    {
        run(tool: TOOL_NAME, arguments: arguments, skills: skills, limitTokens: limitTokens)
    }

    //Only skills that are switched on are passed in, so the others cannot be read
    static func run(tool called: String, arguments: String, skills: [Skill], limitTokens: Int = ToolResultLimit.DEFAULT_TOKENS) -> ToolOutcome
    {
        let json = JSONValue.parse(arguments)
        var tool = called
        var skill: Skill?
        if !handles(called)
        {
            guard let named = find(called, in: skills) else
            {
                return ToolOutcome(text: "There is no tool called \"\(called)\". To use a skill, call \(TOOL_NAME) with its name.", isError: true)
            }
            skill = named
            tool = TOOL_NAME
        }
        let wanted = (json?["name"]?.stringValue ?? json?["skill"]?.stringValue ?? json?["skill_name"]?.stringValue ?? "")
            .trimmingCharacters(in: .whitespaces)
        if skill == nil { skill = find(wanted, in: skills) }
        //No name given, but only one skill it could mean
        let candidates = tool == FILE_TOOL_NAME ? skills.filter { !$0.files.isEmpty } : skills
        if skill == nil, wanted.isEmpty, candidates.count == 1 { skill = candidates[0] }
        guard let skill else
        {
            let names = skills.map { $0.name }.joined(separator: ", ")
            let problem = wanted.isEmpty ? "Give the skill's name as \"name\"." : "There is no skill called \"\(wanted)\"."
            return ToolOutcome(text: "\(problem) Available skills: \(names)", isError: true)
        }
        let path = (tool == FILE_TOOL_NAME ? json?["path"]?.stringValue ?? json?["file"]?.stringValue : json?["file"]?.stringValue) ?? ""
        let start = max(1, json?["start_line"]?.intValue ?? 1)
        if tool == FILE_TOOL_NAME || !path.isEmpty
        {
            if path.trimmingCharacters(in: .whitespaces).isEmpty
            {
                return ToolOutcome(text: "Say which file to read with \"path\". " + filesNote(skill), isError: true)
            }
            switch SkillFiles.text(path, in: skill)
            {
            case .failure(let problem): return ToolOutcome(text: problem.text(path, skill: skill.name), isError: true)
            case .success(let text):
                return ToolOutcome(text: part(text, from: start, limitTokens: limitTokens).text)
            }
        }
        //A long skill is sent in parts, so it cannot fill a small context
        if skill.body.isEmpty { return ToolOutcome(text: "Skill: \(skill.name)\n\n(This skill has no instructions.)") }
        let body = part(skill.body, from: start, limitTokens: limitTokens)
        if body.pastEnd { return ToolOutcome(text: body.text, isError: true) }
        var text = (start == 1 ? "Skill: \(skill.name)\n\n" : "") + body.text
        if body.last && !skill.files.isEmpty { text += "\n\n" + filesNote(skill) }
        return ToolOutcome(text: text)
    }

    static func filesNote(_ skill: Skill) -> String
    {
        if skill.files.isEmpty { return "This skill has no other files." }
        var note = "Other files in this skill, which can be read but not run: " + skill.files.prefix(LISTED_FILES).joined(separator: ", ")
        if skill.files.count > LISTED_FILES { note += ", and \(skill.files.count - LISTED_FILES) more" }
        return note + "."
    }

    static func part(_ text: String, from start: Int, limitTokens: Int) -> (text: String, last: Bool, pastEnd: Bool)
    {
        var lines = text.components(separatedBy: "\n")
        if lines.last == "" { lines.removeLast() }
        if lines.isEmpty { return ("(This file is empty.)", true, false) }
        if start > lines.count { return ("There are only \(lines.count) line\(lines.count == 1 ? "" : "s").", true, true) }
        let budget = budget(limitTokens)
        var taken: [String] = []
        var used = 0
        var index = start - 1
        while index < lines.count
        {
            let line = lines[index]
            let length = line.unicodeScalars.count //One character on screen can be made of many of these
            if used + length + 1 > budget
            {
                //One very long line still has to make progress, so it is cut
                if taken.isEmpty { taken.append(String(String.UnicodeScalarView(line.unicodeScalars.prefix(budget))) + " [line cut here]"); index += 1 }
                break
            }
            taken.append(line)
            used += length + 1
            index += 1
        }
        var result = taken.joined(separator: "\n")
        if start > 1 || index < lines.count
        {
            result += "\n\n[Lines \(start) to \(index) of \(lines.count)."
            result += index < lines.count ? " This is not all of it. To read on, call the tool again with start_line \(index + 1).]" : "]"
        }
        return (result, index >= lines.count, false)
    }

    static func tokenEstimate(_ skills: [Skill]) -> Int
    {
        if skills.isEmpty { return 0 }
        return TokenEstimate.text(catalogue(skills)) + TokenEstimate.tools(tools(skills))
    }

    static func tokenEstimate(for skill: Skill) -> Int
    {
        max(1, TokenEstimate.text(line(skill)) + TokenEstimate.text(skill.name))
    }

    static func bodyTokenEstimate(_ skill: Skill) -> Int
    {
        TokenEstimate.text(skill.body)
    }
}
