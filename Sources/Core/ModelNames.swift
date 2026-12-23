import Foundation

//Only for showing. What is saved and sent stays the file name

enum ModelNames
{
    private static let QUANT = try? NSRegularExpression(pattern: "(?:^|[-._ ])((?:(?:UD|i1)[-_.])?(?:(?:IQ|TQ|Q)[1-8](?:_[01K])?(?:_(?:XXS|XS|S|M|L|XL|NL))?(?:_[48]_[48])?|BF16|FP?16|FP?32|MXFP4(?:_MOE)?))(?=$|[-._ ])", options: .caseInsensitive)

    static func readable(_ fileName: String) -> String
    {
        parts(of: fileName).name
    }

    static func size(of fileName: String) -> String? { parts(of: fileName).quant }

    //Names that would read the same get the quantisation, publisher or file name added
    static func readable(_ files: [String: String], publishers: [String: String] = [:]) -> [String: String]
    {
        let split = files.mapValues { parts(of: $0) }
        var names = split.mapValues { $0.name }
        for clash in clashes(in: names)
        {
            for id in clash { if let quant = split[id]?.quant { names[id] = "\(split[id]?.name ?? "") \(quant)" } }
        }
        for clash in clashes(in: names) where Set(clash.compactMap { publishers[$0]?.lowercased() }).count == clash.count
        {
            for id in clash { names[id] = "\(names[id] ?? ""), \(publishers[id] ?? "")" }
        }
        for clash in clashes(in: names)
        {
            for id in clash { names[id] = files[id].map(base) }
        }
        for clash in clashes(in: names) where !publishers.isEmpty
        {
            for id in clash { names[id] = id }
        }
        return names
    }

    static func readable(_ models: [LocalModel]) -> [String: String]
    {
        readable(Dictionary(models.map { ($0.id, $0.displayName) }) { first, _ in first }, publishers: Dictionary(models.map { ($0.id, $0.publisher) }) { first, _ in first })
    }

    private static func clashes(in names: [String: String]) -> [[String]]
    {
        Dictionary(grouping: names.keys) { names[$0]?.lowercased() ?? "" }.values.filter { $0.count > 1 }
    }

    private static func parts(of fileName: String) -> (name: String, quant: String?)
    {
        let whole = base(fileName)
        var left = whole
        var quant: String?
        if let last = QUANT?.matches(in: whole, range: NSRange(whole.startIndex..., in: whole)).last,
           let all = Range(last.range, in: whole), let label = Range(last.range(at: 1), in: whole)
        {
            quant = String(whole[label])
            left.removeSubrange(all)
        }
        let words = left.split { $0 == "-" || $0 == "_" || $0 == " " }.filter { $0.caseInsensitiveCompare("gguf") != .orderedSame }
        return words.isEmpty ? (whole, nil) : (words.joined(separator: " "), quant)
    }

    private static func base(_ fileName: String) -> String
    {
        if let split = HuggingFace.splitPart(of: fileName) { return split.base }
        return fileName.lowercased().hasSuffix(".gguf") && fileName.count > 5 ? String(fileName.dropLast(5)) : fileName
    }
}

extension LocalModel
{
    var readableName: String { ModelNames.readable(displayName) }
}
