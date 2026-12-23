import Foundation
import AppKit
import PDFKit

//Slow for large files, so never call it on the main thread

enum DocumentProblem: Error, LocalizedError, Equatable
{
    case unreadable(String)
    case folder(String)
    case empty(String)
    case tooLarge(String, UInt64)
    case tooLong(String)
    case damaged(String, kind: String)
    case notText(String)
    case unsupported(String, advice: String)
    case locked(String)
    case wrongPassword(String)
    case noText(String, pages: Int)

    var errorDescription: String?
    {
        switch self
        {
        case .unreadable(let name): return "\(name) could not be opened. It may have been moved or deleted, or belong to another user."
        case .folder(let name): return "\(name) is a folder. Add the files inside it instead."
        case .empty(let name): return "\(name) is empty."
        case .tooLarge(let name, let bytes): return "\(name) is too large to read (\(ByteText.string(bytes)))."
        case .tooLong(let name): return "\(name) holds more text than any model can take. Add a part of it as a file of its own."
        case .damaged(let name, let kind): return "\(name) could not be read. It is damaged, or not really \(kind)."
        case .notText(let name): return "\(name) is not a text file, a PDF or a Word file, so there is nothing in it that the model could read."
        case .unsupported(let name, let advice): return "\(name) cannot be read here. \(advice)"
        case .locked(let name): return "\(name) needs a password."
        case .wrongPassword(let name): return "That is not the password for \(name)."
        case .noText(let name, let pages): return "\(name) has no text in it. Its \(pages == 1 ? "page is a picture" : "\(pages) pages are pictures"), as a scanner makes them."
        }
    }
}

//Reads from this copy, so the file can change or go afterwards
struct DocumentFile
{
    static let MAX_BYTES: UInt64 = 256 * 1024 * 1024

    var name: String
    var data: Data

    init(name: String, data: Data)
    {
        self.name = name
        self.data = data
    }

    init(contentsOf url: URL) throws
    {
        name = url.lastPathComponent
        var isFolder: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isFolder) else { throw DocumentProblem.unreadable(name) }
        if isFolder.boolValue { throw DocumentProblem.folder(name) }
        //A pipe or a device would never come to an end
        let kind = (try? FileManager.default.attributesOfItem(atPath: url.resolvingSymlinksInPath().path))?[.type] as? FileAttributeType
        guard kind == .typeRegular, let size = ModelPaths.fileSize(url) else { throw DocumentProblem.unreadable(name) }
        if size > DocumentFile.MAX_BYTES { throw DocumentProblem.tooLarge(name, size) }
        guard let data = try? Data(contentsOf: url) else { throw DocumentProblem.unreadable(name) }
        self.data = data
    }
}

enum DocumentReader
{
    static let MAX_CHARACTERS = 16_000_000 //About four million tokens

