import Foundation

enum Figures
{
    private static let grouped: NumberFormatter =
    {
        let formatter = NumberFormatter()
        formatter.numberStyle = .decimal
        formatter.locale = Locale(identifier: "en_GB")
        return formatter
    }()

    static func count(_ value: Int) -> String
    {
        grouped.string(from: NSNumber(value: value)) ?? "\(value)"
    }

    //"6.8 of 18.0 GB", so the unit is only said once
    static func bytes(_ part: UInt64, of whole: UInt64) -> String
    {
        let gigabyte = 1_000_000_000.0
        if Double(part) >= gigabyte && Double(whole) >= gigabyte
        {
            return String(format: "%.1f of %.1f GB", Double(part) / gigabyte, Double(whole) / gigabyte)
        }
        return "\(ByteText.string(part)) of \(ByteText.string(whole))"
    }

    static func age(since date: Date, now: Date = Date()) -> String
    {
        let seconds = max(0, now.timeIntervalSince(date))
        let minutes = Int(seconds / 60)
        if minutes < 1 { return "now" }
        if minutes < 60 { return "\(minutes)m" }
        let hours = minutes / 60
        if hours < 24 { return "\(hours)h" }
        let days = hours / 24
        if days < 14 { return "\(days)d" }
        if days < 60 { return "\(days / 7)w" }
        return "\(days / 30)mo"
    }

    //Nil when the speed is not known yet
    static func timeLeft(bytesLeft: Int64, bytesPerSecond: Double) -> String?
    {
        guard bytesPerSecond > 0, bytesLeft > 0 else { return nil }
        let seconds = Double(bytesLeft) / bytesPerSecond
        if seconds < 60 { return "under a minute left" }
        let minutes = Int((seconds / 60).rounded())
        if minutes < 60 { return "\(minutes) min left" }
        let hours = minutes / 60
        return "\(hours) h \(minutes % 60) min left"
    }
}
