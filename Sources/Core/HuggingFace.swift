import Foundation

//Only the public API is used, so no account or token is needed

struct HFModel: Decodable, Equatable, Identifiable
{
    var id: String
    var downloads: Int
    var likes: Int
    var tags: [String]
    var pipelineTag: String?
    var lastModified: String?
    var gated: Bool

    var publisher: String { id.split(separator: "/").first.map(String.init) ?? "" }
    var repository: String { id.split(separator: "/").dropFirst().joined(separator: "/") }

    var licence: String?
    {
        tags.first { $0.lowercased().hasPrefix("license:") }.map { HuggingFace.licenceName(String($0.dropFirst(8))) }
    }

    private enum CodingKeys: String, CodingKey
    {
        case id, modelId, downloads, likes, tags, lastModified, gated
        case pipelineTag = "pipeline_tag"
    }

    init(id: String, downloads: Int = 0, likes: Int = 0, tags: [String] = [], pipelineTag: String? = nil,
         lastModified: String? = nil, gated: Bool = false)
    {
        self.id = id
        self.downloads = downloads
        self.likes = likes
        self.tags = tags
        self.pipelineTag = pipelineTag
        self.lastModified = lastModified
        self.gated = gated
    }

    init(from decoder: Decoder) throws
    {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        //Older replies call the field modelId
        if let id = try container.decodeIfPresent(String.self, forKey: .id) { self.id = id }
        else { self.id = try container.decode(String.self, forKey: .modelId) }
        downloads = try container.decodeIfPresent(Int.self, forKey: .downloads) ?? 0
        likes = try container.decodeIfPresent(Int.self, forKey: .likes) ?? 0
        tags = try container.decodeIfPresent([String].self, forKey: .tags) ?? []
        pipelineTag = try container.decodeIfPresent(String.self, forKey: .pipelineTag)
        lastModified = try container.decodeIfPresent(String.self, forKey: .lastModified)
        //"gated" is false, or a word such as "auto" or "manual"
        if let flag = try? container.decodeIfPresent(Bool.self, forKey: .gated) { gated = flag }
        else { gated = (try? container.decodeIfPresent(String.self, forKey: .gated)) != nil }
    }
}

struct HFFile: Equatable
{
    var path: String
    var size: UInt64
    var sha256: String? = nil //Published for large files, and checked after the download
}

enum HFFileKind: String, Equatable
{
    case model
    case projector
    case extra //Not loadable on their own, such as adapters and draft heads

    var label: String
    {
        switch self
        {
        case .model: return "Model"
        case .projector: return "Vision projector, used with a model so it can read images"
        case .extra: return "Add-on file, not a model on its own"
        }
    }
}

struct HFRepoInfo: Equatable
{
    var id: String
    var gated = false
    var isPrivate = false
    var disabled = false
    var licence: String?
    var architecture: String?
    var contextLength: Int?
    var pipelineTag: String?
    var chatTemplate: String?

    var readsImages: Bool { HuggingFace.readsImages(pipelineTag) }
}

struct HFFailure: Error, Equatable
{
    enum Kind: Equatable { case offline, limited, needsAccount, notFound, server, other }
    var kind: Kind
    var message: String
}

struct HFModelFile: Equatable, Identifiable
{
    var name: String
    var quantisation: String
    var parts: [HFFile]
    var folder = ""
    var kind = HFFileKind.model

    //Two folders of one repository can hold files with the same name
    var id: String { folder.isEmpty ? name : folder + "/" + name }

    func localRepo(_ repo: String) -> String
    {
        folder.isEmpty ? repo : repo + "/" + folder
    }
    var size: UInt64 { parts.reduce(0) { $0 + $1.size } }
    var isSplit: Bool { parts.count > 1 }
}

enum HuggingFace
{
    //The tests use this to put a stub in Hugging Face's place
    static let HOST: String =
    {
        if let override = ProcessInfo.processInfo.environment["LOCALISE_HF_HOST"], let url = URL(string: override),
           let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http", url.host != nil
        {
            return override.hasSuffix("/") ? String(override.dropLast()) : override
        }
        return "https://huggingface.co"
    }()

    static let USUAL_QUANTISATION = "Q4_K_M"
    private static let nextBest = ["Q4_K_M", "Q4_K_S", "Q4_K_L", "Q4_K_XL", "Q4_0", "IQ4_XS", "Q5_K_S", "Q5_K_M", "Q4_1", "Q3_K_L", "Q3_K_M"]

