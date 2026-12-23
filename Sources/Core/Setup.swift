import Foundation

//Works out what a new user has to do before they can chat

enum SetupStep: Equatable
{
    case needsEngine(String)
    case needsModel
    case ready

    static func processorName(_ arch: String) -> String
    {
        arch == "arm64" ? "Apple silicon" : "Intel"
    }

    static func next(engines: [Engine], arch: String, hasEngine: Bool, modelCount: Int, downloading: Bool,
                     isProgram: (URL) -> Bool = { FileManager.default.isExecutableFile(atPath: $0.path) }) -> SetupStep
    {
        if !hasEngine
        {
            return .needsEngine(engineProblem(engines: engines, arch: arch, isProgram: isProgram))
        }
        if modelCount == 0 && !downloading { return .needsModel }
        return .ready
    }

    static func engineProblem(engines: [Engine], arch: String, isProgram: (URL) -> Bool) -> String
    {
        if engines.isEmpty
        {
            return "An engine is a folder holding llama.cpp's llama-server built for this Mac. None was found."
        }
        let mine = engines.filter { $0.manifest.arch == arch }
        guard let broken = mine.first(where: { !isProgram($0.serverURL) }) ?? mine.first else
        {
            let found = engines.map { "\($0.id) (\(processorName($0.manifest.arch)))" }.joined(separator: ", ")
            return "This Mac has an \(processorName(arch)) processor, and the only engine found is for another kind: \(found)."
        }
        return "The engine \(broken.id) expects llama-server at \(broken.serverURL.path), and it is not there."
    }
}