    static func read(_ file: DocumentFile, password: String? = nil, progress: (Int, Int) -> Void = { _, _ in }) throws -> DocumentText
    {
        let (name, data) = (file.name, file.data)
        if data.isEmpty { throw DocumentProblem.empty(name) }
        let ending = (name as NSString).pathExtension.lowercased()
        let start = data.prefix(8)
        var text: DocumentText
        //What the file begins with counts for more than its name
        if data.prefix(1024).range(of: Data("%PDF-".utf8)) != nil { text = try pdf(data, name: name, password: password, progress: progress) }
        else if start.starts(with: [0x50, 0x4B, 0x03, 0x04]), ["docx", "docm", "dotx"].contains(ending) { text = try word(data, name: name) }
        else if start.starts(with: [0xD0, 0xCF, 0x11, 0xE0]), ["doc", "dot"].contains(ending) { text = try rich(data, .docFormat, name: name, kind: "a Word file") }
        else if start.starts(with: Data("{\\rtf".utf8))
        {
            var read = try rich(data, .rtf, name: name, kind: "an RTF file")
            if data.range(of: Data("\\footnote".utf8)) != nil { read.notes.append("Its footnotes could not be read.") }
            text = read
        }
        else if ending == "pdf" { throw DocumentProblem.damaged(name, kind: "a PDF") }
        else if ["doc", "docx", "docm"].contains(ending), DocumentDecoder.decode(data) == nil { throw DocumentProblem.damaged(name, kind: "a Word file") }
        else if let advice = advice(ending) { throw DocumentProblem.unsupported(name, advice: advice) }
        else
        {
            guard let decoded = DocumentDecoder.decode(data) else { throw DocumentProblem.notText(name) }
            text = DocumentText(parts: [decoded.text], notes: decoded.note.map { [$0] } ?? [])
        }
        try Task.checkCancellation()
        if text.words == 0 { throw DocumentProblem.empty(name) }
        if text.parts.reduce(0, { $0 + $1.utf8.count }) > MAX_CHARACTERS { throw DocumentProblem.tooLong(name) }
        if text.parts.contains(where: DocumentWords.hasControlMarks)
        {
            text.notes.append("Marks that chat models use themselves are written in it. Each is sent with a space inside, so that it cannot end your message early.")
        }
        return text
    }

    private static func advice(_ ending: String) -> String?
    {
        switch ending
        {
        case "xls", "xlsx", "xlsm", "xlsb", "numbers", "ods": return "Save the spreadsheet as CSV and add that."
        case "ppt", "pptx", "key", "odp": return "Save the slides as a PDF and add that."
        case "pages", "odt", "wps", "epub", "mobi": return "Save it as a PDF or a Word file and add that."
        default: return nil
        }
    }

    private static func open(_ data: Data, name: String, password: String?) throws -> PDFDocument
    {
        guard let document = PDFDocument(data: data) else { throw DocumentProblem.damaged(name, kind: "a PDF") }
        if document.isLocked, !document.unlock(withPassword: password ?? "")
        {
            throw password == nil ? DocumentProblem.locked(name) : DocumentProblem.wrongPassword(name)
        }
        if document.pageCount == 0 { throw DocumentProblem.damaged(name, kind: "a PDF") }
        return document
    }

    private static func pdf(_ data: Data, name: String, password: String?, progress: (Int, Int) -> Void) throws -> DocumentText
    {
        let document = try open(data, name: name, password: password)
        let count = document.pageCount
        var pages: [String] = []
        var lost: [Int] = []
        var pictures: [Int] = []
        var garbled: [Int] = []
        var characters = 0
        for index in 0..<count
        {
            try Task.checkCancellation()
            autoreleasepool
            {
                guard let page = document.page(at: index) else
                {
                    lost.append(index + 1)
                    pages.append("")
                    return
                }
                var text = tidy(page.string ?? "")
                if isGarbled(text)
                {
                    garbled.append(index + 1)
                    text = ""
                }
                else if text.isEmpty, holdsPictures(page) { pictures.append(index + 1) }
                text = [text, filledIn(page, besides: text)].filter { !$0.isEmpty }.joined(separator: "\n")
                pages.append(text)
                characters += text.utf8.count
            }
            if characters > MAX_CHARACTERS { throw DocumentProblem.tooLong(name) }
            progress(index + 1, count)
        }
        if pages.allSatisfy({ $0.isEmpty }) { throw DocumentProblem.noText(name, pages: count) }

        var notes: [String] = []
        if !lost.isEmpty { notes.append("\(list(lost)) could not be read.") }
        if !garbled.isEmpty { notes.append("\(list(garbled)) \(garbled.count == 1 ? "has" : "have") text in a font that does not say which letters it draws, so \(garbled.count == 1 ? "it was" : "they were") left out.") }
        if !pictures.isEmpty { notes.append("\(list(pictures)) \(pictures.count == 1 ? "is a picture" : "are pictures") without text, so the model is not given what \(pictures.count == 1 ? "it shows" : "they show").") }
        if data.suffix(2048).range(of: Data("%%EOF".utf8)) == nil { notes.append("The end of the file is missing, so there may have been more pages.") }
        return DocumentText(parts: Hyphens.joined(pages), paged: true, notes: notes)
    }

