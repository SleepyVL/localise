import Foundation

//Finds keys and passwords in a server's settings, so they are never shown or told to the model

enum MCPSecrets
{
    static let HIDDEN = "(hidden)"
    private static let WORDS: Set<String> = ["key", "apikey", "token", "secret", "password", "passwd", "pass", "pwd", "auth", "authorization", "credential", "credentials", "bearer", "header", "headers",
                                             "pat", "jwt", "cookie", "cookies"]
    private static let ENDINGS = ["key", "token", "secret", "password"]
    private static let STARTS = ["sk-", "sk_", "pk-", "pk_", "rk_", "ghp_", "gho_", "ghu_", "ghs_", "ghr_", "github_pat_", "glpat-", "xoxb-", "xoxp-", "xoxa-", "xapp-", "hf_", "gsk_", "npm_", "pypi-",
                                 "AKIA", "ASIA", "AIza", "ya29.", "eyJ", "ntn_", "secret_", "lin_api_", "figd_", "tvly-", "shpat_", "dop_v1_", "SG."]

    static func isSecret(name: String) -> Bool
    {
        let words = name.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init)
        return name == "-H" || words.contains { word in WORDS.contains(word) || ENDINGS.contains { word.hasSuffix($0) } }
    }

    static func setting(_ word: String) -> (name: String, value: String)?
    {
        guard let cut = word.firstIndex(of: "="), let first = word.first, first == "_" || (first.isASCII && first.isLetter),
              word[..<cut].allSatisfy({ $0 == "_" || ($0.isASCII && ($0.isLetter || $0.isNumber)) }) else { return nil }
        return (String(word[..<cut]), String(word[word.index(after: cut)...]))
    }

    //A digit is needed, so that "sk-learn" is only a name
    static func hasKeyStart(_ word: String) -> Bool
    {
        STARTS.contains { word.hasPrefix($0) && word.count > $0.count + 2 } && (word.contains { $0.isNumber } || word.count > 19)
    }

    static func looksLikeKey(_ word: String) -> Bool
    {
        guard !word.contains(where: { $0 == "/" || $0.isWhitespace }) else { return false }
        if hasKeyStart(word) { return true }
        let mixed = word.split { "-_.".contains($0) }.filter { piece in piece.contains { $0.isLetter } && piece.contains { $0.isNumber } }
        return mixed.contains { $0.count > 15 } || (word.count > 19 && !mixed.isEmpty)
    }

    //Some files hold a whole line in "command", so only a plain program name is shown
    static func program(_ command: String) -> String
    {
        let command = command.trimmingCharacters(in: .whitespacesAndNewlines)
        var first = command
        if command.contains(where: \.isWhitespace), !isFile(command)
        {
            var words = MCPAdding.words(command) ?? command.split(whereSeparator: \.isWhitespace).map(String.init)
            if words.first == "env" { words.removeFirst() }
            first = words.first ?? ""
        }
        let name = (first as NSString).lastPathComponent
        return name.isEmpty || first.contains(where: { "=$".contains($0) }) || first.contains("://") || hasKeyStart(name) ? "a program" : name
    }

    private static func isFile(_ command: String) -> Bool
    {
        command.hasPrefix("/") || command.hasPrefix("~") ? FileManager.default.fileExists(atPath: (command as NSString).expandingTildeInPath) : false
    }

    static func values(in words: [String]) -> [String]
    {
        var found: [String] = []
        var previous = ""
        var tool = MCPAdding.tool(in: words) //The name of the tool is not a key, however long
        for word in words
        {
            let isFlag = word.hasPrefix("-")
            if !isFlag, isSecret(name: previous), previous.hasPrefix("-") { found += parts(word) }
            if word.hasPrefix("-H"), word.count > 2 { found += parts(String(word.dropFirst(2))) } //-H"Name: value"
            if let cut = word.firstIndex(of: "=")
            {
                let (name, value) = (String(word[..<cut]), String(word[word.index(after: cut)...]))
                if isSecret(name: name) || setting(word) != nil { found += parts(value) }
                if let inner = setting(value) { found += parts(inner.value) } //--env=NAME=value
            }
            found += addressValues(word)
            if word == tool { tool = nil }
            else if !word.contains("/") { found += word.split { !$0.isLetter && !$0.isNumber && !"-_.".contains($0) }.map(String.init).filter { !isScript($0) && looksLikeKey($0) } }
            previous = word
        }
        return found
    }

    private static func isScript(_ word: String) -> Bool { ["py", "js", "mjs", "cjs", "ts", "rb", "json"].contains((word as NSString).pathExtension) }

    //The login, everything after "?" and any part of the path that looks like a key
    static func addressValues(_ text: String) -> [String]
    {
        guard let start = text.range(of: "://") else { return [] }
        var found: [String] = []
        let rest = text[start.upperBound...]
        let host = rest.prefix { $0 != "/" && $0 != "?" && $0 != "#" }
        if let at = host.lastIndex(of: "@") { found += host[..<at].split(separator: ":").map(String.init) + [String(host[..<at])] }
        for piece in rest.dropFirst(host.count).prefix(while: { $0 != "?" && $0 != "#" }).split(separator: "/").map(String.init)
        {
            let plain = piece.removingPercentEncoding ?? piece
            if looksLikeKey(plain) || piece.count > 31 { found += [piece, plain] }
        }
        for mark in ["?", "#"]
        {
            guard let cut = rest.firstIndex(of: Character(mark)) else { continue }
            for pair in rest[rest.index(after: cut)...].split(whereSeparator: { "&#".contains($0) })
            {
                let value = String(pair.split(separator: "=", maxSplits: 1).last ?? "")
                found += [value, value.removingPercentEncoding ?? value]
            }
        }
        return found
    }

    static func parts(_ value: String) -> [String]
    {
        var found = [value] + value.split(separator: " ").map(String.init).filter { $0.count > 7 }
        if let colon = value.firstIndex(of: ":") { found.append(value[value.index(after: colon)...].trimmingCharacters(in: .whitespaces)) }
        for piece in value.split(separator: ";")
        {
            let piece = piece.trimmingCharacters(in: .whitespaces)
            if piece != value { found.append(piece) }
            if let cut = piece.firstIndex(of: "=") { found.append(String(piece[piece.index(after: cut)...])) }
        }
        return found
    }

    static func hide(_ values: [String], in text: String) -> String
    {
        //Longest first, so a value that holds another is hidden whole
        Set(values).filter { !$0.isEmpty }.sorted { ($0.count, $0) > ($1.count, $1) }.reduce(text) { $0.replacingOccurrences(of: $1, with: HIDDEN) }
    }
}

extension MCPConfig.Server
{
    //Values such as "1" and "on" are left, as hiding them would garble the text
    func hiding(_ text: String) -> String
    {
        let line = command.map { $0.contains(where: \.isWhitespace) ? MCPAdding.words($0) ?? $0.split(whereSeparator: \.isWhitespace).map(String.init) : [$0] } ?? []
        var values = env.values.flatMap { [$0] + MCPSecrets.addressValues($0) } + headers.values.flatMap(MCPSecrets.parts)
        values += MCPSecrets.values(in: line + args) + MCPSecrets.addressValues(url ?? "")
        return MCPSecrets.hide(values.filter { $0.count > 3 }, in: text)
    }
}
