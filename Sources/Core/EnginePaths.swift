import Foundation

//Fills in ${ENGINE_DIR} and ${DATA_DIR}, and refuses anything that leads out of the data folder
enum EnginePaths
{
    static let ENGINE_FOLDER = "${ENGINE_DIR}"
    static let DATA_FOLDER = "${DATA_DIR}"

    enum DataPath: Equatable
    {
        case none
        case folder(URL)
        case refused
    }

    //Only checks the text, links are checked when the folder is made
    static func dataPath(in text: String, data: URL = AppInfo.dataFolder) -> DataPath
    {
        guard let range = text.range(of: DATA_FOLDER) else { return .none }
        let before = text[..<range.lowerBound]
        let after = text[range.upperBound...]
        //Only the value itself or "--option=" may come before it, anything else changes where the path leads
        guard before.isEmpty || before.hasSuffix("="), after.isEmpty || after.hasPrefix("/"), !after.contains(DATA_FOLDER) else { return .refused }
        let pieces = after.split(separator: "/").map(String.init)
        if pieces.contains("..") { return .refused }
        return .folder(pieces.reduce(data) { $0.appendingPathComponent($1, isDirectory: true) })
    }

    //A refused value keeps its placeholder, so nothing outside is ever passed on
    static func fill(_ text: String, engine: URL, data: URL = AppInfo.dataFolder) -> String
    {
        let text = text.replacingOccurrences(of: ENGINE_FOLDER, with: engine.path)
        guard case .folder = dataPath(in: text, data: data) else { return text }
        return text.replacingOccurrences(of: DATA_FOLDER, with: data.path)
    }

    static func isRefused(_ text: String) -> Bool { dataPath(in: text) == .refused }

    //Throws if a path leads out of the data folder, by its text or through a link
    static func prepareFolders(namedIn values: [String], data: URL = AppInfo.dataFolder) throws
    {
        for value in values
        {
            switch dataPath(in: value, data: data)
            {
            case .none: continue
            case .refused: throw EngineError.launchFailed(outside(value))
            case .folder(let folder):
                let whole = ModelPaths.pieces(of: folder) == ModelPaths.pieces(of: data)
                if !whole, !ModelPaths.isReallyInside(folder, folder: data) { throw EngineError.launchFailed(outside(value)) }
                do { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
                catch { throw EngineError.launchFailed("the folder it keeps its files in could not be made (\(folder.path)): \(error.localizedDescription)") }
                if !whole, !ModelPaths.isInside(folder.realLocation, folder: data.realLocation) { throw EngineError.launchFailed(outside(value)) }
            }
        }
    }

    private static func outside(_ value: String) -> String
    {
        "its engine.json names a folder outside the app's data folder (\(value))."
    }
}
