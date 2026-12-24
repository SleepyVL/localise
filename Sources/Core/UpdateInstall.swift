import Foundation
import Security

//The disk image of a release, as GitHub lists it
struct ReleaseFile: Equatable
{
    var url: URL
    var bytes: Int64
    var sha256: String
}

//What a disk image and the app inside have to be signed with, in Apple's requirement language
struct UpdateRules
{
    static let DEVELOPER_ID = "anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.6] exists and certificate leaf[field.1.2.840.113635.100.6.1.13] exists"

    var image: String
    var app: String

    static func team(_ team: String) -> UpdateRules
    {
        let ours = "\(DEVELOPER_ID) and certificate leaf[subject.OU] = \"\(team)\""
        return UpdateRules(image: ours, app: "\(ours) and identifier \"\(AppInfo.bundleID)\" and notarized")
    }

    //Nil unless the running copy has a Developer ID, as only then is there a signer to compare with
    static func ofThisCopy() -> UpdateRules?
    {
        var code: SecCode?, file: SecStaticCode?, rule: SecRequirement?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code, SecRequirementCreateWithString(DEVELOPER_ID as CFString, [], &rule) == errSecSuccess,
              SecCodeCheckValidity(code, [], rule) == errSecSuccess, SecCodeCopyStaticCode(code, [], &file) == errSecSuccess, let file,
              let name = UpdateRules.details(file)?[kSecCodeInfoTeamIdentifier as String] as? String,
              name.count == 10, name.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) }) else { return nil }
        return team(name)
    }

    //Reads every byte, for both kinds of Mac. Nil when anything is unsigned, altered or signed by somebody else
    static func signed(_ file: URL, by rule: String) -> [String: Any]?
    {
        var code: SecStaticCode?, requirement: SecRequirement?
        let flags = kSecCSCheckAllArchitectures | kSecCSCheckNestedCode | kSecCSStrictValidate | kSecCSRestrictSymlinks
        guard SecStaticCodeCreateWithPath(file as CFURL, [], &code) == errSecSuccess, let code,
              SecRequirementCreateWithString(rule as CFString, [], &requirement) == errSecSuccess, let requirement,
              SecStaticCodeCheckValidity(code, SecCSFlags(rawValue: flags), requirement) == errSecSuccess else { return nil }
        return details(code)
    }

    private static func details(_ code: SecStaticCode) -> [String: Any]?
    {
        var found: CFDictionary?
        guard SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &found) == errSecSuccess else { return nil }
        return found as? [String: Any]
    }
}

enum UpdateProblem: Error, LocalizedError, Equatable
{
    case notInstalled
    case noPermission
    case noRoom(String)
    case wrongFile
    case wouldNotOpen
    case notOurs
    case wrongVersion
    case notSwapped(String)
    case notPutBack(String)

    var changedNothing: Bool
    {
        if case .notPutBack = self { return false }
        return true
    }

    var errorDescription: String?
    {
        switch self
        {
        case .notInstalled: return "\(AppInfo.name) is running from the disk image or a temporary place. Drag it onto Applications and open it from there first."
        case .noPermission: return "\(AppInfo.name) may not change the folder it is in."
        case .noRoom(let reason): return reason
        case .wrongFile: return "The download is not the file that was published."
        case .wouldNotOpen: return "The download could not be opened."
        case .notOurs: return "The download is not signed by the maker of this copy, or Apple has not checked it."
        case .wrongVersion: return "The download is not the version it should be."
        case .notSwapped(let reason): return "The new version could not be put in place: \(reason)."
        case .notPutBack(let reason): return "The new version is not right, and the old one could not be put back: \(reason). Download \(AppInfo.name) again and drag it onto Applications."
        }
    }
}

//Puts a downloaded version in place of the app. The copy that is checked is the one beside the app, which is also the one swapped in
struct UpdateInstall
{
    static let BESIDE = ".\(AppInfo.name)-update-" //Start of the folder next to the app
    static var work: URL { AppInfo.dataFolder.appendingPathComponent("update", isDirectory: true) }

    var app: URL
    var file: ReleaseFile
    var version: AppVersion
    var current = AppVersion(AppInfo.version)!
    var rules: UpdateRules
    var work = UpdateInstall.work
    var checked: () -> Void = {} //Lets a test change the copy after its last check

