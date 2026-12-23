import Foundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers

//llama-server only reads PNG and JPEG everywhere, so other pictures are converted
//The smaller copy is kept, as the engine only knows a picture again by its exact bytes

struct PreparedPicture: Equatable, Identifiable
{
    var id = UUID()
    var name: String
    var data: Data
    var ending: String
    var width: Int
    var height: Int
    var fullDetail = false
}

enum PictureProblem: Error, LocalizedError, Equatable
{
    case unreadable(String)
    case tooLarge(String)

    var errorDescription: String?
    {
        switch self
        {
        case .unreadable(let name): return "\(name) could not be opened as a picture."
        case .tooLarge(let name): return "\(name) is too large a file to open as a picture."
        }
    }
}

enum PicturePreparer
{
    static let MAX_PIXELS = 2048 * 2048
    static let MAX_FILE_BYTES = 256 * 1024 * 1024
    static let JPEG_QUALITY = 0.9

    static let types: [UTType] = [.png, .jpeg, .webP, .gif, .heic, .heif, .tiff, .bmp]

    static func size(width: Int, height: Int, maxPixels: Int = MAX_PIXELS) -> (width: Int, height: Int)
    {
        guard width > 0, height > 0, width * height > maxPixels else { return (max(width, 1), max(height, 1)) }
        let scale = (Double(maxPixels) / (Double(width) * Double(height))).squareRoot()
        return (max(Int(Double(width) * scale), 1), max(Int(Double(height) * scale), 1))
    }

    static func prepare(contentsOf url: URL) throws -> PreparedPicture
    {
        let name = url.lastPathComponent
        guard let size = ModelPaths.fileSize(url) else { throw PictureProblem.unreadable(name) }
        if size > UInt64(MAX_FILE_BYTES) { throw PictureProblem.tooLarge(name) }
        guard let data = try? Data(contentsOf: url) else { throw PictureProblem.unreadable(name) }
        return try prepare(data, name: name)
    }

    //Slow for a big photo, so keep it off the main thread
    static func prepare(_ data: Data, name: String) throws -> PreparedPicture
    {
        if data.count > MAX_FILE_BYTES { throw PictureProblem.tooLarge(name) }
        guard let made = shrink(data, maxPixels: MAX_PIXELS) else { throw PictureProblem.unreadable(name) }
        return PreparedPicture(name: name, data: made.data, ending: made.ending, width: made.width, height: made.height)
    }

    static func shrink(_ data: Data, maxPixels: Int) -> (data: Data, ending: String, width: Int, height: Int)?
    {
        guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary), CGImageSourceGetCount(source) > 0,
              let facts = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = (facts[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue, let height = (facts[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue,
              width > 0, height > 0, width < 1 << 17, height < 1 << 17 else { return nil }

        //The first frame, turned the way the camera was held
        let wanted = size(width: width, height: height, maxPixels: maxPixels)
        let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
                                        kCGImageSourceThumbnailMaxPixelSize: max(wanted.width, wanted.height), kCGImageSourceShouldCacheImmediately: true]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }

        //Drawn on white, as the engine does not read transparent pixels
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        let page = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        context.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1))
        context.fill(page)
        context.interpolationQuality = .high
        context.draw(image, in: page)
        guard let flat = context.makeImage() else { return nil }

        //Screenshots stay sharp as PNG, and photos are much smaller as JPEG
        let kind = (CGImageSourceGetType(source) as String?).flatMap { UTType($0) }
        let drawn = kind.map { type in [UTType.png, .gif, .bmp, .tiff].contains { type.conforms(to: $0) } } ?? false
        let output = NSMutableData()
        guard let writer = CGImageDestinationCreateWithData(output, (drawn ? UTType.png : .jpeg).identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(writer, flat, drawn ? nil : [kCGImageDestinationLossyCompressionQuality: JPEG_QUALITY] as CFDictionary)
        guard CGImageDestinationFinalize(writer) else { return nil }
        return (output as Data, drawn ? "png" : "jpg", flat.width, flat.height)
    }

    static func thumbnail(_ data: Data, longest: Int) -> CGImage?
    {
        guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary) else { return nil }
        let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: longest,
                                        kCGImageSourceShouldCacheImmediately: true]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }
}

struct ChatPicture: Codable, Equatable, Identifiable
{
    var id = UUID()
    var file: String
    var name: String
    var width: Int
    var height: Int
    var fullDetail: Bool?

    var roughTokens: Int
    {
        let most = fullDetail == true ? PictureTuning.FULL_TOKENS : PictureTuning.NORMAL_TOKENS
        return min(min(max(width, 0), 1 << 16) * min(max(height, 0), 1 << 16) / 1024, most) + 2
    }
}

//Kept as long as the chat, because an older version of a message may still show it
struct PictureStore
{
    var folder: URL

    func folder(of conversation: UUID) -> URL
    {
        folder.appendingPathComponent("\(conversation.uuidString).pictures", isDirectory: true)
    }

    //Security: nil when the name in the chat's file is not a plain picture name
    func url(of picture: ChatPicture, in conversation: UUID) -> URL?
    {
        let ending = (picture.file as NSString).pathExtension.lowercased()
        guard !picture.file.hasPrefix("."), !picture.file.contains("/"), ending == "png" || ending == "jpg" else { return nil }
        return folder(of: conversation).appendingPathComponent(picture.file)
    }

    func save(_ picture: PreparedPicture, in conversation: UUID) throws -> ChatPicture
    {
        try FileManager.default.createDirectory(at: folder(of: conversation), withIntermediateDirectories: true)
        let saved = ChatPicture(id: picture.id, file: "\(picture.id.uuidString).\(picture.ending)", name: picture.name, width: picture.width, height: picture.height,
                                fullDetail: picture.fullDetail ? true : nil)
        try picture.data.write(to: folder(of: conversation).appendingPathComponent(saved.file), options: .atomic)
        return saved
    }

    func data(of picture: ChatPicture, in conversation: UUID) -> Data?
    {
        url(of: picture, in: conversation).flatMap { try? Data(contentsOf: $0) }
    }

    func removeAll(of conversation: UUID)
    {
        try? FileManager.default.removeItem(at: folder(of: conversation))
    }

    //The same bytes every time, so the engine does not read the picture again
    func sent(_ picture: ChatPicture, in conversation: UUID, maxPixels: Int) -> Data?
    {
        guard let whole = url(of: picture, in: conversation) else { return nil }
        if picture.width > 0, picture.height > 0, picture.width < 1 << 17, picture.height < 1 << 17, picture.width * picture.height <= maxPixels { return try? Data(contentsOf: whole) }
        let smaller = whole.deletingPathExtension().appendingPathExtension("\(maxPixels).\(whole.pathExtension)")
        if let made = try? Data(contentsOf: smaller), !made.isEmpty { return made }
        guard let data = try? Data(contentsOf: whole), let made = PicturePreparer.shrink(data, maxPixels: maxPixels) else { return nil }
        try? made.data.write(to: smaller, options: .atomic)
        return made.data
    }

    func address(of picture: ChatPicture, in conversation: UUID, sizes: PictureSizes) -> String?
    {
        guard let data = sent(picture, in: conversation, maxPixels: sizes.limit(full: picture.fullDetail == true)) else { return nil }
        let kind = data.first == 0x89 ? "image/png" : "image/jpeg"
        return "data:\(kind);base64,\(data.base64EncodedString())"
    }
}
