import Foundation

enum CodeFile
{
    private static let ENDINGS: [String: String] =
    [
        "html": "html", "htm": "html", "xhtml": "html", "svg": "svg", "css": "css", "xml": "xml",
        "javascript": "js", "js": "js", "mjs": "mjs", "jsx": "jsx", "typescript": "ts", "ts": "ts", "tsx": "tsx",
        "json": "json", "yaml": "yaml", "yml": "yml", "toml": "toml", "csv": "csv", "sql": "sql",
        "python": "py", "py": "py", "ruby": "rb", "php": "php", "perl": "pl", "lua": "lua", "r": "r",
        "c": "c", "h": "h", "cpp": "cpp", "c++": "cpp", "csharp": "cs", "c#": "cs", "cs": "cs", "java": "java",
        "kotlin": "kt", "swift": "swift", "go": "go", "rust": "rs", "rs": "rs", "dart": "dart",
        "bash": "sh", "sh": "sh", "shell": "sh", "zsh": "sh", "powershell": "ps1", "bat": "bat",
        "markdown": "md", "md": "md", "latex": "tex", "tex": "tex", "diff": "diff"
    ]

    private static let NAME_LIMIT = 60 //Characters

    static func ending(language: String, code: String) -> String
    {
        let name = language.lowercased().split(whereSeparator: { $0 == " " || $0 == "," || $0 == "{" }).first.map(String.init) ?? ""
        if let known = ENDINGS[name] { return known }
        return name.isEmpty && startsLikePage(code) ? "html" : "txt"
    }

    static func opensInBrowser(language: String, code: String) -> Bool
    {
        switch ending(language: language, code: code)
        {
        case "html": return startsLikePage(code)
        case "svg":  return code.range(of: "<svg", options: .caseInsensitive) != nil
        default:     return false
        }
    }

    static func name(language: String, code: String) -> String
    {
        let ending = ending(language: language, code: code)
        let title = ending == "html" ? self.title(of: code) : nil
        return (title ?? (ending == "html" ? "page" : "code")) + "." + ending
    }

    static func write(_ code: String, to file: URL) throws
    {
        let text = code.hasSuffix("\n") ? code : code + "\n"
        try Data(text.utf8).write(to: file, options: .atomic)
    }

    //The same page always gets the same place, so a game keeps its saved scores
    static func keepForBrowser(language: String, code: String, in folder: URL) throws -> URL
    {
        let name = name(language: language, code: code)
        let place = folder.appendingPathComponent(mark(name), isDirectory: true)
        try FileManager.default.createDirectory(at: place, withIntermediateDirectories: true)
        let file = place.appendingPathComponent(name)
        try write(code, to: file)
        return file
    }

    private static func startsLikePage(_ code: String) -> Bool
    {
        let start = code.prefix(2_000).lowercased()
        return start.contains("<!doctype html") || start.contains("<html")
    }

    private static func title(of code: String) -> String?
    {
        guard let open = code.range(of: "<title>", options: .caseInsensitive),
              let close = code.range(of: "</title>", options: .caseInsensitive, range: open.upperBound..<code.endIndex) else { return nil }
        let kept = code[open.upperBound..<close.lowerBound].map { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" ? $0 : " " }
        let words = String(kept).split(separator: " ").joined(separator: " ")
        let short = String(words.prefix(NAME_LIMIT)).trimmingCharacters(in: .whitespaces)
        return short.isEmpty ? nil : short
    }

    //Swift's own hash changes on every run
    private static func mark(_ text: String) -> String
    {
        var value: UInt64 = 0xcbf29ce484222325
        for byte in text.utf8 { value = (value ^ UInt64(byte)) &* 0x100000001b3 }
        return String(value, radix: 16)
    }
}
