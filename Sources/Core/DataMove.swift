import Foundation

//Renames the old data folder on first start, nothing is copied
enum DataMove
{
    enum Outcome: Equatable
    {
        case nothingToDo
        case moved
        case oldCopyRunning(Int32?) //The old app is open and would lose its folder
        case failed(String)
    }

    static func takeOver(from old: URL, to new: URL) -> Outcome
    {
        let files = FileManager.default
        var isFolder: ObjCBool = false
        guard files.fileExists(atPath: old.path, isDirectory: &isFolder), isFolder.boolValue else { return .nothingToDo }

        //Never touch a new folder that has anything in it
        let inTheWay = files.fileExists(atPath: new.path)
        if inTheWay && !isBare(new) { return .nothingToDo }

        switch CopyLock.take(file: old.appendingPathComponent("app.lock"))
        {
        case .heldBy(let processID): return .oldCopyRunning(processID)
        case .unavailable: return .failed("\(old.path) cannot be written to.")
        case .taken(let lock):
            defer { withExtendedLifetime(lock) {} }
            let aside = new.deletingLastPathComponent().appendingPathComponent(".\(new.lastPathComponent)-\(UUID().uuidString)")
            do
            {
                if inTheWay { try files.moveItem(at: new, to: aside) }
                do { try files.moveItem(at: old, to: new) }
                catch
                {
                    if inTheWay { try? files.moveItem(at: aside, to: new) }
                    throw error
                }
                if inTheWay { try? files.removeItem(at: aside) }
                return .moved
            }
            catch { return .failed(error.localizedDescription) }
        }
    }

    static func isBare(_ folder: URL) -> Bool
    {
        guard let inside = try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.isDirectoryKey]) else { return false }
        return inside.allSatisfy
        { item in
            if item.lastPathComponent == "app.lock" || item.lastPathComponent == ".DS_Store" { return true }
            guard (try? item.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true else { return false }
            return ((try? FileManager.default.contentsOfDirectory(atPath: item.path)) ?? ["?"]).isEmpty
        }
    }
}
