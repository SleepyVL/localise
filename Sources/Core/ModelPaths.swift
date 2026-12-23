import Foundation

//Security: names from the network are untrusted, so they are cleaned and the path is checked again

enum ModelPaths
{
    static let MAX_FILE_BYTES = 200 //The file system allows 255, and ".part.json" has to fit after it
    static let MAX_FOLDER_BYTES = 100
    static let MAX_FOLDERS = 5

    //Characters that look like a slash or a full stop
    private static let lookalikes: Set<Unicode.Scalar> = [
        "\u{2044}", "\u{2215}", "\u{29F8}", "\u{FF0F}", "\u{FF3C}", "\u{2216}", "\u{29F5}", "\u{FE68}",
        "\u{FF0E}", "\u{2024}", "\u{2025}", "\u{2026}", "\u{FE52}", "\u{3002}", "\u{FF61}", "\u{FF1A}"
    ]

    static func safeName(_ raw: String, maxBytes: Int = MAX_FILE_BYTES) -> String
    {
        var cleaned = String.UnicodeScalarView()
        //One spelling of accented letters, so the same name always gives the same file
        for scalar in raw.precomposedStringWithCanonicalMapping.unicodeScalars
        {
            switch scalar.properties.generalCategory
            {
            //Removes invisible marks, including ones that reverse the reading order
            case .control, .format, .surrogate, .privateUse, .unassigned, .lineSeparator, .paragraphSeparator:
                continue
            default:
                break
            }
            if scalar == "/" || scalar == "\\" || scalar == ":" || lookalikes.contains(scalar)
            {
                cleaned.append("_")
            }
            else if scalar.properties.isWhitespace
            {
                cleaned.append(" ")
            }
            else
            {
                cleaned.append(scalar)
            }
        }
        var name = String(cleaned).trimmingCharacters(in: .whitespaces)
        //Stops hidden files, and "." and ".."
        while name.hasPrefix(".") || name.hasPrefix(" ") { name.removeFirst() }
        while name.hasSuffix(" ") { name.removeLast() }
        return shorten(name, maxBytes: maxBytes)
    }

    //A fingerprint is added so two long names cannot become the same file
    static func shorten(_ name: String, maxBytes: Int) -> String
    {
        guard name.utf8.count > maxBytes else { return name }
        var ending = ""
        var stem = name
        if let split = HuggingFace.splitPart(of: name)
        {
            //Every part of a split model keeps the same stem and its own number
            stem = split.base
            ending = String(name.dropFirst(split.base.count))
        }
        else if let dot = name.lastIndex(of: "."), name.distance(from: dot, to: name.endIndex) <= 12
        {
            stem = String(name[..<dot])
            ending = String(name[dot...])
        }
        let mark = "-" + fingerprint(stem)
        let room = max(8, maxBytes - ending.utf8.count - mark.utf8.count)
        var kept = ""
        for character in stem
        {
            if kept.utf8.count + String(character).utf8.count > room { break }
            kept.append(character)
        }
        return kept + mark + ending
    }

    static func fingerprint(_ text: String) -> String
    {
        var hash: UInt32 = 2166136261
        for byte in text.utf8
        {
            hash ^= UInt32(byte)
            hash = hash &* 16777619
        }
        return String(format: "%08x", hash)
    }

    static func safeFolders(_ path: String) -> [String]
    {
        var pieces: [String] = []
        for piece in path.split(whereSeparator: { $0 == "/" || $0 == "\\" })
        {
            let name = safeName(String(piece), maxBytes: MAX_FOLDER_BYTES)
            if !name.isEmpty { pieces.append(name) }
        }
        if pieces.count > MAX_FOLDERS
        {
            let extra = pieces[(MAX_FOLDERS - 1)...].joined(separator: "_")
            pieces = Array(pieces[..<(MAX_FOLDERS - 1)]) + [shorten(extra, maxBytes: MAX_FOLDER_BYTES)]
        }
        return pieces
    }

    static func safeFileName(_ raw: String) -> String
    {
        let last = raw.split(whereSeparator: { $0 == "/" || $0 == "\\" }).last.map(String.init) ?? ""
        let name = safeName(last)
        return name.isEmpty ? "unnamed" : name
    }

    //Foundation strips "/private" from some paths and not others, so this does it by hand
    static func pieces(of url: URL) -> [String]
    {
        var pieces: [String] = []
        for piece in url.path.split(separator: "/")
        {
            if piece == "." { continue }
            if piece == ".." { _ = pieces.popLast() }
            else { pieces.append(String(piece)) }
        }
        return pieces
    }

    private static func tidied(_ url: URL) -> URL
    {
        URL(fileURLWithPath: "/" + pieces(of: url).joined(separator: "/"))
    }

    static func isInside(_ url: URL, folder: URL) -> Bool
    {
        let inner = pieces(of: url)
        let outer = pieces(of: folder)
        return inner.count > outer.count && Array(inner[..<outer.count]) == outer
    }

    //Security: links are followed, so one inside the folder cannot lead a write or delete out of it
    static func isReallyInside(_ url: URL, folder: URL) -> Bool
    {
        let root = folder.realLocation
        var existing = tidied(url)
        var missing: [String] = []
        while existing.path != "/", (try? FileManager.default.attributesOfItem(atPath: existing.path)) == nil
        {
            missing.insert(existing.lastPathComponent, at: 0)
            existing = existing.deletingLastPathComponent()
        }
        //The item may be a link to another disk, so only its folder is resolved
        var resolved: URL
        if missing.isEmpty
        {
            resolved = existing.deletingLastPathComponent().realLocation.appendingPathComponent(existing.lastPathComponent)
        }
        else
        {
            resolved = existing.realLocation
            for piece in missing { resolved.appendPathComponent(piece) }
        }
        return isInside(resolved, folder: root)
    }

    static func removeEmptyFolders(from start: URL, upTo root: URL)
    {
        let top = root.realLocation
        var folder = start.realLocation
        while isInside(folder, folder: top)
        {
            let left = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? [".unreadable"]
            if !left.filter({ $0 != ".DS_Store" }).isEmpty { break }
            try? FileManager.default.removeItem(at: folder)
            folder = folder.deletingLastPathComponent()
        }
    }

    static func fileSize(_ url: URL) -> UInt64?
    {
        var status = stat()
        guard stat(url.path, &status) == 0, (status.st_mode & S_IFMT) == S_IFREG else { return nil }
        return UInt64(max(0, status.st_size))
    }
}
