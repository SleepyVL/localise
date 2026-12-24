import Foundation

//build.sh reads the name, bundle id and version out of this file
enum AppInfo
{
    static let name = "Localise"
    static let bundleID = "uk.stewart.localise"
    static let version = "0.4.0"
    static let formerName = "Pulsar" //What the app was called up to version 0.1

    static var dataFolder: URL
    {
        //The tests point this at another folder
        if let override = ProcessInfo.processInfo.environment["LOCALISE_HOME"], !override.isEmpty
        {
            return URL(fileURLWithPath: override, isDirectory: true)
        }
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return support.appendingPathComponent(name, isDirectory: true)
    }

    static var formerDataFolder: URL?
    {
        if let override = ProcessInfo.processInfo.environment["LOCALISE_HOME"], !override.isEmpty { return nil }
        return dataFolder.deletingLastPathComponent().appendingPathComponent(formerName, isDirectory: true)
    }

    static var modelsFolder: URL { dataFolder.appendingPathComponent("models", isDirectory: true) }
    static var conversationsFolder: URL { dataFolder.appendingPathComponent("conversations", isDirectory: true) }
    static var skillsFolder: URL { dataFolder.appendingPathComponent("skills", isDirectory: true) }
    static var presetsFolder: URL { dataFolder.appendingPathComponent("presets", isDirectory: true) }
    static var pagesFolder: URL { dataFolder.appendingPathComponent("pages", isDirectory: true) }
    static var enginesFolder: URL { dataFolder.appendingPathComponent("Engines", isDirectory: true) }
    static var mcpFile: URL { dataFolder.appendingPathComponent("mcp.json") }
    static var settingsFile: URL { dataFolder.appendingPathComponent("settings.json") }
    static var enginePidFile: URL { dataFolder.appendingPathComponent("engine.pid") }

    static func createFolders()
    {
        let folders = [dataFolder, modelsFolder, conversationsFolder, skillsFolder, presetsFolder, enginesFolder]
        for folder in folders
        {
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
    }
}

enum ByteText
{
    static func string(_ bytes: UInt64) -> String
    {
        let value = Double(bytes)
        if value >= 1_000_000_000 { return String(format: "%.1f GB", value / 1_000_000_000) }
        if value >= 1_000_000 { return String(format: "%.0f MB", value / 1_000_000) }
        if value >= 1_000 { return String(format: "%.0f KB", value / 1_000) }
        return "\(bytes) bytes"
    }

    static func string(_ bytes: Int64) -> String
    {
        string(UInt64(max(0, bytes)))
    }
}

extension URL
{
    //Foundation's own version hides the /private prefix, so paths would not compare equal
    var realLocation: URL
    {
        guard let resolved = realpath(path, nil) else { return self }
        defer { free(resolved) }
        return URL(fileURLWithPath: String(cString: resolved), isDirectory: hasDirectoryPath)
    }
}
