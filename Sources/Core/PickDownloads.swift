import Foundation

//Which downloads belong to a card on Find models: the model and its picture file

struct ListedDownload: Equatable
{
    var repo: String
    var fileID: String
    var state: DownloadState
    var onDisk = true
    var byCard = false

    var counts: Bool { state != .cancelled && (state != .finished || onDisk) }
}

enum PickDownloads
{
    static func model(of pick: ModelPick, in list: [ListedDownload]) -> Int?
    {
        list.firstIndex { $0.repo == pick.repo && $0.fileID == pick.file && $0.counts }
    }

    static func pictures(of pick: ModelPick, in list: [ListedDownload]) -> Int?
    {
        list.firstIndex { $0.repo == pick.repo && $0.fileID == pick.pictureFile && $0.counts }
    }

    //The picture file stays if another size here uses it, or the card did not fetch it
    static func cancelled(_ pick: ModelPick, in list: [ListedDownload], othersOnDisk: Bool) -> [Int]
    {
        let others = othersOnDisk || list.contains { $0.repo == pick.repo && $0.fileID != pick.file && HuggingFace.kind(ofPath: $0.fileID) == .model && $0.counts }
        let pictures = pictures(of: pick, in: list).flatMap { others || !list[$0].byCard || list[$0].state == .finished ? nil : $0 }
        return [model(of: pick, in: list), pictures].compactMap { $0 }
    }

    static func names(_ rows: [(repo: String, fileID: String)]) -> [String]
    {
        let files = rows.map { ($0.fileID as NSString).lastPathComponent }
        let ids = rows.map { $0.repo + "/" + $0.fileID }
        let publishers = rows.map { String($0.repo.prefix { $0 != "/" }) }
        let models = rows.indices.filter { HuggingFace.kind(ofPath: rows[$0].fileID) == .model }
        let names = ModelNames.readable(Dictionary(models.map { (ids[$0], files[$0]) }) { first, _ in first },
                                        publishers: Dictionary(models.map { (ids[$0], publishers[$0]) }) { first, _ in first })
        return rows.indices.map
        { index in
            if let name = names[ids[index]] { return name }
            let model = ModelNames.readable((rows[index].repo as NSString).lastPathComponent)
            return HuggingFace.kind(ofPath: rows[index].fileID) == .projector ? "\(model), picture file" : "\(model), \(files[index])"
        }
    }

    static func anotherSize(of pick: ModelPick, among files: [(repo: String, fileName: String)]) -> Bool
    {
        files.contains { pick.isFrom($0.repo) && !pick.matches(repo: $0.repo, fileName: $0.fileName) }
    }

    static func anyBeside(_ picks: [ModelPick], in list: [ListedDownload]) -> Bool
    {
        list.contains { row in !picks.contains { $0.repo == row.repo && (row.fileID == $0.file || (row.fileID == $0.pictureFile && model(of: $0, in: list) != nil)) } }
    }
}
