import Foundation

enum DocumentDecoder
{
    static func decode(_ data: Data) -> (text: String, note: String?)?
    {
        let marks: [([UInt8], String.Encoding)] = [([0xFF, 0xFE, 0, 0], .utf32LittleEndian), ([0, 0, 0xFE, 0xFF], .utf32BigEndian),
                                                   ([0xEF, 0xBB, 0xBF], .utf8), ([0xFF, 0xFE], .utf16LittleEndian), ([0xFE, 0xFF], .utf16BigEndian)]
        for (mark, encoding) in marks where data.starts(with: mark)
        {
            let rest = data.dropFirst(mark.count)
            if encoding == .utf8 { return plain(rest) }
            //Half a character may be left when the file was cut short
            let unit = encoding == .utf32LittleEndian || encoding == .utf32BigEndian ? 4 : 2
            guard let text = String(data: rest.prefix(rest.count / unit * unit), encoding: encoding) else { return nil }
            return accept(text, nil)
        }
        if data.contains(0) { return wide(data) }
        return plain(data)
    }

    //Finds UTF-16 with no byte order mark, where every other byte of English is zero
    private static func wide(_ data: Data) -> (text: String, note: String?)?
    {
        let start = data.prefix(8192)
        var zeros = [0, 0]
        for (index, byte) in start.enumerated() where byte == 0 { zeros[index % 2] += 1 }
        let half = max(start.count / 2, 1)
        for (full, bare, encoding) in [(1, 0, String.Encoding.utf16LittleEndian), (0, 1, .utf16BigEndian)] where zeros[full] * 10 > half * 4 && zeros[bare] * 50 < half
        {
            guard data.count % 2 == 0, let text = String(data: data, encoding: encoding) else { continue }
            return accept(text, nil)
        }
        return nil
    }

    private static func plain(_ data: Data) -> (text: String, note: String?)?
    {
        if data.contains(0) { return nil }
        if let text = String(data: data, encoding: .utf8) { return accept(text, nil) }

        //Nearly all of it is UTF-8 with a few damaged bytes
        let mended = String(decoding: data, as: UTF8.self)
        var (broken, foreign) = (0, 0)
        for scalar in mended.unicodeScalars
        {
            if scalar.value == 0xFFFD { broken += 1 } else if scalar.value > 127 { foreign += 1 }
        }
        if broken * 10 <= foreign || (broken == 1 && foreign > 0 && mended.unicodeScalars.last?.value == 0xFFFD)
        {
            return accept(mended, "\(broken == 1 ? "One character" : "\(broken) characters") in it could not be read.")
        }

        let known: [String.Encoding] = [.windowsCP1252, .macOSRoman, .isoLatin1, .shiftJIS, .japaneseEUC, .windowsCP1251, .windowsCP1250, .windowsCP1253, .windowsCP1254]
            + [CFStringEncodings.GB_18030_2000, .big5, .EUC_KR, .KOI8_R].map { String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding($0.rawValue))) }
        var guess: NSString?
        let options: [StringEncodingDetectionOptionsKey: Any] = [.suggestedEncodingsKey: known.map { NSNumber(value: $0.rawValue) }, .useOnlySuggestedEncodingsKey: true, .allowLossyKey: false]
        let found = NSString.stringEncoding(for: data, encodingOptions: options, convertedString: &guess, usedLossyConversion: nil)
        let latin = (text: String(data: data, encoding: .windowsCP1252) ?? String(data: data, encoding: .isoLatin1), name: "Western European")
        let (text, name) = found != 0 && guess != nil ? (guess as String?, String.localizedName(of: String.Encoding(rawValue: found))) : latin
        return text.flatMap { accept($0, "It does not say how its letters are written, so it was read as \(name). Look at the text if accents matter.") }
    }

    private static func accept(_ text: String, _ note: String?) -> (text: String, note: String?)?
    {
        var (all, odd) = (0, 0)
        for scalar in text.unicodeScalars.prefix(200_000)
        {
            all += 1
            if scalar.value < 32 && ![9, 10, 12, 13, 27].contains(scalar.value) || (0x7F...0x9F).contains(scalar.value) { odd += 1 }
        }
        if odd * 50 > all { return nil }
        let unix = text.utf8.contains(13) ? text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n") : text
        return (unix, note)
    }
}

