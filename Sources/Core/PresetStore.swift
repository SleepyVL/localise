import Foundation
import CryptoKit

//One JSON file for each preset, and a file that cannot be read is left alone

final class PresetStore
{
    struct Failure: LocalizedError, Equatable
    {
        var errorDescription: String?
        init(_ words: String) { errorDescription = words }
    }

    struct Listing: Equatable
    {
        var presets: [Preset] = []
        var problems: [String] = []
    }

    let folder: URL

    init(folder: URL = AppInfo.presetsFolder)
    {
        self.folder = folder
    }

    func list() -> Listing
    {
        var listing = Listing()
        guard FileManager.default.fileExists(atPath: folder.path) else { return listing }
        let files: [URL]
        do { files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) }
        catch
        {
            listing.problems = ["The presets folder could not be read: \(error.localizedDescription)"]
            return listing
        }
        //Shortest name first, so "Careful.json" comes before "Careful copy.json"
        let ordered = files.filter { $0.pathExtension.lowercased() == "json" && !$0.lastPathComponent.hasPrefix(".") }
            .sorted { ($0.lastPathComponent.count, $0.lastPathComponent) < ($1.lastPathComponent.count, $1.lastPathComponent) }
        var taken: Set<UUID> = []
        for file in ordered
        {
            do
            {
                var preset = try read(file)
                //A file copied in Finder has the same id, so it gets its own, the same one every time
                if PresetFile.id(in: preset.source) == nil || taken.contains(preset.id) { preset.id = PresetStore.id(for: preset, in: file) }
                taken.insert(preset.id)
                listing.presets.append(preset)
            }
            catch { listing.problems.append("\(PresetWords.short(file.lastPathComponent)) \(error.localizedDescription). It was left as it is.") }
        }
        listing.presets.sort { PresetStore.before($0, $1) }
        return listing
    }

    private static func before(_ left: Preset, _ right: Preset) -> Bool
    {
        let order = left.name.localizedStandardCompare(right.name)
        return order == .orderedSame ? (left.file?.lastPathComponent ?? "") < (right.file?.lastPathComponent ?? "") : order == .orderedAscending
    }

    private func read(_ file: URL) throws -> Preset
    {
        let size = (try? FileManager.default.attributesOfItem(atPath: file.realLocation.path))?[.size] as? Int
        if let size, size > PresetFile.MOST_BYTES { throw PresetFile.Refusal(reason: "is far too big to be a preset") }
        guard let data = try? Data(contentsOf: file) else { throw PresetFile.Refusal(reason: "could not be opened") }
        var preset = try PresetFile.read(data, fallbackName: file.deletingPathExtension().lastPathComponent)
        preset.file = file
        return preset
    }

    private static func id(for preset: Preset, in file: URL) -> UUID
    {
        let sum = Array(SHA256.hash(data: Data(((preset.source["id"]?.stringValue ?? "") + "/" + file.lastPathComponent).utf8)))
        return sum.withUnsafeBytes { UUID(uuid: $0.loadUnaligned(as: uuid_t.self)) }
    }

    static func problem(with name: String, among presets: [Preset], except: UUID? = nil) -> String?
    {
        let name = PresetWords.clean(name)
        if name.isEmpty { return "Give it a name." }
        if name.count > PresetWords.LONGEST_NAME { return "That is \(name.count) characters. \(PresetWords.LONGEST_NAME) is the most." }
        if presets.contains(where: { $0.id != except && same($0.name, name) }) { return "There is already a preset called \(name)." }
        return nil
    }

    private static func same(_ left: String, _ right: String) -> Bool
    {
        left.compare(right, options: .caseInsensitive) == .orderedSame
    }

    static func free(_ name: String, among presets: [Preset]) -> String
    {
        var (candidate, number) = (name, 2)
        while presets.contains(where: { same($0.name, candidate) })
        {
            candidate = "\(name) \(number)"
            number += 1
        }
        return candidate
    }

    //Has to suit any disk it may be copied to
    static func fileName(_ name: String) -> String
    {
        var safe = PresetWords.clean(String(name.map { "/:\\?*\"<>|".contains($0) ? "-" : $0 }))
        safe = String(safe.drop { $0 == "." || $0 == " " }.prefix(PresetWords.LONGEST_NAME))
        while safe.utf8.count > 200 { safe.removeLast() }
        safe = safe.trimmingCharacters(in: .whitespaces)
        return safe.isEmpty ? "Preset" : safe
    }

    @discardableResult
    func create(name: String, values: PresetValues) throws -> Preset
    {
        if let problem = PresetStore.problem(with: name, among: list().presets) { throw Failure(problem) }
        var preset = Preset(id: UUID(), name: PresetWords.clean(name), values: values.tidy)
        try add(&preset)
        return preset
    }

    @discardableResult
    func update(_ preset: Preset, values: PresetValues) throws -> Preset
    {
        var changed = preset
        changed.values = values.tidy
        changed.source = PresetFile.object(for: changed)
        try replace(preset, with: &changed)
        return changed
    }

    @discardableResult
    func rename(_ preset: Preset, to name: String) throws -> Preset
    {
        if let problem = PresetStore.problem(with: name, among: list().presets, except: preset.id) { throw Failure(problem) }
        var changed = preset
        changed.name = PresetWords.clean(name)
        changed.source = PresetFile.renamed(changed)
        try replace(preset, with: &changed)
        if let file = changed.file, PresetStore.fileName(changed.name) != file.deletingPathExtension().lastPathComponent
        {
            let target = freeFile(PresetStore.fileName(changed.name), besides: file)
            if (try? FileManager.default.moveItem(at: file, to: target)) != nil { changed.file = target }
        }
        return changed
    }

    func delete(_ preset: Preset) throws
    {
        guard let file = preset.file, FileManager.default.fileExists(atPath: file.path) else { return }
        do { try FileManager.default.removeItem(at: file) }
        catch { throw Failure("\(preset.name) could not be deleted: \(error.localizedDescription)") }
    }

    private func add(_ preset: inout Preset) throws
    {
        preset.source = PresetFile.object(for: preset)
        let part = folder.appendingPathComponent(".\(UUID().uuidString).part")
        do
        {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try JSONValue.object(preset.source).data(pretty: true).write(to: part)
            let target = freeFile(PresetStore.fileName(preset.name))
            try FileManager.default.moveItem(at: part, to: target) //Fails if the file exists, so nothing is overwritten
            preset.file = target
        }
        catch
        {
            try? FileManager.default.removeItem(at: part)
            throw Failure("\(preset.name) could not be saved: \(error.localizedDescription)")
        }
    }

    //Only writes over the file if it has not changed since it was read
    private func replace(_ old: Preset, with new: inout Preset) throws
    {
        guard let file = old.file, FileManager.default.fileExists(atPath: file.path) else { return try add(&new) }
        let now: Preset
        do { now = try read(file) }
        catch { throw Failure("\(old.name) was not saved, because its file \(error.localizedDescription). The file was left as it is.") }
        if now.source != old.source { throw Failure("\(old.name) was not saved, because its file was changed outside \(AppInfo.name). It has been read again: look at it, then save once more.") }
        do { try JSONValue.object(new.source).data(pretty: true).write(to: file, options: .atomic) }
        catch { throw Failure("\(old.name) could not be saved: \(error.localizedDescription)") }
    }

    private func freeFile(_ name: String, besides own: URL? = nil) -> URL
    {
        var number = 1
        while true
        {
            let file = folder.appendingPathComponent(number == 1 ? "\(name).json" : "\(name) \(number).json")
            //The same name in other capitals is the file being renamed
            if own?.lastPathComponent.lowercased() == file.lastPathComponent.lowercased() || (try? FileManager.default.attributesOfItem(atPath: file.path)) == nil { return file }
            number += 1
        }
    }

    func importFile(_ file: URL) throws -> String
    {
        let have = list().presets
        var preset: Preset
        do { preset = try read(file) }
        catch { throw Failure("\(PresetWords.short(file.lastPathComponent)) was not imported: it \(error.localizedDescription).") }
        if let same = have.first(where: { $0.values == preset.values && PresetStore.same($0.name, preset.name) }) { return "You already have \(PresetWords.short(same.name))." }
        if have.contains(where: { $0.id == preset.id }) { preset.id = UUID() } //Another version of one that is here, so both are kept
        let name = preset.name
        preset.name = PresetStore.free(name, among: have)
        try add(&preset)
        let outcome = preset.name == name ? "Imported \(PresetWords.short(name))." : "Imported as \(PresetWords.short(preset.name)), because you have another \(PresetWords.short(name))."
        return ([outcome] + preset.notes).joined(separator: " ")
    }

    func export(_ preset: Preset, to file: URL) throws
    {
        if file.deletingLastPathComponent().realLocation.path == folder.realLocation.path
        {
            throw Failure("That is the folder \(AppInfo.name) keeps presets in. Choose another place for the copy.")
        }
        do { try JSONValue.object(PresetFile.object(for: preset)).data(pretty: true).write(to: file, options: .atomic) }
        catch { throw Failure("\(PresetWords.short(preset.name)) could not be exported: \(error.localizedDescription)") }
    }
}