    var image: URL { work.appendingPathComponent("\(AppInfo.name)-\(version.text).dmg") }
    private var note: URL { UpdateInstall.note(work) }
    private static func note(_ work: URL) -> URL { work.appendingPathComponent("beside.txt") }
    private static func mount(_ work: URL) -> URL { work.appendingPathComponent("image", isDirectory: true) }

    func obstacle(free: (URL) -> Int64? = DiskSpace.available) -> UpdateProblem?
    {
        let folder = app.deletingLastPathComponent()
        var disk = statfs()
        guard app.pathExtension == "app", statfs(app.path, &disk) == 0, disk.f_flags & UInt32(MNT_RDONLY) == 0, !app.path.contains("/AppTranslocation/") else { return .notInstalled }
        guard access(folder.path, W_OK) == 0, access(app.path, W_OK) == 0 else { return .noPermission }
        //The new version is taken to be about as big as this one, and has to fit beside it
        return DiskSpace.shortfall(needed: file.bytes + UpdateInstall.size(app), at: folder, free: free).map { .noRoom($0) }
    }

    //Copies the new version to a folder beside the app that only this person may open, and checks it there
    func prepare() throws -> URL
    {
        if let obstacle = obstacle() { throw obstacle }
        guard (try? RunningSHA256.ofFile(image)) == file.sha256 else { throw UpdateProblem.wrongFile }
        guard UpdateRules.signed(image, by: rules.image) != nil else { throw UpdateProblem.notOurs }
        let folder = app.deletingLastPathComponent().appendingPathComponent(UpdateInstall.BESIDE + UUID().uuidString, isDirectory: true)
        //The note comes first, so the folder is found again if the app is killed now
        guard (try? folder.path.write(to: note, atomically: true, encoding: .utf8)) != nil, mkdir(folder.path, 0o700) == 0 else { throw UpdateProblem.noPermission }
        do
        {
            let fresh = folder.appendingPathComponent("\(AppInfo.name).app", isDirectory: true)
            try copyOut(to: fresh)
            try check(fresh)
            return fresh
        }
        catch
        {
            try? FileManager.default.removeItem(at: folder)
            throw error
        }
    }

    private func copyOut(to fresh: URL) throws
    {
        let mount = UpdateInstall.mount(work)
        try? FileManager.default.createDirectory(at: mount, withIntermediateDirectories: true)
        guard UpdateInstall.hdiutil(["attach", image.path, "-readonly", "-nobrowse", "-noautoopen", "-mountpoint", mount.path]) else { throw UpdateProblem.wouldNotOpen }
        defer { _ = UpdateInstall.hdiutil(["detach", mount.path, "-force"]) }
        let inside = mount.appendingPathComponent("\(AppInfo.name).app", isDirectory: true)
        var status = stat()
        guard lstat(inside.path, &status) == 0, status.st_mode & S_IFMT == S_IFDIR else { throw UpdateProblem.wouldNotOpen }
        if let short = DiskSpace.shortfall(needed: UpdateInstall.size(inside), at: app.deletingLastPathComponent()) { throw UpdateProblem.noRoom(short) }
        do { try FileManager.default.copyItem(at: inside, to: fresh) }
        catch { throw UpdateProblem.wouldNotOpen }
    }

    //The version is read from the signed part, not from the file, which could change after the check
    private func check(_ copy: URL) throws
    {
        guard let details = UpdateRules.signed(copy, by: rules.app) else { throw UpdateProblem.notOurs }
        let list = details[kSecCodeInfoPList as String] as? [String: Any]
        guard let found = (list?["CFBundleShortVersionString"] as? String).flatMap(AppVersion.init), found == version, found > current else { throw UpdateProblem.wrongVersion }
    }

    //One step for the disk, so there is a whole app in place at every moment. Afterwards the old one is where the new one was
    //Checked just before, as time may have passed, and again in place, where nothing can slip in between
    func swap(_ fresh: URL) throws
    {
        try check(fresh)
        checked()
        if let reason = UpdateInstall.exchange(fresh, app) { throw UpdateProblem.notSwapped(reason) }
        do { try check(app) }
        catch
        {
            try putBack(fresh)
            throw error
        }
    }

    func putBack(_ old: URL) throws
    {
        guard let reason = UpdateInstall.exchange(old, app) else { return }
        try? FileManager.default.removeItem(at: note) //That folder now holds the only good copy, so it must not be cleared up
        throw UpdateProblem.notPutBack(reason)
    }

