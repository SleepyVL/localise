import Foundation

//A layering in engine.json can name another engine to run it

struct EngineCompanion: Equatable
{
    var engine: Engine
    var capabilities: EngineCapabilities
    var budget: MemoryBudget //The memory as this engine sees it

    func drafts(_ info: GGUFInfo, wanted: Bool) -> Bool
    {
        guard wanted, let type = engine.draft(for: info)?.type else { return false }
        return capabilities == .unknown || capabilities.supportsDraft(type)
    }
}

struct WithheldLayout: Equatable
{
    var id: String
    var reason: String //Finishes the sentence "Automatic is used, because ..."

    var note: String { "Automatic is used, because \(reason)." }
}

struct EnginePool: Equatable
{
    var engines: [Engine] = []
    var help: [String: EngineCapabilities] = [:] //By engine id. Missing means not asked yet, so it is trusted until then
    var arch = EngineCatalogue.currentArch

    enum Found: Equatable
    {
        case ready(EngineCompanion)
        case unusable(String)
    }

    func companion(_ id: String, for name: String, options: [String], ramBytes: UInt64, cards: [GraphicsCard]) -> Found
    {
        let needs = "\(name) needs the engine \"\(id)\", "
        guard let engine = engines.first(where: { $0.id == id }) else { return .unusable(needs + "which is not installed") }
        if engine.manifest.arch != arch { return .unusable(needs + "which is for another kind of Mac") }
        if EngineCatalogue.usable([engine], arch: arch).isEmpty { return .unusable(needs + "whose program is missing or cannot be run") }
        let known = help[id]
        if let known
        {
            if known.failure != nil { return .unusable(needs + "which does not run on this Mac") }
            //An experimental engine that lists no options is not given a guess
            if known.flags.isEmpty { return .unusable(needs + "which does not list its options") }
            if let lacking = options.first(where: { !known.supports($0) }) { return .unusable(needs + "which does not have the option \(lacking)") }
        }
        let capabilities = known ?? .unknown
        var budget = engine.budget(ramBytes: ramBytes, cards: cards, capabilities: capabilities)
        for key in budget.tuning.keys
        {
            budget.tuning[key]?.layouts = []
            budget.tuning[key]?.withheld = []
            budget.tuning[key]?.defaultLayout = ""
        }
        budget.expertTuning = nil
        return .ready(EngineCompanion(engine: engine, capabilities: capabilities, budget: budget))
    }

    func companions(of main: Engine) -> [Engine]
    {
        let named = main.companionIDs
        return EngineCatalogue.usable(engines, arch: arch).filter { named.contains($0.id) }
    }
}

extension Engine
{
    var companionIDs: Set<String>
    {
        var ids: Set<String> = []
        for entry in (manifest.architectures?.value ?? [:]).values.map(\.value) + [manifest.expertModels?.value]
        {
            for layout in entry?.layouts?.value ?? []
            {
                if let id = layout.value?.engine?.value, !id.isEmpty, id != self.id { ids.insert(id) }
            }
        }
        return ids
    }

    var label: String
    {
        if let name = manifest.name?.value, !name.isEmpty { return name }
        return usesGraphicsCard ? manifest.backend.capitalized : "Processor"
    }
}

extension LoadEstimate
{
    var companion: EngineCompanion? { layering?.companion }

    func budget(main: MemoryBudget) -> MemoryBudget { companion?.budget ?? main }
}

extension EngineFailure
{
    //A port already in use is not the layering's fault
    static func blamesLayering(_ error: Error) -> Bool
    {
        switch error as? EngineError
        {
        case .portInUse, .wrongServer, .noEngine: return false
        default: return true
        }
    }

    static func describe(_ reason: String, layering: LayoutTuning?) -> String
    {
        guard let layering, layering.experimental else { return reason }
        if layering.untested { return "\(layering.name), which is untested with this kind of model, failed. " + reason }
        return "\(layering.name), which is experimental, failed. " + reason
    }

    //Not offered when Automatic itself picked it, as it would only do it again
    static func offersAutomatic(layering: LayoutTuning?, chosen: String?) -> Bool
    {
        guard let layering, layering.experimental else { return false }
        return layering.id == chosen
    }
}
