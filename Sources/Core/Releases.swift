import Foundation

struct AppVersion: Comparable, Hashable
{
    static let MOST_PARTS = 4

    let parts: [Int]

    //"0.3.1" or "v0.3.1". Anything else, such as "1.0-beta", is not a version to offer
    init?(_ tag: String)
    {
        let pieces = (tag.first == "v" ? tag.dropFirst() : tag[...]).split(separator: ".", omittingEmptySubsequences: false)
        let numbers = pieces.compactMap { $0.count <= 6 && $0.allSatisfy { ("0"..."9").contains($0) } ? Int($0) : nil }
        guard numbers.count == pieces.count, pieces.count <= AppVersion.MOST_PARTS else { return nil }
        parts = numbers
    }

    var text: String { parts.map(String.init).joined(separator: ".") }

    private var padded: [Int] { parts + Array(repeating: 0, count: AppVersion.MOST_PARTS - parts.count) }

    static func == (left: AppVersion, right: AppVersion) -> Bool { left.padded == right.padded }
    static func < (left: AppVersion, right: AppVersion) -> Bool { left.padded.lexicographicallyPrecedes(right.padded) }
    func hash(into hasher: inout Hasher) { hasher.combine(padded) }
}

struct AppRelease: Equatable
{
    var version: AppVersion
    var notes: String
    var download: URL
    var file: ReleaseFile? //Nil when GitHub does not give its size and sum
}

enum ReleaseFeed
{
    static let MOST_BYTES = 1024 * 1024
    static let MOST_NOTES = 20_000 //Letters kept of one version's notes
    static let FOLDER = "/SleepyVL/localise/releases/"

    static var url: URL
    {
        //The tests point this at a pretend GitHub
        if let other = ProcessInfo.processInfo.environment["LOCALISE_RELEASES"], let url = URL(string: other) { return url }
        return URL(string: "https://api.github.com/repos/SleepyVL/localise/releases?per_page=20")!
    }

    //Nil when GitHub cannot be reached or answers something else
    static func fetch() async -> [AppRelease]?
    {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue(AppInfo.name, forHTTPHeaderField: "User-Agent") //The usual one also says which macOS this is
        let session = URLSession(configuration: .ephemeral)
        defer { session.finishTasksAndInvalidate() }
        guard let (data, response) = try? await session.data(for: request), (response as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        return read(data)
    }

    //Newest first
    static func read(_ data: Data) -> [AppRelease]?
    {
        guard data.count <= MOST_BYTES, let list = (try? JSONDecoder().decode(JSONValue.self, from: data))?.arrayValue else { return nil }
        return list.compactMap(release).sorted { $0.version > $1.version }
    }

    private static func release(_ value: JSONValue) -> AppRelease?
    {
        guard let fields = value.objectValue, fields["draft"]?.boolValue != true, fields["prerelease"]?.boolValue != true,
              let version = fields["tag_name"]?.stringValue.flatMap(AppVersion.init),
              let page = fields["html_url"]?.stringValue.flatMap(ourLink) else { return nil }
        let image = (fields["assets"]?.arrayValue ?? []).lazy.compactMap(\.objectValue)
            .compactMap { asset in asset["browser_download_url"]?.stringValue.flatMap { $0.lowercased().hasSuffix(".dmg") ? ourLink($0) : nil }.map { (asset, $0) } }.first
        return AppRelease(version: version, notes: String(ReleaseNotes.changes(in: fields["body"]?.stringValue ?? "").prefix(MOST_NOTES)),
                          download: image?.1 ?? page, file: image.flatMap { file($0.0, at: $0.1) })
    }

    private static func file(_ asset: [String: JSONValue], at link: URL) -> ReleaseFile?
    {
        guard let bytes = asset["size"]?.intValue, bytes > 0, let digest = asset["digest"]?.stringValue?.lowercased(), digest.hasPrefix("sha256:") else { return nil }
        let sum = String(digest.dropFirst(7))
        return sum.count == 64 && sum.allSatisfy { $0.isASCII && $0.isHexDigit } ? ReleaseFile(url: link, bytes: Int64(bytes), sha256: sum) : nil
    }

    //A button opens this link, so it has to be a page or file of ours
    static func ourLink(_ text: String) -> URL?
    {
        guard let link = URL(string: text), let parts = URLComponents(url: link, resolvingAgainstBaseURL: true), parts.scheme == "https", parts.host == "github.com",
              parts.user == nil, parts.password == nil, parts.port == nil, parts.query == nil, parts.fragment == nil,
              parts.path.hasPrefix(FOLDER), !parts.path.components(separatedBy: CharacterSet(charactersIn: "/\\")).contains(where: { $0 == ".." || $0 == "." }) else { return nil }
        return link
    }
}

enum ReleaseNotes
{
    static let MOST_LINES = 3
    static let LONGEST_LINE = 110