    static func exchange(_ one: URL, _ other: URL) -> String?
    {
        renamex_np(one.path, other.path, UInt32(RENAME_SWAP)) == 0 ? nil : String(cString: strerror(errno))
    }

    //Clears up after an update, finished or not. The app does this once it is running, which is also how the old copy knows it may go
    static func tidy(app: URL, work: URL = UpdateInstall.work)
    {
        guard FileManager.default.fileExists(atPath: work.path) else { return }
        if let path = try? String(contentsOf: note(work), encoding: .utf8)
        {
            let folder = URL(fileURLWithPath: path, isDirectory: true)
            if isBeside(folder, app) { try? FileManager.default.removeItem(at: folder) }
        }
        let mount = mount(work)
        var inside = stat(), outside = stat()
        if stat(mount.path, &inside) == 0, stat(work.path, &outside) == 0, inside.st_dev != outside.st_dev, !hdiutil(["detach", mount.path, "-force"]) { return }
        try? FileManager.default.removeItem(at: work)
    }

    private static func isBeside(_ folder: URL, _ app: URL) -> Bool
    {
        folder.lastPathComponent.hasPrefix(BESIDE) && folder.deletingLastPathComponent().path == app.deletingLastPathComponent().path
    }

    private static func hdiutil(_ arguments: [String]) -> Bool
    {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return false }
        process.waitUntilExit()
        return process.terminationStatus == 0
    }

    private static func size(_ folder: URL) -> Int64
    {
        let files = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: [.totalFileAllocatedSizeKey])
        return (files?.compactMap { ($0 as? URL).flatMap { try? $0.resourceValues(forKeys: [.totalFileAllocatedSizeKey]).totalFileAllocatedSize } } ?? []).reduce(0) { $0 + Int64($1) }
    }
}

//The last part is done by the old copy from beside the new one: it opens the new one, and goes back in place if that does not start
struct UpdateFinish
{
    static let ARGUMENT = "--finish-update"

    var app: URL
    var old: URL
    var open: (URL) -> Void = UpdateFinish.openApp
    var isRunning: (URL) -> Bool = UpdateFinish.isRunning
    var toQuit: TimeInterval = 60
    var toStart: TimeInterval = 20 //Without a sign of the new one

    enum Outcome
    {
        case started
        case putBack
        case nothingDone
    }

    //Starts the old copy, which is beside the new one by now
    static func start(app: URL, old: URL) throws
    {
        guard let program = Bundle(url: old)?.executablePath else { throw UpdateProblem.notSwapped("the old one has gone") }
        _ = try ChildProcess.spawn(executable: program, arguments: [ARGUMENT, app.path, "\(getpid())"], environment: ProcessInfo.processInfo.environment)
    }

    static func run(_ arguments: [String])
    {
        let old = Bundle.main.bundleURL.realLocation
        guard arguments.count == 2, let parent = Int32(arguments[1]), old.deletingLastPathComponent().lastPathComponent.hasPrefix(UpdateInstall.BESIDE) else { return }
        _ = UpdateFinish(app: URL(fileURLWithPath: arguments[0], isDirectory: true), old: old).run(after: parent)
    }

    func run(after parent: pid_t) -> Outcome
    {
        let end = Date().addingTimeInterval(toQuit)
        while kill(parent, 0) == 0
        {
            if Date() > end { return .nothingDone }
            usleep(100_000)
        }
        open(app)
        var lastSeen = Date()
        while FileManager.default.fileExists(atPath: old.path)
        {
            if isRunning(app) { lastSeen = Date() }
            else if Date().timeIntervalSince(lastSeen) > toStart
            {
                guard UpdateInstall.exchange(old, app) == nil else { return .nothingDone }
                open(app)
                return .putBack
            }
            usleep(200_000)
        }
        return .started
    }

    private static func openApp(_ app: URL)
    {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        process.arguments = [app.path]
        try? process.run()
        process.waitUntilExit()
    }

    private static func isRunning(_ app: URL) -> Bool
    {
        var ids = [pid_t](repeating: 0, count: 16384)
        let count = Int(proc_listallpids(&ids, Int32(ids.count * MemoryLayout<pid_t>.size)))
        var path = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        return ids.prefix(max(0, count)).contains { proc_pidpath($0, &path, UInt32(path.count)) > 0 && String(cString: path).hasPrefix(app.path + "/Contents/MacOS/") }
    }
}
