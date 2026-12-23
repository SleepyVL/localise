import Darwin
import Foundation

//Only reaches the folders the user has chosen, and links are followed before any path is checked
//Only runs the exact plan the user saw, and replaced files go to the Trash

struct FileSettings: Codable, Equatable
{
    var on = false
    var folders: [String] = [] //True paths, links followed
    var saveWithoutAsking = false

    init(on: Bool = false, folders: [String] = [], saveWithoutAsking: Bool = false)
    {
        self.on = on
        self.folders = folders
        self.saveWithoutAsking = saveWithoutAsking
    }

    init(from decoder: Decoder) throws
    {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        on = try container.decodeIfPresent(Bool.self, forKey: .on) ?? false
        folders = try container.decodeIfPresent([String].self, forKey: .folders) ?? []
        saveWithoutAsking = try container.decodeIfPresent(Bool.self, forKey: .saveWithoutAsking) ?? false
    }

    @discardableResult
    mutating func add(_ folder: URL) -> Bool
    {
        let path = FilePlace.real(folder.path) ?? folder.path
        if folders.contains(where: { FilePlace.isInside(path, $0) }) { return false }
        folders.removeAll { FilePlace.isInside($0, path) }
        folders.append(path)
        return true
    }
}

struct FileProblem: Error, Equatable
{
    var text: String
}

struct FilePlace: Equatable
{
    var path: String
    var folder: String
    var careful: Bool //Hidden or Library places can hold keys, so always ask

    static func real(_ path: String) -> String?
    {
        guard let resolved = realpath(path, nil) else { return nil }
        defer { free(resolved) }
        let plain = String(cString: resolved)
        let spelt = try? URL(fileURLWithPath: plain).resourceValues(forKeys: [.canonicalPathKey]).canonicalPath
        return spelt ?? plain
    }

    static func parts(_ path: String) -> [String]
    {
        path.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
    }

    //Compares whole names, so "/a/bc" is not inside "/a/b"
    static func isInside(_ path: String, _ folder: String) -> Bool
    {
        parts(path).starts(with: parts(folder))
    }

    //These reach any file under a second name, so they would get past the checks
    private static let DOORS = [".vol", ".nofollow", ".resolve", ".file"]

    //Goes by what is on the disk, not by names
    static func leads(_ path: String, into folder: String) -> Bool
    {
        var (wanted, state) = (stat(), stat())
        guard stat(folder, &wanted) == 0 else { return false }
        var here = path
        while true
        {
            if stat(here, &state) == 0, state.st_ino == wanted.st_ino, state.st_dev == wanted.st_dev { return true }
            if here == "/" || here.isEmpty { return false }
            here = (here as NSString).deletingLastPathComponent
        }
    }

    static func find(_ written: String, in folders: [String], home: String = NSHomeDirectory(), forbidden: [String] = [AppInfo.dataFolder.path]) throws -> FilePlace
    {
        let list = folders.joined(separator: ", ")
        let text = written.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { throw FileProblem(text: "Give a \"path\". The folders you may use: \(list)") }
        guard !ArgumentReview.reveal(text).found, !text.contains("\n"), !text.contains("\t") else
        {
            throw FileProblem(text: "The path holds characters that cannot be seen. Write it again with plain ones.")
        }

        var full = text
        if text == "~" || text.hasPrefix("~/") { full = home + String(text.dropFirst()) }
        else if !text.hasPrefix("/")
        {
            let first = parts(text).first { $0 != "." } ?? ""
            if let named = folders.first(where: { (parts($0).last ?? "").caseInsensitiveCompare(first) == .orderedSame })
            {
                full = (named as NSString).deletingLastPathComponent + "/" + text
            }
            else if folders.count == 1 { full = folders[0] + "/" + text }
            else { throw FileProblem(text: "Give the whole path, starting with one of these folders: \(list)") }
        }
        let names = parts(full).filter { $0 != "." }
        guard !names.contains("..") else { throw FileProblem(text: "A path may not hold \"..\". Write the whole path out.") }

        guard !DOORS.contains((names.first ?? "").lowercased()) else { throw FileProblem(text: "Write the ordinary path of the file.") }

        //Follow the links in the part that exists, then add the new names
        var known = names.count
        var base: String?
        while base == nil
        {
            base = real("/" + names.prefix(known).joined(separator: "/"))
            if base == nil { known -= 1 }
            if known < 0 { throw FileProblem(text: "That path cannot be read.") }
        }
        var path = base ?? "/"
        for (index, name) in names.dropFirst(known).enumerated()
        {
            path = path == "/" ? "/" + name : path + "/" + name
            var state = stat()
            //A broken link, or a folder that cannot be opened
            if index == 0, lstat(path, &state) == 0 { throw FileProblem(text: "That path goes through a link that leads nowhere, or a folder that cannot be opened.") }
            if index == 0, errno == EACCES || errno == EPERM { throw FileProblem(text: "macOS does not let Localise look in that folder.") }
        }

        //The chosen folder must still be what it was, and never a forbidden one
        guard let folder = folders.first(where: { real($0) == $0 && isInside(path, $0) }) else
        {
            throw FileProblem(text: "That is outside the folders you may use. They are: \(list)")
        }
        for place in forbidden where isInside(path, real(place) ?? place) || leads(path, into: place)
        {
            throw FileProblem(text: "Localise's own folder cannot be used.")
        }
        //A folder inside a Library can be chosen, a whole Library always asks
        let below = parts(path).dropFirst(parts(folder).count) + parts(folder).suffix(1).filter { $0.lowercased() == "library" }
        let careful = below.contains { $0.hasPrefix(".") || $0.lowercased() == "library" }
        return FilePlace(path: path, folder: folder, careful: careful)
    }
}

