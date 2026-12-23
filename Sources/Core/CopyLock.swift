import Foundation

//Two copies in one folder would overwrite each other's settings
//The system lets go of the lock when the app ends, even after a crash

final class CopyLock
{
    private let descriptor: Int32

    private init(descriptor: Int32)
    {
        self.descriptor = descriptor
    }

    deinit
    {
        flock(descriptor, LOCK_UN)
        close(descriptor)
    }

    enum Outcome
    {
        case taken(CopyLock) //Keep hold of this while the app runs
        case heldBy(Int32?)
        case unavailable
    }

    static var file: URL { AppInfo.dataFolder.appendingPathComponent("app.lock") }

    static func take(file: URL = CopyLock.file, processID: Int32 = ProcessInfo.processInfo.processIdentifier) -> Outcome
    {
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        let descriptor = open(file.path, O_CREAT | O_RDWR, 0o644)
        guard descriptor >= 0 else { return .unavailable }
        if flock(descriptor, LOCK_EX | LOCK_NB) != 0
        {
            close(descriptor)
            let text = (try? String(contentsOf: file, encoding: .utf8)) ?? ""
            return .heldBy(Int32(text.trimmingCharacters(in: .whitespacesAndNewlines)))
        }
        //So a second copy knows which one to bring forward
        ftruncate(descriptor, 0)
        let text = Array("\(processID)\n".utf8)
        _ = text.withUnsafeBytes { pwrite(descriptor, $0.baseAddress, $0.count, 0) }
        return .taken(CopyLock(descriptor: descriptor))
    }
}