    //Anything else is never put into an address
    static func isValidRepo(_ repo: String) -> Bool
    {
        let pieces = repo.split(separator: "/", omittingEmptySubsequences: false)
        guard pieces.count == 2 else { return false }
        for piece in pieces
        {
            guard !piece.isEmpty, piece.utf8.count <= 96, piece != ".", piece != "..", !piece.contains("..") else { return false }
            guard piece.unicodeScalars.allSatisfy({ $0.isASCII && (CharacterSet.alphanumerics.contains($0) || "._-".unicodeScalars.contains($0)) }) else { return false }
        }
        return true
    }

    private static func escaped(_ path: String) -> String
    {
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-~")
        return path.split(separator: "/").filter { $0 != "." && $0 != ".." }
            .map { String($0).addingPercentEncoding(withAllowedCharacters: allowed) ?? "_" }
            .joined(separator: "/")
    }

    static func searchURL(_ query: String, limit: Int = 40, host: String = HOST) -> URL
    {
        var components = URLComponents(string: "\(host)/api/models")!
        components.queryItems = [
            URLQueryItem(name: "search", value: query),
            URLQueryItem(name: "filter", value: "gguf"),
            URLQueryItem(name: "sort", value: "downloads"),
            URLQueryItem(name: "direction", value: "-1"),
            URLQueryItem(name: "limit", value: String(limit))
        ]
        return components.url!
    }

    static func filesURL(repo: String, host: String = HOST) -> URL
    {
        URL(string: "\(host)/api/models/\(escaped(repo))/tree/main?recursive=true") ?? URL(string: host)!
    }

    static func infoURL(repo: String, host: String = HOST) -> URL
    {
        URL(string: "\(host)/api/models/\(escaped(repo))") ?? URL(string: host)!
    }

    static func pageURL(repo: String, host: String = HOST) -> URL?
    {
        isValidRepo(repo) ? URL(string: "\(host)/\(repo)") : nil
    }

    static func downloadURL(repo: String, path: String, host: String = HOST) -> URL
    {
        URL(string: "\(host)/\(escaped(repo))/resolve/main/\(escaped(path))?download=true") ?? URL(string: host)!
    }

    static func decodeSearch(_ data: Data) throws -> [HFModel]
    {
        try JSONDecoder().decode([HFModel].self, from: data)
    }