    //Release pages also say how to install the app, which somebody who has it does not need
    static func changes(in body: String) -> String
    {
        let lines = body.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        let end = lines.firstIndex { $0.lowercased().hasPrefix("## install") || $0.hasPrefix("For Intel and Apple silicon Macs") } ?? lines.count
        return lines[..<end].joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    //CHANGES.md has a "## 0.3.1" heading for each version
    static func sections(of file: String) -> [(version: AppVersion, notes: String)]
    {
        var found: [(version: AppVersion, notes: String)] = []
        for line in file.components(separatedBy: "\n")
        {
            if line.hasPrefix("## "), let version = AppVersion(line.dropFirst(3).trimmingCharacters(in: .whitespaces)) { found.append((version, "")) }
            else if !found.isEmpty { found[found.count - 1].notes += line + "\n" }
        }
        return found.map { ($0.version, $0.notes.trimmingCharacters(in: .whitespacesAndNewlines)) }
    }

    //What fits in the small box. A point that starts in bold is cut to its bold words
    static func short(_ notes: String) -> (lines: [String], more: Bool)
    {
        let points = notes.components(separatedBy: "\n").filter { $0.hasPrefix("- ") || $0.hasPrefix("* ") }.map { String($0.dropFirst(2)) }
        let paragraphs = notes.components(separatedBy: "\n\n").filter { !$0.hasPrefix("#") && !$0.isEmpty }
        let chosen = points.isEmpty ? Array(paragraphs.prefix(1)) : Array(points.prefix(MOST_LINES))
        let lines = chosen.map { cut(plain(lead($0))) }
        return (lines, letters(lines.joined()) != letters(plain(notes)))
    }

    private static func lead(_ point: String) -> String
    {
        guard point.hasPrefix("**"), let end = point.dropFirst(2).range(of: "**") else { return point }
        return String(point[..<end.upperBound])
    }

    private static func plain(_ markdown: String) -> String
    {
        let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        return ((try? AttributedString(markdown: markdown, options: options)).map { String($0.characters) } ?? markdown).replacingOccurrences(of: "\n", with: " ")
    }

    private static func letters(_ text: String) -> String { text.filter { $0.isLetter || $0.isNumber } }

    private static func cut(_ line: String) -> String
    {
        guard line.count > LONGEST_LINE else { return line }
        let start = line.prefix(LONGEST_LINE)
        return String(start[..<(start.lastIndex(of: " ") ?? start.endIndex)]).trimmingCharacters(in: .punctuationCharacters) + "…"
    }
}

//What the small box and the full list say
struct UpdateNews: Equatable, Identifiable
{
    var version: AppVersion
    var download: URL? //Nil when this is the version that is running
    var parts: [Part]
    var file: ReleaseFile?

    struct Part: Equatable
    {
        var version: AppVersion
        var notes: String
    }

    var id: String { version.text + (download == nil ? " here" : "") }
    var title: String { download == nil ? "Updated to \(AppInfo.name) \(version.text)" : "\(AppInfo.name) \(version.text) is available" }
    var lines: [String] { ReleaseNotes.short(parts.first?.notes ?? "").lines }
    var hasMore: Bool { parts.count > 1 || ReleaseNotes.short(parts.first?.notes ?? "").more }

    //Every version since the one in use, not only the newest
    static func available(_ releases: [AppRelease], current: AppVersion) -> UpdateNews?
    {
        let newer = releases.filter { $0.version > current }.sorted { $0.version > $1.version }
        guard let newest = newer.first else { return nil }
        return UpdateNews(version: newest.version, download: newest.download, parts: newer.map { Part(version: $0.version, notes: $0.notes) }, file: newest.file)
    }

    //Before is nil when the last version did not keep a note of itself
    static func here(_ file: String, current: AppVersion, before: AppVersion?) -> UpdateNews?
    {
        let parts = ReleaseNotes.sections(of: file).filter { $0.version <= current && $0.version > (before ?? current) || $0.version == current }
        guard parts.first?.version == current else { return nil }
        return UpdateNews(version: current, download: nil, parts: parts.map { Part(version: $0.version, notes: $0.notes) })
    }
}