struct FileState: Equatable
{
    var inode: UInt64
    var size: Int64
    var seconds: Int
    var nanoseconds: Int
    var isFolder: Bool
    var isFile: Bool
    var permissions: mode_t

    static func of(_ path: String) -> FileState?
    {
        var state = stat()
        guard lstat(path, &state) == 0 else { return nil }
        let kind = state.st_mode & S_IFMT
        return FileState(inode: state.st_ino, size: state.st_size, seconds: state.st_mtimespec.tv_sec, nanoseconds: state.st_mtimespec.tv_nsec,
                         isFolder: kind == S_IFDIR, isFile: kind == S_IFREG, permissions: state.st_mode & 0o777)
    }
}

struct FilePlan: Equatable
{
    enum Action: Equatable
    {
        case list(start: Int)
        case read(start: Int)
        case write(String)
        case edit(old: String, new: String, whole: Data)
        case makeFolder
    }

    var action: Action
    var place: FilePlace
    var before: FileState?
    var newFolders = false

    //Locked or a program, so warn even when saving is not asked about
    var isLocked: Bool { changes && before?.isFile == true && (before?.permissions ?? 0) & 0o200 == 0 }
    var isProgram: Bool { changes && before?.isFile == true && (before?.permissions ?? 0) & 0o111 != 0 }

    var changes: Bool
    {
        switch action
        {
        case .list, .read: return false
        case .write, .edit, .makeFolder: return true
        }
    }

    //Hidden and Library places always ask, even with asking switched off
    func mustAsk(_ settings: FileSettings) -> Bool
    {
        place.careful || isLocked || isProgram || (changes && !settings.saveWithoutAsking)
    }
}

enum FileTools
{
    static let LIST = "list_folder"
    static let READ = "read_file"
    static let WRITE = "write_file"
    static let EDIT = "edit_file"
    static let MAKE = "make_folder"
    static let NAMES = [LIST, READ, WRITE, EDIT, MAKE]
    static let LARGEST_READ: Int64 = 5_000_000 //Bytes

    static func handles(_ name: String, settings: FileSettings) -> Bool
    {
        settings.on && !settings.folders.isEmpty && NAMES.contains(name)
    }

    static func specs(_ settings: FileSettings) -> [ToolSpec]
    {
        guard settings.on, !settings.folders.isEmpty else { return [] }
        func text(_ says: String) -> JSONValue { .object(["type": .string("string"), "description": .string(says)]) }
        let start = JSONValue.object(["type": .string("integer"), "description": .string("Line to start from, when told to read on")])
        let path = text("Full path, inside: " + settings.folders.joined(separator: ", "))
        func spec(_ name: String, _ says: String, _ more: [String: JSONValue] = [:], needs: [String] = []) -> ToolSpec
        {
            ToolSpec(name: name, description: says, parameters: .object([
                "type": .string("object"), "properties": .object(more.merging(["path": path]) { _, own in own }),
                "required": .array((["path"] + needs).map { .string($0) })]))
        }
        return [
            spec(LIST, "List the files in a folder on the user's Mac.", ["start_line": start]),
            spec(READ, "Read a text file on the user's Mac.", ["start_line": start]),
            spec(WRITE, "Save a text file on the user's Mac. Makes any missing folders. Use it when asked to create or save a file.",
                 ["content": text("The whole text of the file")], needs: ["content"]),
            spec(EDIT, "Change part of a text file: old_text, which must be in it exactly once, becomes new_text.",
                 ["old_text": text("Text to replace, exactly as it is in the file"), "new_text": text("Text to put there")], needs: ["old_text", "new_text"]),
            spec(MAKE, "Make a folder on the user's Mac.")
        ]
    }