    static func list(_ pages: [Int]) -> String
    {
        var runs: [ClosedRange<Int>] = []
        for page in pages
        {
            if let last = runs.last, last.upperBound + 1 == page { runs[runs.count - 1] = last.lowerBound...page }
            else { runs.append(page...page) }
        }
        var words = runs.map { $0.count == 1 ? "\($0.lowerBound)" : $0.count == 2 ? "\($0.lowerBound), \($0.upperBound)" : "\($0.lowerBound) to \($0.upperBound)" }
        if words.count > 8 { words = Array(words.prefix(7)) + ["\(runs[7...].reduce(0) { $0 + $1.count }) more"] }
        let end = words.removeLast()
        return (pages.count == 1 ? "Page " : "Pages ") + (words.isEmpty ? end : words.joined(separator: ", ") + " and " + end)
    }

    //Letters joined into one character hide the word from a model
    private static let LIGATURES: [Character: String] = ["\u{FB00}": "ff", "\u{FB01}": "fi", "\u{FB02}": "fl", "\u{FB03}": "ffi", "\u{FB04}": "ffl", "\u{FB05}": "st", "\u{FB06}": "st"]

    static func tidy(_ text: String) -> String
    {
        var made = ""
        made.reserveCapacity(text.utf8.count)
        for character in text
        {
            if let letters = LIGATURES[character] { made += letters }
            else if character.isNewline { made += "\n" }
            else if character == "\u{A0}" { made += " " }
            else if let scalar = character.unicodeScalars.first, scalar.value < 32 || scalar.value == 127, character != "\t" { made += character == "\u{02}" ? "-" : "" } //2 is a hyphen at a line's end in some files
            else { made.append(character) }
        }
        return made.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    //Happens when a font has no list of its letters
    private static func isGarbled(_ text: String) -> Bool
    {
        var (all, unknown) = (0, 0)
        for scalar in text.unicodeScalars where scalar.value > 32
        {
            all += 1
            if scalar.value == 0xFFFD || scalar.properties.generalCategory == .privateUse || scalar.properties.generalCategory == .unassigned { unknown += 1 }
        }
        return unknown * 3 > all && unknown > 0
    }

    private static func holdsPictures(_ page: PDFPage) -> Bool
    {
        guard let dictionary = page.pageRef?.dictionary else { return false }
        var place: CGPDFDictionaryRef? = dictionary
        for _ in 0..<32 //A page can take its resources from the pages above it
        {
            guard let here = place else { return false }
            var resources: CGPDFDictionaryRef?
            var drawn: CGPDFDictionaryRef?
            if CGPDFDictionaryGetDictionary(here, "Resources", &resources), let resources
            {
                return CGPDFDictionaryGetDictionary(resources, "XObject", &drawn) && drawn.map { CGPDFDictionaryGetCount($0) > 0 } == true
            }
            var parent: CGPDFDictionaryRef?
            place = CGPDFDictionaryGetDictionary(here, "Parent", &parent) ? parent : nil
        }
        return false
    }

    private static func filledIn(_ page: PDFPage, besides text: String) -> String
    {
        page.annotations.compactMap
        { note in
            if note.type == "Widget", let value = note.widgetStringValue?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty
            {
                if note.widgetFieldType == .button { return nil }
                let field = note.fieldName ?? ""
                return "[filled in\(field.isEmpty ? "" : ", " + field)] " + value
            }
            guard note.type == "FreeText", let written = note.contents?.trimmingCharacters(in: .whitespacesAndNewlines), !written.isEmpty, !text.contains(written) else { return nil }
            return "[written on the page] " + written
        }.joined(separator: "\n")
    }

    static func pictures(of file: DocumentFile, password: String? = nil, pages: ClosedRange<Int>, each: (PreparedPicture) -> Void) throws
    {
        let document = try open(file.data, name: file.name, password: password)
        for number in pages where number >= 1 && number <= document.pageCount
        {
            try Task.checkCancellation()
            try autoreleasepool
            {
                guard let page = document.page(at: number - 1) else { return }
                let box = page.bounds(for: .cropBox)
                let scale = 2048 / max(box.width, box.height, 1)
                let turned = page.rotation % 180 != 0
                let size = CGSize(width: (turned ? box.height : box.width) * scale, height: (turned ? box.width : box.height) * scale)
                var place = CGRect(origin: .zero, size: size)
                guard let image = page.thumbnail(of: size, for: .cropBox).cgImage(forProposedRect: &place, context: nil, hints: nil),
                      let data = NSBitmapImageRep(cgImage: image).representation(using: .jpeg, properties: [.compressionFactor: 0.9]) else { throw DocumentProblem.damaged(file.name, kind: "a PDF") }
                var picture = try PicturePreparer.prepare(data, name: "\((file.name as NSString).deletingPathExtension), page \(number).jpg")
                picture.fullDetail = true
                each(picture)
            }
        }
    }

    //Always name the type, if left to guess it would run a web page
    private static func rich(_ data: Data, _ type: NSAttributedString.DocumentType, name: String, kind: String) throws -> DocumentText
    {
        guard let read = try? NSAttributedString(data: data, options: [.documentType: type], documentAttributes: nil) else { throw DocumentProblem.damaged(name, kind: kind) }
        try Task.checkCancellation()
        let text = tables(read)
        let pictures = text.filter { $0 == "\u{FFFC}" }.count
        let clean = text.replacingOccurrences(of: "\u{FFFC}", with: "").replacingOccurrences(of: "\u{2028}", with: "\n").replacingOccurrences(of: "\u{0C}", with: "\n")
        let note = "\(pictures == 1 ? "A picture in it was" : "\(pictures) pictures in it were") left out."
        return DocumentText(parts: [clean.trimmingCharacters(in: .whitespacesAndNewlines)], notes: pictures > 0 ? [note] : [])
    }

    //The system puts every cell on its own line, this puts a row on one line
    private static func tables(_ read: NSAttributedString) -> String
    {
        let whole = read.string as NSString
        var made = ""
        var row: (table: ObjectIdentifier, number: Int, column: Int)?
        var place = 0
        while place < whole.length
        {
            let range = whole.paragraphRange(for: NSRange(location: place, length: 0))
            let style = read.attribute(.paragraphStyle, at: range.location, effectiveRange: nil) as? NSParagraphStyle
            let cell = style?.textBlocks.compactMap { $0 as? NSTextTableBlock }.last
            var line = whole.substring(with: range)
            if let cell
            {
                line = line.trimmingCharacters(in: .newlines)
                let here = (ObjectIdentifier(cell.table), cell.startingRow, cell.startingColumn)
                if let row, row.table == here.0, row.number == here.1 { made += (row.column == here.2 ? " " : " | ") + line }
                else { made += (made.isEmpty || made.hasSuffix("\n") ? "" : "\n") + line }
                row = here
            }
            else
            {
                if row != nil { made += "\n" }
                row = nil
                made += line
            }
            place = NSMaxRange(range)
        }
        return made
    }

    //The system's reader leaves out footnotes, headers and comments
    private static func word(_ data: Data, name: String) throws -> DocumentText
    {
        let main = try rich(data, .officeOpenXML, name: name, kind: "a Word file")
        var text = main.parts[0]
        var notes = main.notes
        let parts = WordParts(data)
        if let parts { text = parts.boxesOnce(text) }
        func letters(_ words: String) -> String { String(words.unicodeScalars.filter { !CharacterSet.whitespacesAndNewlines.contains($0) }) }
        let body = letters(text) as NSString
        var reached = 0
        //Carries on from the last one found, as searching from the start is very slow
        func isRead(_ paragraph: String) -> Bool
        {
            let wanted = letters(paragraph)
            if wanted.isEmpty { return true }
            let found = body.range(of: wanted, options: .literal, range: NSRange(location: reached, length: body.length - reached))
            if found.location == NSNotFound { return body.contains(wanted) }
            reached = NSMaxRange(found)
            return true
        }
        func add(_ title: String, _ paragraphs: [String], once: Bool = false)
        {
            var seen: Set<String> = []
            let fresh = paragraphs.filter { !letters($0).isEmpty && (seen.insert($0).inserted || !once) }
            if !fresh.isEmpty { text += "\n\n[\(title)]\n" + fresh.joined(separator: "\n") }
        }
        if let parts
        {
            add("Elsewhere in the file", (parts.paragraphs("word/document.xml") ?? []).filter { !isRead($0) })
            add("Footnotes", parts.paragraphs("word/footnotes.xml") ?? [])
            add("Endnotes", parts.paragraphs("word/endnotes.xml") ?? [])
            add("Comments", parts.paragraphs("word/comments.xml") ?? [])
            add("Headers and footers", parts.names.filter { $0.range(of: #"^word/(header|footer)\d*\.xml$"#, options: .regularExpression) != nil }.sorted().flatMap { parts.paragraphs($0) ?? [] }, once: true)
        }
        else { notes.append("Its footnotes and headers could not be looked up.") }
        return DocumentText(parts: [text], notes: notes)
    }
}

enum Hyphens
{
    private static let CUT = try! NSRegularExpression(pattern: #"(\p{L}+)([-\u00AD\u2010])[ \t]*\n[ \t]*(\p{Ll}+)"#)
    private static let STAY: Set<String> = ["and", "or", "to", "und", "oder", "et", "ou"]

    //Uses the word if it is whole elsewhere in the document, then the dictionary
    static func joined(_ pages: [String]) -> [String]
    {
        guard pages.contains(where: { CUT.firstMatch(in: $0, range: NSRange($0.startIndex..., in: $0)) != nil }) else { return pages }
        var whole: Set<String> = []
        for page in pages
        {
            for word in page.lowercased().split(whereSeparator: { !$0.isLetter && $0 != "-" }) { whole.insert(String(word)) }
        }
        return pages.map
        { page in
            let text = page as NSString
            var made = ""
            var place = 0
            for match in CUT.matches(in: page, range: NSRange(location: 0, length: text.length))
            {
                let (first, mark, second) = (text.substring(with: match.range(at: 1)), text.substring(with: match.range(at: 2)), text.substring(with: match.range(at: 3)))
                made += text.substring(with: NSRange(location: place, length: match.range.location - place))
                let (low, high) = (first.lowercased(), second.lowercased())
                if STAY.contains(high) { made += text.substring(with: match.range) }
                else if mark == "\u{AD}" || whole.contains(low + high) { made += first + second }
                else if whole.contains(low + "-" + high) || (isWord(low) && isWord(high) && !isWord(low + high)) { made += first + "-" + second }
                else { made += first + second }
                place = NSMaxRange(match.range)
            }
            return (made + text.substring(from: place)).replacingOccurrences(of: "\u{AD}", with: "")
        }
    }

    private static func isWord(_ word: String) -> Bool { word.count > 2 && DICTIONARY.contains(word) }

    //The word list every Mac has
    private static let DICTIONARY: Set<String> =
    {
        guard let text = try? String(contentsOfFile: "/usr/share/dict/words", encoding: .utf8) else { return [] }
        return Set(text.split(separator: "\n").map { $0.lowercased() })
    }()
}