//Reads the parts of a Word file the system's reader leaves out
struct WordParts
{
    private var entries: [String: (offset: Int, packed: Int, method: Int)] = [:]
    private let data: Data

    var names: [String] { Array(entries.keys) }

    init?(_ data: Data)
    {
        self.data = Data(data) //Makes the indexes start at 0
        func number(_ place: Int, _ size: Int) -> Int?
        {
            guard place >= 0, place + size <= self.data.count else { return nil }
            return (0..<size).reduce(0) { $0 | Int(self.data[place + $1]) << (8 * $1) }
        }
        let tail = max(self.data.count - 66_000, 0)
        guard let end = self.data.range(of: Data([0x50, 0x4B, 5, 6]), options: .backwards, in: tail..<self.data.count)?.lowerBound,
              let count = number(end + 10, 2), var place = number(end + 16, 4) else { return nil }
        for _ in 0..<count
        {
            guard number(place, 4) == 0x02014B50, let method = number(place + 10, 2), let packed = number(place + 20, 4), let nameLength = number(place + 28, 2),
                  let extra = number(place + 30, 2), let comment = number(place + 32, 2), let offset = number(place + 42, 4), place + 46 + nameLength <= self.data.count,
                  let localName = number(offset + 26, 2), let localExtra = number(offset + 28, 2) else { return nil }
            let name = String(decoding: self.data[(place + 46)..<(place + 46 + nameLength)], as: UTF8.self)
            entries[name] = (offset + 30 + localName + localExtra, packed, method)
            place += 46 + nameLength + extra + comment
        }
    }

    func paragraphs(_ name: String) -> [String]? { read(name)?.paragraphs }

    //Word stores each text box twice, so remove the second copy only
    func boxesOnce(_ text: String) -> String
    {
        guard let reader = read("word/document.xml"), !reader.boxes.isEmpty else { return text }
        var lines = text.components(separatedBy: "\n")
        func places(_ box: [String], in all: [String]) -> [Int]
        {
            guard all.count >= box.count else { return [] }
            return (0...(all.count - box.count)).filter { all[$0] == box[0] && Array(all[$0..<($0 + box.count)]) == box }
        }
        for range in reader.boxes
        {
            let box = Array(reader.paragraphs[range])
            guard box.contains(where: { !$0.isEmpty }) else { continue }
            let written = places(box, in: reader.paragraphs), found = places(box, in: lines)
            guard found.count > written.count, let turn = written.firstIndex(of: range.lowerBound) else { continue }
            let copy = found[turn] + box.count
            if found.contains(copy) { lines.removeSubrange(copy..<(copy + box.count)) }
        }
        return lines.joined(separator: "\n")
    }

    private func read(_ name: String) -> Reader?
    {
        guard let entry = entries[name], entry.offset + entry.packed <= data.count, entry.packed < 1 << 28 else { return nil }
        let raw = data.subdata(in: entry.offset..<(entry.offset + entry.packed))
        guard let xml = entry.method == 0 ? raw : entry.method == 8 ? try? (raw as NSData).decompressed(using: .zlib) as Data : nil else { return nil }
        let reader = Reader()
        let parser = XMLParser(data: xml)
        parser.delegate = reader
        return parser.parse() ? reader : nil
    }

    private final class Reader: NSObject, XMLParserDelegate
    {
        var paragraphs: [String] = []
        var boxes: [Range<Int>] = []
        private var starts: [Int] = []
        private var open: [String] = []
        private var writing = false
        private var skipping = 0

        func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?, attributes: [String: String])
        {
            if skipping > 0 || name == "mc:Fallback" { skipping += 1; return }
            switch name
            {
            case "w:p": open.append("")
            case "w:txbxContent": starts.append(paragraphs.count)
            case "w:t", "m:t": writing = true
            case "w:tab", "w:br", "w:cr": if !open.isEmpty { open[open.count - 1] += " " }
            default: break
            }
        }

        func parser(_ parser: XMLParser, foundCharacters text: String)
        {
            if writing, !open.isEmpty { open[open.count - 1] += text }
        }

        func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?)
        {
            if skipping > 0 { skipping -= 1; return }
            if name == "w:t" || name == "m:t" { writing = false }
            if name == "w:txbxContent", let start = starts.popLast() { boxes.append(start..<paragraphs.count) }
            if name == "w:p", let text = open.popLast() { paragraphs.append(text.trimmingCharacters(in: .whitespacesAndNewlines)) }
        }
    }
}
