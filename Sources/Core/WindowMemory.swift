import Foundation
import CoreGraphics

//Where the window was and how big when the app last quit

struct WindowMemory: Codable, Equatable
{
    var x: Double?
    var y: Double?
    var width: Double?
    var height: Double?
    var showChatList = true

    static var file: URL { AppInfo.dataFolder.appendingPathComponent("window.json") }

    init() {}

    //A file from an older version with fields missing still loads
    init(from decoder: Decoder) throws
    {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        x = try container.decodeIfPresent(Double.self, forKey: .x)
        y = try container.decodeIfPresent(Double.self, forKey: .y)
        width = try container.decodeIfPresent(Double.self, forKey: .width)
        height = try container.decodeIfPresent(Double.self, forKey: .height)
        showChatList = try container.decodeIfPresent(Bool.self, forKey: .showChatList) ?? true
    }

    var frame: CGRect?
    {
        get
        {
            guard let x, let y, let width, let height, width > 0, height > 0 else { return nil }
            return CGRect(x: x, y: y, width: width, height: height)
        }
        set
        {
            x = newValue.map { Double($0.origin.x) }
            y = newValue.map { Double($0.origin.y) }
            width = newValue.map { Double($0.size.width) }
            height = newValue.map { Double($0.size.height) }
        }
    }

    static func load(from file: URL = WindowMemory.file) -> WindowMemory
    {
        guard let data = try? Data(contentsOf: file), let memory = try? JSONDecoder().decode(WindowMemory.self, from: data) else
        {
            return WindowMemory()
        }
        return memory
    }

    func save(to file: URL = WindowMemory.file)
    {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(self) else { return }
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: file, options: .atomic)
    }

    //nil when the frame is on a screen that is not plugged in
    static func fitted(_ frame: CGRect, screens: [CGRect], minimum: CGSize) -> CGRect?
    {
        let ranked = screens.map { ($0, $0.intersection(frame)) }.filter { !$0.1.isNull && $0.1.width > 0 && $0.1.height > 0 }
        guard let screen = ranked.max(by: { $0.1.width * $0.1.height < $1.1.width * $1.1.height })?.0 else { return nil }

        var result = frame
        result.size.width = min(max(frame.width, minimum.width), screen.width)
        result.size.height = min(max(frame.height, minimum.height), screen.height)
        result.origin.x = min(max(frame.minX, screen.minX), screen.maxX - result.width)
        result.origin.y = min(max(frame.minY, screen.minY), screen.maxY - result.height)
        return result
    }
}
