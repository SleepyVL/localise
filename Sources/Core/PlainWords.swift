import Foundation

enum PlainWords
{
    //Files are counted in 1000s
    static func memory(_ bytes: UInt64) -> String
    {
        let value = Double(bytes) / 1_000_000_000
        return value < 9.95 ? ByteText.string(bytes) : String(format: "%.0f GB", value)
    }

    //Memory is sold in 1024s
    static func mac(_ bytes: UInt64) -> String { String(format: "%.0f GB", Double(bytes) / 1_073_741_824) }

    static func using(_ bytes: UInt64, of whole: UInt64, about: Bool = false) -> String { "using " + part(bytes, of: whole, about: about) }

    static func part(_ bytes: UInt64, of whole: UInt64, about: Bool = false) -> String
    {
        let used = memory(bytes)
        return "\(about ? "about " : "")\(used.hasSuffix(" GB") ? String(used.dropLast(3)) : used) of \(mac(whole))"
    }

    //nil is a chat from before this was kept
    static func thought(seconds: Int?) -> String
    {
        guard let seconds else { return "Thought first" }
        return seconds < 1 ? "Thought briefly" : "Thought for \(seconds) second\(seconds == 1 ? "" : "s")"
    }

    static func opening(progress: Double, seconds: Int, expected: Int?) -> String
    {
        if progress > 0 { return "Opening, \(Int(min(progress, 1) * 100))%" }
        guard let expected, seconds <= expected else { return "Opening, \(seconds) s" }
        return "Opening, \(seconds) of about \(expected) s"
    }

    static func about(runs: RunVerdict?, seesPictures: Bool, thinks: Bool, size: String) -> String
    {
        var parts = runs.map { [$0.words] } ?? []
        if seesPictures { parts.append("Reads pictures") }
        if thinks { parts.append("Can think first") }
        parts.append(size)
        return parts.joined(separator: ". ") + "."
    }
}

enum DownloadSummary
{
    static func line(name: String, count: Int, running: Bool, waiting: Bool, failed: Int) -> String
    {
        if count == 1
        {
            if failed > 0 { return "Did not download: \(name)" }
            return (running ? "Downloading " : waiting ? "Waiting: " : "Paused: ") + name
        }
        if running { return "\(count) downloads" }
        return failed == count ? "\(count) downloads failed" : failed > 0 ? "\(count) downloads stopped, \(failed) failed" : "\(count) downloads paused"
    }
}
