import Foundation
import Combine

//One download as the window shows it. DownloadSet does the work
@MainActor
final class DownloadItem: ObservableObject, Identifiable
{
    let id = UUID()
    let files: DownloadSet? //nil when it was refused before it began
    let repo: String
    let fileID: String //The path inside the repository, as names can repeat
    let name: String
    var partCount: Int { files?.jobs.count ?? 1 }
    @Published var state: DownloadState = .waiting { didSet { if state != oldValue { onState?() } } }
    var onState: (() -> Void)? //Not called for every bit that arrives
    @Published var receivedBytes: Int64 = 0
    @Published var totalBytes: Int64 = 0
    @Published var bytesPerSecond: Double = 0
    @Published var currentPart = 1
    @Published var note: String?
    var onFinished: (() -> Void)?
    var byCard = false
    private var refreshWaiting = false

    init(set: DownloadSet)
    {
        files = set
        repo = set.manifest.repo
        fileID = set.manifest.fileID
        name = set.manifest.name
        set.onChange =
        { [weak self] in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.refreshSoon() } }
        }
        refresh()
    }

    init(refused reason: String, repo: String, fileID: String, name: String)
    {
        files = nil
        self.repo = repo
        self.fileID = fileID
        self.name = name
        state = .failed(reason)
    }

    var fraction: Double { totalBytes > 0 ? min(1, Double(receivedBytes) / Double(totalBytes)) : 0 }

    //Groups changes into a few redraws a second
    private func refreshSoon()
    {
        guard let set = files else { return }
        if set.state != state
        {
            refresh()
            return
        }
        guard !refreshWaiting else { return }
        refreshWaiting = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2)
        {
            MainActor.assumeIsolated
            {
                self.refreshWaiting = false
                self.refresh()
            }
        }
    }

    private func refresh()
    {
        guard let set = files else { return }
        let wasFinished = state == .finished
        receivedBytes = set.receivedBytes
        totalBytes = set.totalBytes
        bytesPerSecond = set.bytesPerSecond
        currentPart = set.currentPart
        note = set.note
        let now = set.state
        if now != state { state = now }
        if now == .finished, !wasFinished { onFinished?() }
    }

    func start()
    {
        files?.start()
        refresh()
    }

    func pause()
    {
        files?.pause()
        refresh()
    }

    //Also deletes any finished parts
    func cancel()
    {
        files?.cancel()
        if files == nil { state = .cancelled }
        refresh()
    }
}