    static func tokenEstimate(_ settings: FileSettings) -> Int
    {
        TokenEstimate.definitions(specs(settings))
    }

    static func plan(_ name: String, arguments: JSONValue, settings: FileSettings, home: String = NSHomeDirectory(), forbidden: [String] = [AppInfo.dataFolder.path]) throws -> FilePlan
    {
        guard handles(name, settings: settings) else { throw FileProblem(text: "The file tool is switched off.") }
        let written = arguments["path"]?.stringValue ?? arguments["file_path"]?.stringValue ?? arguments["file"]?.stringValue ?? ""
        let place = try FilePlace.find(written, in: settings.folders, home: home, forbidden: forbidden)
        let before = FileState.of(place.path)
        let start = max(1, arguments["start_line"]?.intValue ?? 1)
        switch name
        {
        case LIST:
            guard let before else { throw FileProblem(text: "There is no folder at \(place.path).") }
            guard before.isFolder else { throw FileProblem(text: "\(place.path) is a file. Use \(READ) to read it.") }
            return FilePlan(action: .list(start: start), place: place, before: before)
        case READ:
            _ = try content(place, before)
            return FilePlan(action: .read(start: start), place: place, before: before)
        case WRITE:
            guard let text = arguments["content"]?.stringValue else
            {
                throw FileProblem(text: "Nothing was saved. Give the whole text of the file as \"content\", as one string.")
            }
            if written.trimmingCharacters(in: .whitespaces).hasSuffix("/") { throw FileProblem(text: "Give the file's name as well as its folder.") }
            if let before, !before.isFile { throw FileProblem(text: before.isFolder ? "\(place.path) is a folder. Give the file's name as well." : "\(place.path) is not a file that can be replaced.") }
            let folder = FileState.of((place.path as NSString).deletingLastPathComponent)
            return FilePlan(action: .write(text), place: place, before: before, newFolders: folder == nil)
        case EDIT:
            let now = try content(place, before)
            guard let old = arguments["old_text"]?.stringValue, let new = arguments["new_text"]?.stringValue, !old.isEmpty else
            {
                throw FileProblem(text: "Give \"old_text\", which may not be empty, and \"new_text\".")
            }
            //Compared as bytes, so joined-up characters cannot hide or fake a match
            var (find, put) = (Data(old.utf8), Data(new.utf8))
            if now.range(of: find) == nil, now.range(of: Data("\r\n".utf8)) != nil
            {
                //Keeps Windows line ends if the file has them
                func windows(_ text: String) -> Data { Data(text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\n", with: "\r\n").utf8) }
                (find, put) = (windows(old), windows(new))
            }
            guard let found = now.range(of: find) else { throw FileProblem(text: "old_text is not in the file. Read the file and copy the text exactly, spaces and all.") }
            guard now.range(of: find, in: (found.lowerBound + 1)..<now.endIndex) == nil else
            {
                throw FileProblem(text: "old_text is in the file more than once. Give more of the text around it.")
            }
            var whole = now
            whole.replaceSubrange(found, with: put)
            return FilePlan(action: .edit(old: old, new: new, whole: whole), place: place, before: before)
        default:
            if let before { throw FileProblem(text: before.isFolder ? "\(place.path) is there already." : "A file with that name is there already.") }
            return FilePlan(action: .makeFolder, place: place, before: nil)
        }
    }

    //Checks nothing has changed since the plan was made
    static func run(_ plan: FilePlan, settings: FileSettings, limitTokens: Int, home: String = NSHomeDirectory(), forbidden: [String] = [AppInfo.dataFolder.path],
                    trash: (String) throws -> String? = trash) -> ToolOutcome
    {
        do
        {
            let place = try FilePlace.find(plan.place.path, in: settings.folders, home: home, forbidden: forbidden)
            let now = FileState.of(place.path)
            guard settings.on, place == plan.place, plan.changes ? now == plan.before : now?.isFolder == plan.before?.isFolder else
            {
                throw FileProblem(text: "Nothing was done: the file changed in the meantime. Look at it again first.")
            }
            let path = place.path
            switch plan.action
            {
            case .list(let start):
                return ToolOutcome(text: SkillPrompt.part(try listing(path), from: start, limitTokens: limitTokens).text)
            case .read(let start):
                let part = SkillPrompt.part(String(decoding: try content(place, now), as: UTF8.self).replacingOccurrences(of: "\u{FEFF}", with: ""), from: start, limitTokens: limitTokens)
                return ToolOutcome(text: part.text, isError: part.pastEnd)
            case .write(let text):
                try makeFolders((path as NSString).deletingLastPathComponent)
                try save(Data(text.utf8), to: path, replacing: now, trash: trash)
                return ToolOutcome(text: "Saved \(path), \(lines(text))." + (now == nil ? "" : " The version that was there is in the Trash."))
            case .edit(_, _, let whole):
                try save(whole, to: path, replacing: now, trash: trash)
                return ToolOutcome(text: "Changed \(path). It is now \(lines(String(decoding: whole, as: UTF8.self))). The version before is in the Trash.")
            case .makeFolder:
                try makeFolders(path)
                return ToolOutcome(text: "Made the folder \(path).")
            }
        }
        catch let problem as FileProblem { return ToolOutcome(text: problem.text, isError: true) }
        catch { return ToolOutcome(text: "That did not work: \(error.localizedDescription)", isError: true) }
    }

    static func lines(_ text: String) -> String
    {
        let count = text.isEmpty ? 0 : text.components(separatedBy: "\n").count - (text.hasSuffix("\n") ? 1 : 0)
        return "\(count.formatted()) line\(count == 1 ? "" : "s")"
    }

    private static func makeFolders(_ path: String) throws
    {
        do { try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true) }
        catch { throw FileProblem(text: "The folder \(path) could not be made: \(error.localizedDescription)") }
    }

    //Never open a pipe or a device, reading one could wait for ever
    private static func content(_ place: FilePlace, _ state: FileState?) throws -> Data
    {
        guard let state else { throw FileProblem(text: "There is no file at \(place.path).") }
        guard !state.isFolder else { throw FileProblem(text: "\(place.path) is a folder. Use \(LIST) to see what is in it.") }
        guard state.isFile else { throw FileProblem(text: "\(place.path) is not a file that can be read.") }
        guard state.size <= LARGEST_READ else { throw FileProblem(text: "That file is \(ByteText.string(state.size)), which is too long to read here.") }
        let data: Data
        do { data = try Data(contentsOf: URL(fileURLWithPath: place.path)) }
        catch { throw FileProblem(text: "The file could not be read: \(error.localizedDescription)") }
        guard !data.contains(0), String(data: data, encoding: .utf8) != nil else
        {
            throw FileProblem(text: "That is not a plain text file, so it cannot be read here. The user can add a PDF or Word file to the chat with the plus button.")
        }
        return data
    }

    private static func listing(_ path: String) throws -> String
    {
        let names: [String]
        do { names = try FileManager.default.contentsOfDirectory(atPath: path) }
        catch { throw FileProblem(text: "The folder could not be read: \(error.localizedDescription)") }
        let shown = names.filter { !$0.hasPrefix(".") }.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
        var folders: [String] = []
        var files: [String] = []
        for name in shown
        {
            guard let state = FileState.of(path + "/" + name) else { continue }
            let safe = ArgumentReview.reveal(name).text.replacingOccurrences(of: "\n", with: " ")
            if state.isFolder { folders.append(safe + "/") }
            else if state.isFile { files.append("\(safe) (\(ByteText.string(state.size)))") }
            else { files.append(safe + " (link)") }
        }
        var rows = [path + ":"] + folders + files
        if shown.isEmpty { rows.append("(empty)") }
        if names.count > shown.count { rows.append("(\(names.count - shown.count) hidden)") }
        return rows.joined(separator: "\n")
    }

    //Written beside the file then swapped in, so it is never left half written
    //The folder is held open so it cannot be swapped for a link
    private static func save(_ data: Data, to path: String, replacing before: FileState?, trash: (String) throws -> String?) throws
    {
        func why() -> String { String(cString: strerror(errno)) }
        let (name, draft) = ((path as NSString).lastPathComponent, ".localise-" + UUID().uuidString)
        let folder = open((path as NSString).deletingLastPathComponent, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard folder >= 0 else { throw FileProblem(text: "Nothing was saved: \(why()).") }
        defer { close(folder) }
        let handle = openat(folder, draft, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o644)
        guard handle >= 0 else { throw FileProblem(text: "Nothing was saved: \(why()).") }
        var placed = false
        defer { if !placed { unlinkat(folder, draft, 0) } }
        do
        {
            let file = FileHandle(fileDescriptor: handle, closeOnDealloc: true)
            try file.write(contentsOf: data)
            if let before
            {
                //Keeps Finder tags and the quarantine mark macOS puts on downloads
                let old = openat(folder, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
                guard old >= 0 else { throw FileProblem(text: "Nothing was saved: \(why()).") }
                defer { close(old) }
                if fcopyfile(old, handle, nil, copyfile_flags_t(COPYFILE_XATTR)) != 0, errno != ENOTSUP { throw FileProblem(text: "Nothing was saved: \(why()).") }
                fchmod(handle, before.permissions)
            }
            try file.close()
        }
        catch let problem as FileProblem { throw problem }
        catch { throw FileProblem(text: "Nothing was saved: \(error.localizedDescription)") }

        guard FileState.of(path) == before else { throw FileProblem(text: "Nothing was done: the file changed in the meantime. Look at it again first.") }
        var trashed: String?
        if before != nil
        {
            do { trashed = try trash(path) }
            catch { throw FileProblem(text: "Nothing was saved: the version that is there could not be put in the Trash. Save under another name.") }
        }
        var state = stat()
        if renameatx_np(folder, draft, folder, name, UInt32(RENAME_EXCL)) == 0 { placed = true }
        //Some USB stick formats cannot swap in one step, so look first and then move
        else if errno == ENOTSUP || errno == EINVAL, fstatat(folder, name, &state, AT_SYMLINK_NOFOLLOW) != 0, errno == ENOENT
        {
            placed = renameat(folder, draft, folder, name) == 0
        }
        if placed { return }
        let reason = why()
        guard before != nil else { throw FileProblem(text: "Nothing was saved: \(reason).") }
        if let trashed, (try? FileManager.default.moveItem(atPath: trashed, toPath: path)) != nil { throw FileProblem(text: "Nothing was changed: \(reason).") }
        throw FileProblem(text: "Nothing was saved: \(reason). The version that was there is in the Trash.")
    }

    static func trash(_ path: String) throws -> String?
    {
        var place: NSURL?
        try FileManager.default.trashItem(at: URL(fileURLWithPath: path), resultingItemURL: &place)
        return place?.path
    }
}

struct FileReview: Equatable
{
    var title: String
    var path: String
    var note: String
    var pieces: [(name: String, text: String)] = []
    var warnings: [String] = []
    var canAlways: Bool

    static func == (a: FileReview, b: FileReview) -> Bool
    {
        a.title == b.title && a.path == b.path && a.note == b.note && a.warnings == b.warnings && a.canAlways == b.canAlways
            && a.pieces.map(\.name) == b.pieces.map(\.name) && a.pieces.map(\.text) == b.pieces.map(\.text)
    }

    init(_ plan: FilePlan)
    {
        let shown = ArgumentReview.reveal(plan.place.path)
        path = shown.text
        canAlways = !plan.place.careful && !plan.isLocked && !plan.isProgram
        var hidden = shown.found
        func piece(_ name: String, _ text: String)
        {
            let seen = ArgumentReview.reveal(text)
            if seen.found { hidden = true }
            pieces.append((name, seen.text))
        }
        switch plan.action
        {
        case .list, .read, .makeFolder: canAlways = false
        case .write, .edit: break
        }
        switch plan.action
        {
        case .list: (title, note) = ("Look in this folder?", "Only the names of what is in it.")
        case .read: (title, note) = ("Read this file?", "Its text goes into the chat.")
        case .write(let text):
            title = plan.before == nil ? "Save this file?" : "Replace this file?"
            note = plan.before == nil ? (plan.newFolders ? "A new file, in a new folder." : "A new file.") : "The version that is there goes to the Trash."
            piece("\(FileTools.lines(text)), \(text.count.formatted()) character\(text.count == 1 ? "" : "s")", text)
        case .edit(let old, let new, _):
            (title, note) = ("Change this file?", "Only the text below changes. The version before it goes to the Trash.")
            piece("From", old)
            piece("To", new)
        case .makeFolder: (title, note) = ("Make this folder?", "A new, empty folder.")
        }
        if plan.place.careful { warnings.append("This is a hidden or Library place, where settings and keys are kept. It is asked about every time.") }
        if plan.isLocked { warnings.append("This file is locked against changes.") }
        if plan.isProgram { warnings.append("This file is marked as a program, so what is in it may be run.") }
        if hidden { warnings.append("Some of the text cannot be seen on screen. It is shown as <U+...>.") }
    }
}