    //Big files are stored through LFS, which has the real size and the SHA-256 sum
    static func decodeFiles(_ data: Data) throws -> [HFFile]
    {
        guard let entries = JSONValue.parse(data)?.arrayValue else
        {
            throw DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: "The file list was not a JSON array"))
        }
        var files: [HFFile] = []
        for entry in entries
        {
            guard entry["type"]?.stringValue == "file", let path = entry["path"]?.stringValue else { continue }
            let size = entry["lfs"]?["size"]?.doubleValue ?? entry["size"]?.doubleValue ?? 0
            //A size that makes no sense is treated as unknown
            let bytes = size.isFinite && size > 0 && size < 9e18 ? UInt64(size) : 0
            var sum = entry["lfs"]?["oid"]?.stringValue?.lowercased()
            if let found = sum, found.utf8.count != 64 || !found.allSatisfy({ $0.isHexDigit }) { sum = nil }
            files.append(HFFile(path: path, size: bytes, sha256: sum))
        }
        return files
    }

    static func decodeInfo(_ data: Data) throws -> HFRepoInfo
    {
        guard let root = JSONValue.parse(data), root.objectValue != nil else
        {
            throw DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: "The repository details were not a JSON object"))
        }
        var info = HFRepoInfo(id: root["id"]?.stringValue ?? root["modelId"]?.stringValue ?? "")
        if let flag = root["gated"]?.boolValue { info.gated = flag }
        else if let word = root["gated"]?.stringValue { info.gated = !word.isEmpty && word.lowercased() != "false" }
        info.isPrivate = root["private"]?.boolValue ?? false
        info.disabled = root["disabled"]?.boolValue ?? false
        info.pipelineTag = root["pipeline_tag"]?.stringValue
        info.architecture = root["gguf"]?["architecture"]?.stringValue
        info.chatTemplate = root["gguf"]?["chat_template"]?.stringValue
        if let context = root["gguf"]?["context_length"]?.doubleValue, context.isFinite, context > 0, context < 1e12
        {
            info.contextLength = Int(context)
        }

        let card = root["cardData"]
        var licence = card?["license"]?.stringValue ?? card?["license"]?[0]?.stringValue
        if licence == nil
        {
            let tags = root["tags"]?.arrayValue?.compactMap { $0.stringValue } ?? []
            licence = tags.first { $0.lowercased().hasPrefix("license:") }.map { String($0.dropFirst(8)) }
        }
        if let found = licence
        {
            //"other" means the publisher wrote their own
            if found.lowercased() == "other", let named = card?["license_name"]?.stringValue, !named.isEmpty { info.licence = licenceName(named) }
            else { info.licence = licenceName(found) }
        }
        return info
    }

    static func licenceName(_ identifier: String) -> String
    {
        let known = ["apache-2.0": "Apache 2.0", "mit": "MIT", "gpl-3.0": "GPL 3.0", "agpl-3.0": "AGPL 3.0", "lgpl-3.0": "LGPL 3.0",
                     "bsd-3-clause": "BSD 3-Clause", "cc-by-4.0": "CC BY 4.0", "cc-by-sa-4.0": "CC BY-SA 4.0",
                     "cc-by-nc-4.0": "CC BY-NC 4.0 (non-commercial)", "cc-by-nc-sa-4.0": "CC BY-NC-SA 4.0 (non-commercial)",
                     "cc0-1.0": "CC0 (public domain)", "openrail": "OpenRAIL", "other": "Publisher's own terms"]
        let key = identifier.trimmingCharacters(in: .whitespaces).lowercased()
        if let name = known[key] { return name }
        return String(ModelPaths.safeName(identifier, maxBytes: 60))
    }

    static func quantisation(of fileName: String) -> String
    {
        let pattern = #"(?i)(IQ\d_[A-Z0-9_]+|Q\d{1,2}_K_(?:XXL|XL|[SML])|Q\d{1,2}_K|Q\d{1,2}_\d|Q\d{1,2}|BF16|FP?16|FP?32)(?=[._-]|$)"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return "" }
        let range = NSRange(fileName.startIndex..., in: fileName)
        guard let match = regex.matches(in: fileName, range: range).last, let found = Range(match.range, in: fileName) else { return "" }
        return fileName[found].uppercased()
    }

    //By llama.cpp's numbering
    static func quantisation(fileType: Int?) -> String
    {
        let names: [Int: String] = [0: "F32", 1: "F16", 2: "Q4_0", 3: "Q4_1", 7: "Q8_0", 8: "Q5_0", 9: "Q5_1", 10: "Q2_K", 11: "Q3_K_S",
                                    12: "Q3_K_M", 13: "Q3_K_L", 14: "Q4_K_S", 15: "Q4_K_M", 16: "Q5_K_S", 17: "Q5_K_M", 18: "Q6_K",
                                    19: "IQ2_XXS", 20: "IQ2_XS", 21: "Q2_K_S", 22: "IQ3_XS", 23: "IQ3_XXS", 24: "IQ1_S", 25: "IQ4_NL",
                                    26: "IQ3_S", 27: "IQ3_M", 28: "IQ2_S", 29: "IQ2_M", 30: "IQ4_XS", 31: "IQ1_M", 32: "BF16",
                                    36: "TQ1_0", 37: "TQ2_0"]
        return fileType.flatMap { names[$0] } ?? ""
    }

    static func bitDepth(of quantisation: String) -> Int?
    {
        let upper = quantisation.uppercased()
        if upper.hasSuffix("F16") || upper == "FP16" { return 16 }
        if upper.hasSuffix("32") { return 32 }
        let digits = upper.drop { !$0.isNumber }.prefix { $0.isNumber }
        return Int(digits)
    }

    static func splitPart(of fileName: String) -> (base: String, part: Int, total: Int)?
    {
        let pattern = #"^(.*)-(\d{5})-of-(\d{5})\.gguf$"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]),
              let match = regex.firstMatch(in: fileName, range: NSRange(fileName.startIndex..., in: fileName)),
              let base = Range(match.range(at: 1), in: fileName),
              let part = Range(match.range(at: 2), in: fileName),
              let total = Range(match.range(at: 3), in: fileName)
        else { return nil }
        return (String(fileName[base]), Int(fileName[part]) ?? 0, Int(fileName[total]) ?? 0)
    }

    //Repositories keep helper files beside the models
    static func kind(ofPath path: String) -> HFFileKind
    {
        let words = Set(path.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init))
        if words.contains("mmproj") || words.contains("projector") { return .projector }
        let helpers: Set<String> = ["imatrix", "mtp", "dflash", "lora", "adapter", "adapters", "vocab", "cvector", "controlvector"]
        return words.isDisjoint(with: helpers) ? .model : .extra
    }

    private static func grouped(_ files: [HFFile], keeping wanted: (HFFileKind) -> Bool) -> [HFModelFile]
    {
        var groups: [String: HFModelFile] = [:]
        for file in files
        {
            let name = (file.path as NSString).lastPathComponent
            guard name.lowercased().hasSuffix(".gguf") else { continue }
            let kind = kind(ofPath: file.path)
            guard wanted(kind) else { continue }
            let folder = (file.path as NSString).deletingLastPathComponent
            if let split = splitPart(of: name)
            {
                let key = folder + "/" + split.base
                var group = groups[key] ?? HFModelFile(name: split.base + ".gguf", quantisation: quantisation(of: split.base), parts: [], folder: folder, kind: kind)
                group.parts.append(file)
                groups[key] = group
            }
            else
            {
                groups[file.path] = HFModelFile(name: name, quantisation: quantisation(of: name), parts: [file], folder: folder, kind: kind)
            }
        }
        return groups.values
            .map { group in
                var sorted = group
                sorted.parts.sort { $0.path < $1.path }
                return sorted
            }
            .sorted { $0.size == $1.size ? $0.id < $1.id : $0.size < $1.size }
    }

    static func modelFiles(from files: [HFFile]) -> [HFModelFile]
    {
        grouped(files) { $0 == .model }
    }

    static func extraFiles(from files: [HFFile]) -> [HFModelFile]
    {
        grouped(files) { $0 != .model }
    }

    static func readsImages(_ pipelineTag: String?) -> Bool
    {
        ["image-text-to-text", "image-to-text", "any-to-any", "visual-question-answering"].contains(pipelineTag ?? "")
    }

    static func isWhole(_ file: HFModelFile) -> Bool
    {
        let numbers = file.parts.compactMap { splitPart(of: ($0.path as NSString).lastPathComponent) }
        if numbers.isEmpty { return file.parts.count == 1 }
        guard numbers.count == file.parts.count, let total = numbers.first?.total, total >= 1 else { return false }
        return numbers.allSatisfy { $0.total == total } && numbers.map { $0.part }.sorted() == Array(1...total)
    }

    //The largest file that fits whole, but nothing above 8 bits when a smaller one fits
    static let BEST_THAT_FITS = "Best that fits"
    static let BEST_THAT_RUNS = "Best that runs here"

    static func recommended(in files: [HFModelFile], verdict: (HFModelFile) -> FitVerdict) -> (id: String, label: String)?
    {
        let whole = files.filter { $0.kind == .model && isWhole($0) }.sorted { $0.size < $1.size }
        let fitting = whole.filter { verdict($0) == .fitsOnGPU }
        let sensible = fitting.filter { (bitDepth(of: $0.quantisation) ?? 0) <= 8 }
        if let best = sensible.last ?? fitting.first { return (best.id, BEST_THAT_FITS) }

        let running = whole.filter { verdict($0) == .partlyOnCPU }
        for name in nextBest
        {
            //Several files can share a quantisation, and the smallest is the plain one
            guard let match = whole.first(where: { $0.quantisation == name }) else { continue }
            if running.contains(match) { return (match.id, BEST_THAT_RUNS) }
            break
        }
        if let largest = running.last { return (largest.id, BEST_THAT_RUNS) }
        return nil
    }

    private static let session: URLSession =
    {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 20 //Seconds
        configuration.waitsForConnectivity = false
        return URLSession(configuration: configuration)
    }()

    static func failure(status: Int, wait: Double? = nil) -> HFFailure?
    {
        switch status
        {
        case 200...299:
            return nil
        case 401, 403:
            return HFFailure(kind: .needsAccount, message: "This repository is private or gated, so Hugging Face only shows it to a signed-in account. Localise has no sign-in.")
        case 404:
            return HFFailure(kind: .notFound, message: "Hugging Face has no repository with that name.")
        case 429:
            var when = "in a minute"
            if let wait, wait > 0 { when = wait < 90 ? "in \(Int(wait.rounded(.up))) seconds" : "in about \(Int((wait / 60).rounded(.up))) minutes" }
            return HFFailure(kind: .limited, message: "Hugging Face is limiting requests from this network. Try again \(when).")
        case 500...599:
            return HFFailure(kind: .server, message: "Hugging Face is having trouble (HTTP \(status)). Try again in a moment.")
        default:
            return HFFailure(kind: .other, message: "Hugging Face answered with HTTP \(status).")
        }
    }

    static func failure(for error: Error) -> HFFailure
    {
        if let already = error as? HFFailure { return already }
        guard let failure = error as? URLError else
        {
            return HFFailure(kind: .other, message: "Hugging Face's answer could not be read.")
        }
        switch failure.code
        {
        case .notConnectedToInternet, .dataNotAllowed, .internationalRoamingOff, .networkConnectionLost:
            return HFFailure(kind: .offline, message: "There is no internet connection. Check the network and try again.")
        case .cannotFindHost, .dnsLookupFailed, .cannotConnectToHost:
            return HFFailure(kind: .offline, message: "Hugging Face could not be reached. Check the network and try again.")
        case .timedOut:
            return HFFailure(kind: .offline, message: "Hugging Face did not answer in time. Check the network and try again.")
        default:
            return HFFailure(kind: .other, message: "Hugging Face could not be reached: \(failure.localizedDescription)")
        }
    }

    static func fetch(_ url: URL) async throws -> (Data, HTTPURLResponse)
    {
        do
        {
            let (data, response) = try await session.data(from: url)
            guard let http = response as? HTTPURLResponse else { throw HFFailure(kind: .other, message: "Hugging Face's answer could not be read.") }
            let wait = DownloadPlanner.waitSeconds(retryAfter: http.value(forHTTPHeaderField: "Retry-After"),
                                                   rateLimit: http.value(forHTTPHeaderField: "RateLimit"))
            if let failure = failure(status: http.statusCode, wait: wait) { throw failure }
            return (data, http)
        }
        catch
        {
            if error is CancellationError || (error as? URLError)?.code == .cancelled { throw CancellationError() }
            throw failure(for: error)
        }
    }

    static func search(_ query: String, host: String = HOST) async throws -> [HFModel]
    {
        let (data, _) = try await fetch(searchURL(query, host: host))
        do { return try decodeSearch(data) }
        catch { throw HFFailure(kind: .other, message: "Hugging Face's answer could not be read.") }
    }

    static func repoInfo(repo: String, host: String = HOST) async throws -> HFRepoInfo
    {
        guard isValidRepo(repo) else { throw HFFailure(kind: .notFound, message: "That is not a Hugging Face repository name.") }
        let (data, _) = try await fetch(infoURL(repo: repo, host: host))
        do { return try decodeInfo(data) }
        catch { throw HFFailure(kind: .other, message: "Hugging Face's answer could not be read.") }
    }

    //The header looks like: <https://...>; rel="next"
    static func nextPage(link: String?, host: String) -> URL?
    {
        guard let link else { return nil }
        for piece in link.split(separator: ",") where piece.contains("rel=\"next\"")
        {
            guard let open = piece.firstIndex(of: "<"), let close = piece.firstIndex(of: ">"), open < close,
                  let url = URL(string: String(piece[piece.index(after: open)..<close])) else { continue }
            //Security: only follow a next page on the server that was asked
            if let wanted = URL(string: host), url.host == wanted.host, url.port == wanted.port, url.scheme == wanted.scheme { return url }
        }
        return nil
    }

    static func listFiles(repo: String, host: String = HOST) async throws -> [HFFile]
    {
        guard isValidRepo(repo) else { throw HFFailure(kind: .notFound, message: "That is not a Hugging Face repository name.") }
        var files: [HFFile] = []
        var page: URL? = filesURL(repo: repo, host: host)
        var pages = 0
        while let url = page, pages < 50
        {
            let (data, response) = try await fetch(url)
            do { files += try decodeFiles(data) }
            catch { throw HFFailure(kind: .other, message: "Hugging Face's answer could not be read.") }
            page = nextPage(link: response.value(forHTTPHeaderField: "Link"), host: host)
            pages += 1
        }
        return files
    }
}

//Waits until typing stops, so a search does not send a request for every letter
final class Debouncer
{
    private var pending: Task<Void, Never>?
    let delay: Double

    init(delay: Double = 0.35)
    {
        self.delay = delay
    }

    func schedule(_ work: @escaping () async -> Void)
    {
        pending?.cancel()
        let delay = self.delay
        pending = Task
        {
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            if Task.isCancelled { return }
            await work()
        }
    }

    func cancel()
    {
        pending?.cancel()
        pending = nil
    }
}
