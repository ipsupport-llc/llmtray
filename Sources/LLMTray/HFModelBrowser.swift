import Combine
import Foundation
import LLMTrayCore
import SwiftUI

extension Notification.Name {
    static let showHFBrowser = Notification.Name("LLMTray.showHFBrowser")
    static let modelsDidChange = Notification.Name("LLMTray.modelsDidChange")
}

struct HFModelSummary: Identifiable, Decodable, Hashable {
    var id: String { modelId }
    let modelId: String
    let downloads: Int?
    let likes: Int?
    let lastModified: String?
    /// The Hub's library and pipeline tags, from a search: an image or
    /// sound model is left out of the results (ChatModelCheck).
    var libraryName: String? = nil
    var pipelineTag: String? = nil

    enum CodingKeys: String, CodingKey {
        case modelId = "id"
        case downloads
        case likes
        case lastModified
        case libraryName = "library_name"
        case pipelineTag = "pipeline_tag"
    }
}

enum HFSortOption: String, CaseIterable, Identifiable {
    case downloads
    case likes
    case lastModified

    var id: String { rawValue }
    /// Value HF's own `sort` query parameter expects -- happens to match
    /// this enum's cases 1:1 today, kept as an explicit mapping (not just
    /// rawValue) so a future rename of the case doesn't silently start
    /// sending an invalid sort value.
    var apiValue: String {
        switch self {
        case .downloads: return "downloads"
        case .likes: return "likes"
        case .lastModified: return "lastModified"
        }
    }
    var label: String {
        switch self {
        case .downloads: return NSLocalizedString("Downloads", comment: "")
        case .likes: return NSLocalizedString("Likes", comment: "")
        case .lastModified: return NSLocalizedString("Recently updated", comment: "")
        }
    }
}

/// Where the model browser searches (adr/0032).
enum BrowseSource: String, CaseIterable, Identifiable {
    case huggingFace
    case kaggle

    var id: String { rawValue }
    var label: String {
        switch self {
        case .huggingFace: return "Hugging Face"
        case .kaggle: return "Kaggle"
        }
    }
}

/// The fit estimate itself is LLMTrayCore's (the wizard's recommendations
/// use it too); its dot and words are here.
extension ModelFitLevel {
    var color: Color {
        switch self {
        case .fits: return .green
        case .tight: return .orange
        case .unlikely: return .red
        }
    }

    var label: String {
        switch self {
        case .fits: return NSLocalizedString("Fits comfortably", comment: "")
        case .tight: return NSLocalizedString("Tight -- may not leave room for context", comment: "")
        case .unlikely: return NSLocalizedString("Larger than this Mac's RAM -- unlikely to load", comment: "")
        }
    }
}

private struct HFTreeEntry: Decodable {
    struct LFS: Decodable { let oid: String? }
    let type: String
    let path: String
    let size: Int?
    let oid: String?
    let lfs: LFS?
    /// The file's revision identity: the LFS sha256, else the git blob id.
    var revision: String? { lfs?.oid ?? oid }
}

/// Per-file bookkeeping keyed by repo-relative path (not URLSessionTask
/// identifier) -- a paused-then-resumed file gets a brand new task with a
/// new identifier, so path is the only stable key across that transition.
private struct FileDownload {
    let path: String
    let destination: URL
    let expectedBytes: Int64
    /// The Hub's id for this file's content (see HFTreeEntry.revision).
    var revision: String?
    var writtenBytes: Int64 = 0
    var resumeData: Data?
    var isDone = false
    /// Already on disk at its expected size and Hub revision when the
    /// download started (a relaunch mid-download): not fetched again, and
    /// kept if this attempt fails -- removed only by a cancel.
    var preexisting = false
    /// Restarted once from scratch after the file CDN refused it (its
    /// signed link expires an hour after the redirect: a long pause).
    var restarted = false
    /// A big file comes in byte ranges over several connections
    /// (DownloadParts) into `partial`, then is renamed into place.
    var fetcher: PartFetcher?
    var fetcherStarted = false
}

/// Searches the HF Hub for mlx-format models and downloads one straight
/// into <configured models root>/<org>/<name>/ -- the same layout
/// ModelDiscovery already scans, so a freshly downloaded model just shows
/// up in the picker once the download finishes.
@MainActor
final class HFModelBrowser: NSObject, ObservableObject, URLSessionDownloadDelegate {
    /// Written only after every file in the repo has finished downloading --
    /// this is what "already downloaded" actually checks (see
    /// ModelDiscovery.isDownloaded), not just config.json's existence,
    /// which would false-positive on a download interrupted partway through.
    static let completionMarkerName = ModelFolder.completionMarkerName
    /// Which revision of each file is on disk: a file is picked up after a
    /// relaunch only if its size AND its Hub id still match.
    static let manifestName = ModelFolder.manifestName

    @Published var query: String = ""
    @Published var results: [HFModelSummary] = []
    @Published var isSearching = false
    @Published var searchError: String?
    @Published var sortOption: HFSortOption = .downloads
    @Published var source: BrowseSource = .huggingFace
    @Published var kaggleSort: Kaggle.Sort = .hotness
    /// The Kaggle rows shown, by row id (Kaggle.Handle.folderID): a download
    /// of one of them comes from Kaggle.
    @Published var kaggleByID: [String: Kaggle.Result] = [:]
    // Keyed by model id rather than stored on HFModelSummary itself --
    // sizes arrive one at a time as each repo's detail fetch completes
    // (see fetchSizes below), and HFModelSummary is a value type sitting
    // in the `results` array, so updating one field of one element in
    // place would mean finding-and-replacing by index on every single
    // completion instead of a plain dictionary write.
    @Published var sizesByID: [String: Int64] = [:]
    /// License and access (gated or not) of each shown result.
    @Published var infoByID: [String: HubModelInfo] = [:]

    let physicalMemoryBytes = ProcessInfo.processInfo.physicalMemory

    @Published var downloadingID: String? {
        didSet { Self.activeDownload = downloadingID }
    }
    /// The repo any browser is downloading into the models folder, for a
    /// model removal: not that model, nor its <org>/ folder meanwhile.
    private(set) static var activeDownload: String?
    @Published var isPaused = false
    @Published var downloadProgress: Double = 0
    @Published var downloadSpeedBytesPerSec: Double = 0
    @Published var downloadETASeconds: Double?
    @Published var downloadStatusText: String = ""
    @Published var downloadError: String?
    /// A download that ran ended: completed (error nil) or failed. A
    /// cancel, or a refusal before it started, isn't sent.
    let downloadEnded = PassthroughSubject<(repo: String, error: String?), Never>()

    // Set (non-nil) to drive the model-card sheet's presentation --
    // modelCardID is the repo currently shown, independent of whatever's
    // being downloaded.
    @Published var modelCardID: String?
    @Published var modelCardMarkdown: String?
    @Published var modelCardLoading = false
    @Published var modelCardError: String?

    private var session: URLSession!
    private var onAllDone: (() -> Void)?
    /// Every download that completes, with its folder, before its own
    /// completion: the download queue adds the model's MTP drafter.
    var onModelDownloaded: ((_ folder: String) -> Void)?
    private var currentModelID = ""
    private var currentDestRoot: URL?

    // Mutated from urlSession's delegate callbacks and from the main
    // actor (download(), pause/resume/cancel): the session delivers its
    // callbacks on the main queue, so the two never run at once (task
    // cancellation is asynchronous -- a sibling's callback can still come
    // in after cancelDownload()). nonisolated(unsafe) because
    // didFinishDownloadingTo must move the temp file synchronously (it's
    // deleted the instant the callback returns), not through a Task.
    nonisolated(unsafe) private var files: [String: FileDownload] = [:]
    nonisolated(unsafe) private var tasksByPath: [String: URLSessionDownloadTask] = [:]
    nonisolated(unsafe) private var pathByTaskID: [Int: String] = [:]
    nonisolated(unsafe) private var totalBytesExpected: Int64 = 0
    /// Big files fetching now, and those waiting for a turn: as many at once
    /// as the connection budget allows (DownloadParts.connections).
    private var activeFetchers: Set<String> = []
    private var waitingFetchers: [String] = []
    private var maxActiveFetchers = 1
    /// The commit this download's files come from (see download()).
    private var currentRevision = "main"
    /// The Kaggle variation and version this download's files come from,
    /// instead of Hugging Face (adr/0032).
    private var currentKaggle: (handle: Kaggle.Handle, version: Int)?
    /// Bumped by every search: an earlier one's answer, landing late, is
    /// not shown over it.
    private var searchGeneration = 0
    /// Set on the delegate queue the moment a file comes back as an HTTP
    /// error: later completions of the same download are ignored (none may
    /// declare it done), until the next download() resets it.
    nonisolated(unsafe) private var downloadFailed = false
    /// Bumped by every download() and cancelDownload(): an earlier one's
    /// steps still in flight (the file listing) see they're stale.
    private var downloadGeneration = 0
    /// Speed and time left over the last 10 s (TransferRate), not per chunk.
    nonisolated(unsafe) private var rate = TransferRate()

    override init() {
        super.init()
        session = URLSession(configuration: .default, delegate: self, delegateQueue: .main)
    }

    /// Fetches a repo's README.md (the "model card") from the raw file
    /// endpoint -- most mlx-community repos have one, but it's not
    /// guaranteed, so a 404 is a normal outcome here, not an error worth
    /// alarming about.
    func showModelCard(for modelID: String) {
        modelCardID = modelID
        modelCardMarkdown = nil
        modelCardError = nil
        // A Kaggle row: its overview (ours: the Hugging Face card) came
        // with the search.
        if let result = kaggleByID[modelID] {
            if let overview = result.overview, !overview.isEmpty {
                modelCardMarkdown = overview
            } else {
                modelCardError = NSLocalizedString("No overview for this model on Kaggle.", comment: "")
            }
            return
        }
        modelCardLoading = true
        Task {
            defer { modelCardLoading = false }
            guard let url = URL(string: "https://huggingface.co/\(modelID)/raw/main/README.md") else { return }
            do {
                let (data, response) = try await URLSession.shared.data(from: url)
                if let http = response as? HTTPURLResponse, http.statusCode == 404 {
                    modelCardError = NSLocalizedString("No README.md in this repo.", comment: "")
                    return
                }
                modelCardMarkdown = String(data: data, encoding: .utf8)
            } catch {
                modelCardError = error.localizedDescription
            }
        }
    }

    func dismissModelCard() {
        modelCardID = nil
    }

    func search() {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        // Any search in flight is stale from here, this one or none.
        searchGeneration += 1
        let generation = searchGeneration
        guard !q.isEmpty else {
            isSearching = false
            return
        }
        isSearching = true
        searchError = nil
        sizesByID.removeAll()
        infoByID.removeAll()
        // The rows go with their sources: a Kaggle row never stays on
        // screen without the Kaggle variation it downloads.
        results = []
        kaggleByID.removeAll()
        if source == .kaggle { return searchKaggle(q, generation: generation) }
        Task {
            defer { if generation == searchGeneration { isSearching = false } }
            do {
                var comps = URLComponents(string: "https://huggingface.co/api/models")!
                comps.queryItems = [
                    URLQueryItem(name: "search", value: q),
                    // Narrows results to repos tagged for the mlx library --
                    // this server can only load mlx-format weights, so a
                    // plain PyTorch/GGUF hit would just fail to start.
                    URLQueryItem(name: "filter", value: "mlx"),
                    URLQueryItem(name: "sort", value: sortOption.apiValue),
                    URLQueryItem(name: "direction", value: "-1"),
                    URLQueryItem(name: "limit", value: "30"),
                ]
                let (data, _) = try await URLSession.shared.data(from: comps.url!)
                guard generation == searchGeneration else { return }
                // `filter=mlx` lets image generators (mflux), speech and
                // sound models through as well: not chat models, they'd
                // download and never be listed. Ours (MediaModels, drafters)
                // have their own rows.
                let fetched = try JSONDecoder().decode([HFModelSummary].self, from: data).filter {
                    MediaModels.entry(repo: $0.id) != nil || ModelDiscovery.mtpDrafters[$0.id] != nil
                        || ChatModelCheck.mayBeChatModel(library: $0.libraryName, pipeline: $0.pipelineTag)
                }
                results = fetched
                fetchSizes(for: fetched, generation: generation)
            } catch {
                guard generation == searchGeneration else { return }
                searchError = error.localizedDescription
            }
        }
    }

    /// Kaggle's models matching `q`, as rows: each MLX variation one row
    /// (Kaggle.mlxResults), its size and license from the search itself.
    private func searchKaggle(_ q: String, generation: Int) {
        let sort = kaggleSort
        Task {
            defer { if generation == searchGeneration { isSearching = false } }
            do {
                guard let url = Kaggle.searchURL(q, sort: sort) else { return }
                KaggleToken.refresh()
                var request = URLRequest(url: url, timeoutInterval: 30)
                KaggleToken.authorize(&request)
                let (data, response) = try await URLSession.shared.data(for: request)
                // Another search started meanwhile: not this one's to show.
                guard generation == searchGeneration else { return }
                let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                guard (200..<300).contains(status) else {
                    searchError = String(format: NSLocalizedString("Kaggle answered HTTP %d to the search.", comment: ""), status)
                    return
                }
                var seen = Set<String>()
                let found = Kaggle.mlxResults(try JSONDecoder().decode(Kaggle.ModelPage.self, from: data))
                    .filter { seen.insert($0.handle.folderID).inserted }
                kaggleByID = Dictionary(found.map { ($0.handle.folderID, $0) }, uniquingKeysWith: { first, _ in first })
                for result in found { if let bytes = result.bytes { sizesByID[result.handle.folderID] = bytes } }
                results = found.map { HFModelSummary(modelId: $0.handle.folderID, downloads: nil, likes: nil, lastModified: nil) }
            } catch {
                guard generation == searchGeneration else { return }
                searchError = error.localizedDescription
            }
        }
    }

    /// Fetches each shown result's download size from HF's per-model
    /// detail endpoint -- not available in bulk on the search/list endpoint
    /// itself (its `expand[]` allowlist doesn't include usedStorage,
    /// confirmed live: the API rejects it as an invalid option). The
    /// current files' total (?blobs=true), not usedStorage: that counts
    /// every stored revision (a re-uploaded 3.5 GB model showed 10 GB). Races
    /// every result's fetch concurrently and lets each one update
    /// sizesByID independently as it lands, rather than waiting for all
    /// ~30 to finish before showing any -- this is a one-time burst per
    /// search, not sustained load, so no throttling.
    private func fetchSizes(for models: [HFModelSummary], generation: Int) {
        for model in models {
            Task {
                guard let url = URL(string: "https://huggingface.co/api/models/\(model.id)?blobs=true") else { return }
                guard let (data, _) = try? await URLSession.shared.data(from: url),
                      let info = HubModelInfo.parse(data), generation == searchGeneration else { return }
                infoByID[model.id] = info
                if let size = HubModelInfo.filesSize(data) ?? info.sizeBytes { sizesByID[model.id] = size }
            }
        }
    }

    /// `root`: the models folder to download into, fixed by the caller;
    /// nil: the one set when the file list arrives.
    func download(_ model: HFModelSummary, root: String? = nil, completion: @escaping () -> Void) {
        guard downloadingID == nil else { return }
        // An image, music or voice model goes through its own manager
        // (MediaModels), never into the chat models' path.
        guard MediaModels.entry(repo: model.id) == nil else { return }
        HFToken.refresh()
        KaggleToken.refresh()
        let kaggleRow = kaggleByID[model.id]?.handle
        // A gated model's files answer 401 without a token (seen live: the
        // listing is open, the files aren't) -- unless it comes from Kaggle.
        let gatedMessage = String(format: NSLocalizedString(
            "%@ is gated: accept its license on huggingface.co/%@, then add a Hugging Face token in Settings → Models.",
            comment: "gated model, no token"), model.id, model.id)
        let gatedWithoutToken: Bool
        if kaggleRow == nil, case .gated = infoByID[model.id]?.access, HFToken.value == nil { gatedWithoutToken = true } else { gatedWithoutToken = false }
        if gatedWithoutToken, Kaggle.Mirror.handle(forHubRepo: model.id) == nil {
            downloadError = gatedMessage
            return
        }
        downloadGeneration += 1
        let generation = downloadGeneration
        downloadingID = model.id
        currentModelID = model.id
        // Set once the folder is made: a cancel before that has none.
        currentDestRoot = nil
        isPaused = false
        downloadProgress = 0
        // The last download's size isn't this one's (the popover shows it).
        totalBytesExpected = 0
        downloadError = nil
        downloadStatusText = NSLocalizedString("Fetching file list…", comment: "")
        onAllDone = completion

        Task {
            do {
                // A Kaggle row, or our Kaggle mirror of this repo when
                // Settings or the network says so (adr/0032).
                let kaggle: Kaggle.Handle?
                if let kaggleRow { kaggle = kaggleRow } else { kaggle = await ModelSource.kaggleCopy(of: model.id) }
                guard generation == downloadGeneration else { return }
                currentKaggle = nil
                var entries: [HFTreeEntry] = []
                // The commit main is at now: the listing and every file come
                // from it, so a repo updated during the download can't mix
                // two versions. Unknown (an older Hub API, a hiccup): main,
                // and big files in one piece (no ranges to mix). A Kaggle
                // version never changes: ranges are safe.
                var commit: String?
                if let kaggle {
                    let listing: KaggleFetch.Listing
                    do { listing = try await KaggleFetch.listing(kaggle) } catch {
                        guard generation == downloadGeneration else { return }
                        downloadError = error.localizedDescription
                        downloadingID = nil
                        downloadEnded.send((model.id, downloadError))
                        return
                    }
                    guard generation == downloadGeneration else { return }
                    currentKaggle = (kaggle, listing.version)
                    commit = "kaggle-v\(listing.version)"
                    entries = listing.files.map {
                        HFTreeEntry(type: "file", path: $0.name, size: $0.size.map { Int($0) }, oid: "kaggle-v\(listing.version)", lfs: nil)
                    }
                } else {
                    if gatedWithoutToken {
                        downloadError = gatedMessage
                        downloadingID = nil
                        downloadEnded.send((model.id, downloadError))
                        return
                    }
                    commit = await Self.repoCommit(model.id)
                    guard generation == downloadGeneration else { return }
                }
                currentRevision = commit ?? "main"
                // Every file, subfolders included, over all pages (the
                // listing is paginated by a Link header).
                var next: URL? = kaggle != nil ? nil : URL(string: "https://huggingface.co/api/models/\(model.id)/tree/\(currentRevision)?recursive=true")
                var pages = 0
                while let url = next, pages < 100 {
                    pages += 1
                    var treeRequest = URLRequest(url: url)
                    HFToken.authorize(&treeRequest)
                    let (data, response) = try await URLSession.shared.data(for: treeRequest)
                    guard generation == downloadGeneration else { return }   // cancelled meanwhile
                    let http = response as? HTTPURLResponse
                    if let status = http?.statusCode, !(200..<300).contains(status) {
                        let reachable = await ModelSource.hubReachable()
                        guard generation == downloadGeneration else { return }
                        downloadError = reachable ? Self.accessMessage(status: status, repo: model.id)
                            : ModelSource.Unreachable(repo: model.id).localizedDescription
                        downloadingID = nil
                        downloadEnded.send((model.id, downloadError))
                        return
                    }
                    entries += try JSONDecoder().decode([HFTreeEntry].self, from: data).filter { $0.type == "file" }
                    next = Self.nextPage(http?.value(forHTTPHeaderField: "Link"))
                }
                guard !entries.isEmpty else {
                    downloadError = "No files found in \(model.id)"
                    downloadingID = nil
                    downloadEnded.send((model.id, downloadError))
                    return
                }
                // No config.json at the top: an image generator or another
                // model mlx-lm can't load -- nothing to download.
                guard ChatModelCheck.hasTopConfig(entries.map(\.path)) else {
                    downloadError = String(format: NSLocalizedString(
                        "%@ isn't a chat model LLMTray can run (it has no config.json). Image, music and voice models come from LLMTray's own list in Settings.",
                        comment: "download refused: repo id"), model.id)
                    downloadingID = nil
                    downloadEnded.send((model.id, downloadError))
                    return
                }

                let modelsRoot = root ?? ModelDiscovery.currentModelsRoot()
                let destRoot = URL(fileURLWithPath: modelsRoot).appendingPathComponent(model.id)
                try FileManager.default.createDirectory(at: destRoot, withIntermediateDirectories: true)
                // Any marker from a previous, incomplete attempt at this
                // repo must not survive into this one -- it would make an
                // interrupted re-download look "Downloaded" again the
                // instant config.json (or whichever file) lands.
                try? FileManager.default.removeItem(at: destRoot.appendingPathComponent(Self.completionMarkerName))
                currentDestRoot = destRoot

                let manifestURL = destRoot.appendingPathComponent(Self.manifestName)
                let manifest = (try? JSONDecoder().decode([String: String].self, from: Data(contentsOf: manifestURL))) ?? [:]
                files.removeAll()
                tasksByPath.removeAll()
                pathByTaskID.removeAll()
                downloadFailed = false
                totalBytesExpected = entries.reduce(0) { $0 + Int64($1.size ?? 0) }
                rate.reset()
                // Paused while the list came: it still says so.
                if !isPaused {
                    downloadStatusText = currentKaggle != nil
                        ? String(format: NSLocalizedString("Downloading %lld files from Kaggle…", comment: ""), entries.count)
                        : String(format: NSLocalizedString("Downloading %lld files…", comment: ""), entries.count)
                }

                // Big files still to fetch share the connections (one
                // already on disk from an interrupted attempt doesn't).
                let bigFiles = entries.filter { entry in
                    let size = Int64(entry.size ?? 0)
                    let onDisk = (try? FileManager.default.attributesOfItem(
                        atPath: destRoot.appendingPathComponent(entry.path).path)[.size] as? NSNumber)?.int64Value
                    let done = size > 0 && onDisk == size && entry.revision != nil && manifest[entry.path] == entry.revision
                    return !done && DownloadParts.ranges(size: size) != nil
                }.count
                let connections = DownloadParts.connections(bigFiles: bigFiles)
                maxActiveFetchers = max(1, 16 / connections)
                activeFetchers.removeAll()
                waitingFetchers.removeAll()

                for entry in entries {
                    let destination = destRoot.appendingPathComponent(entry.path)
                    let expected = Int64(entry.size ?? 0)
                    var file = FileDownload(path: entry.path, destination: destination, expectedBytes: expected, revision: entry.revision)
                    // Picked up, not restarted: a file already there at its
                    // expected size and the same Hub revision (a download
                    // interrupted by quitting).
                    let onDisk = (try? FileManager.default.attributesOfItem(atPath: destination.path)[.size] as? NSNumber)?.int64Value
                    if expected > 0, onDisk == expected, let revision = entry.revision, manifest[entry.path] == revision {
                        file.isDone = true
                        file.preexisting = true
                        file.writtenBytes = expected
                    }
                    // A previous attempt's half-written big file: started over.
                    Self.removePartials(of: destination)
                    if !file.isDone, commit != nil, let ranges = DownloadParts.ranges(size: expected),
                       let url = fileURL(entry.path) {
                        // Its own name per attempt: an earlier attempt's
                        // fetcher, still winding down, never touches it.
                        let partial = destination.appendingPathExtension(UUID().uuidString + ".llmtray-partial")
                        file.fetcher = makeFetcher(path: entry.path, url: url, partial: partial, size: expected,
                                                   ranges: ranges, connections: connections,
                                                   generation: generation)
                    }
                    files[entry.path] = file
                    if !file.isDone { startTask(forPath: entry.path) }
                }
                if files.values.allSatisfy(\.isDone) { finishIfComplete() }
            } catch {
                // A cancelled download's late failure: another may have
                // started since, and is not this one to end.
                guard generation == downloadGeneration else { return }
                let reachable = currentKaggle != nil ? true : await ModelSource.hubReachable()
                guard generation == downloadGeneration else { return }
                downloadError = reachable ? error.localizedDescription : ModelSource.Unreachable(repo: model.id).localizedDescription
                downloadingID = nil
                downloadEnded.send((model.id, downloadError))
            }
        }
    }

    /// Pauses every in-flight file -- URLSession hands back resume data
    /// (an opaque blob encoding what's already been written plus range/etag
    /// info) via the completion handler on cancel(byProducingResumeData:),
    /// which resumeDownload() later hands to downloadTask(withResumeData:)
    /// to pick up roughly where it left off instead of restarting.
    func pauseDownload() {
        guard downloadingID != nil, !isPaused else { return }
        isPaused = true
        downloadStatusText = NSLocalizedString("Paused", comment: "")
        downloadSpeedBytesPerSec = 0
        downloadETASeconds = nil
        let generation = downloadGeneration
        // A fetcher still waiting for its turn has nothing to pause.
        for file in files.values where file.fetcherStarted { file.fetcher?.pause() }
        for (path, task) in tasksByPath {
            task.cancel(byProducingResumeData: { [weak self] data in
                Task { @MainActor [weak self] in
                    // Late, after a cancel: not for whatever downloads now.
                    guard let self, self.downloadGeneration == generation else { return }
                    self.files[path]?.resumeData = data
                }
            })
        }
        tasksByPath.removeAll()
    }

    func resumeDownload() {
        guard downloadingID != nil, isPaused else { return }
        isPaused = false
        downloadStatusText = NSLocalizedString("Downloading…", comment: "")
        // Reset the speed sample so the paused interval itself isn't
        // counted as zero-throughput time in the next rate calculation.
        rate.reset()
        for path in files.keys where files[path]?.isDone == false {
            startTask(forPath: path)
        }
    }

    /// Abandons the download entirely -- cancels whatever's in flight
    /// (without bothering to collect resume data, since it's being thrown
    /// away), removes its files from the models folder (paused or not: half
    /// a model with a config.json passed for one), and clears
    /// state so the row goes back to a plain "Download" button.
    func cancelDownload() {
        let root = downloadingID != nil ? currentDestRoot : nil
        // In place: what this attempt saved, and what it found there from
        // an earlier one (its size and Hub revision in the manifest).
        let inPlace = files.values.filter(\.isDone).map(\.path)
        let partials = files.values.compactMap { $0.fetcher?.partial }
        stopDownload()
        for url in partials { try? FileManager.default.removeItem(at: url) }
        guard let root else { return }
        ModelFolder.removeUnfinishedDownload(atPath: root.path, files: inPlace)
        // No object: that would read as this repo finished (ChatPresentation).
        NotificationCenter.default.post(name: .modelsDidChange, object: nil)
    }

    /// Ends the download, leaving its files where they are.
    private func stopDownload() {
        downloadGeneration += 1
        for task in tasksByPath.values {
            task.cancel()
        }
        for file in files.values { file.fetcher?.cancel() }
        activeFetchers.removeAll()
        waitingFetchers.removeAll()
        tasksByPath.removeAll()
        pathByTaskID.removeAll()
        files.removeAll()
        downloadingID = nil
        isPaused = false
        downloadError = nil
        downloadSpeedBytesPerSec = 0
        downloadETASeconds = nil
        onAllDone = nil
    }

    /// The commit `main` is at now, or nil.
    static func repoCommit(_ repo: String) async -> String? {
        guard let url = URL(string: "https://huggingface.co/api/models/\(repo)/revision/main") else { return nil }
        var request = URLRequest(url: url, timeoutInterval: 20)
        HFToken.authorize(&request)
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        return obj["sha"] as? String
    }

    nonisolated static func resolveURL(repo: String, path: String, revision: String = "main") -> URL? {
        let encodedPath = path
            .split(separator: "/")
            .map { $0.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? String($0) }
            .joined(separator: "/")
        return URL(string: "https://huggingface.co/\(repo)/resolve/\(revision)/\(encodedPath)")
    }

    /// Where this download's file `path` comes from: Kaggle's version, or
    /// the Hub's commit.
    private func fileURL(_ path: String) -> URL? {
        if let kaggle = currentKaggle { return Kaggle.fileURL(kaggle.handle, version: kaggle.version, path: path) }
        return Self.resolveURL(repo: currentModelID, path: path, revision: currentRevision)
    }

    /// Why the source refused this download's files, in words.
    private func refusal(status: Int) -> String {
        if let kaggle = currentKaggle { return KaggleFetch.accessMessage(status: status, message: nil, handle: kaggle.handle) }
        return Self.accessMessage(status: status, repo: currentModelID)
    }

    /// The token for the API host this download talks to (none to the
    /// storage it redirects to).
    private var fetcherAuthorization: (host: String, header: String)? {
        if currentKaggle != nil { return KaggleToken.value.map { (host: Kaggle.host, header: KaggleToken.header($0)) } }
        return HFToken.value.map { (host: "huggingface.co", header: "Bearer \($0)") }
    }

    /// A big file's fetcher: its progress counts in, its end puts the file
    /// in place (or ends the download).
    private func makeFetcher(path: String, url: URL, partial: URL, size: Int64, ranges: [ClosedRange<Int64>],
                             connections: Int, generation: Int) -> PartFetcher {
        let fetcher = PartFetcher(url: url, authorization: fetcherAuthorization, partial: partial, size: size, ranges: ranges,
                                  connections: connections)
        fetcher.onProgress = { [weak self] written in
            MainActor.assumeIsolated {
                guard let self, self.downloadGeneration == generation, self.files[path] != nil else { return }
                self.files[path]?.writtenBytes = written
                self.publishProgress()
            }
        }
        fetcher.onFinish = { [weak self] outcome in
            MainActor.assumeIsolated {
                guard let self, self.downloadGeneration == generation, !self.downloadFailed,
                      let file = self.files[path] else { return }
                self.fetcherEnded(path)
                switch outcome {
                case .rangeIgnored:
                    // In one piece, as before this path existed.
                    self.files[path]?.fetcher = nil
                    self.files[path]?.writtenBytes = 0
                    try? FileManager.default.removeItem(at: partial)
                    return self.startTask(forPath: path)
                case .refused(let status):
                    return self.failDownload(self.refusal(status: status))
                case .failed(let error):
                    return self.failDownload("\(file.destination.lastPathComponent): \(error)")
                case .done:
                    break
                }
                // Every range's bytes are in (the fetcher counts them).
                let fm = FileManager.default
                do {
                    try? fm.removeItem(at: file.destination)
                    try fm.moveItem(at: partial, to: file.destination)
                } catch {
                    return self.failDownload("Failed to save \(file.destination.lastPathComponent): \(error.localizedDescription)")
                }
                self.files[path]?.isDone = true
                self.files[path]?.writtenBytes = file.expectedBytes
                self.recordRevision(path)
                self.finishIfComplete()
            }
        }
        return fetcher
    }

    /// Removes a file's half-written big-file attempts (<file>.<id>.llmtray-partial).
    nonisolated static func removePartials(of destination: URL) {
        let dir = destination.deletingLastPathComponent()
        let prefix = destination.lastPathComponent + "."
        for name in (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
        where name.hasPrefix(prefix) && name.hasSuffix(".llmtray-partial") {
            try? FileManager.default.removeItem(at: dir.appendingPathComponent(name))
        }
    }

    /// A big file's fetcher is through: the next waiting one starts (not
    /// while paused: resume starts it).
    private func fetcherEnded(_ path: String) {
        activeFetchers.remove(path)
        guard !isPaused, !waitingFetchers.isEmpty else { return }
        startTask(forPath: waitingFetchers.removeFirst())
    }

    private func startTask(forPath path: String) {
        // Paused: resumeDownload() starts every unfinished file.
        guard !isPaused, let file = files[path] else { return }
        if let fetcher = file.fetcher {
            if file.fetcherStarted {
                fetcher.resume()
            } else if activeFetchers.count < maxActiveFetchers {
                activeFetchers.insert(path)
                fetcher.start()
                files[path]?.fetcherStarted = true
            } else if !waitingFetchers.contains(path) {
                waitingFetchers.append(path)
            }
            return
        }
        let task: URLSessionDownloadTask
        if let resumeData = file.resumeData {
            task = session.downloadTask(withResumeData: resumeData)
        } else {
            guard let url = fileURL(path) else { return }
            var request = URLRequest(url: url)
            HFToken.authorize(&request)
            KaggleToken.authorize(&request)
            task = session.downloadTask(with: request)
        }
        files[path]?.resumeData = nil
        tasksByPath[path] = task
        pathByTaskID[task.taskIdentifier] = path
        task.resume()
    }

    /// nonisolated (not just called from a nonisolated context) because it
    /// reads the nonisolated(unsafe) byte counters directly and is invoked
    /// synchronously from didWriteData -- routing through the MainActor
    /// first would need an extra hop for a value that's stale the instant
    /// it's read anyway.
    private nonisolated func publishProgress() {
        let sum = files.values.reduce(Int64(0)) { $0 + $1.writtenBytes }
        let total = totalBytesExpected
        let progress = total > 0 ? min(1.0, Double(sum) / Double(total)) : 0
        Task { @MainActor in
            self.downloadProgress = progress
        }

        // A 10 s average, shown once a second: chunk sizes vary a lot, and
        // a per-chunk (or half-second) rate jumps too much to read.
        guard let (speed, eta) = rate.add(bytes: sum, total: total, at: ProcessInfo.processInfo.systemUptime) else { return }
        Task { @MainActor in
            self.downloadSpeedBytesPerSec = speed
            self.downloadETASeconds = eta
        }
    }

    nonisolated func urlSession(
        _ session: URLSession, downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64, totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64
    ) {
        guard let path = pathByTaskID[downloadTask.taskIdentifier] else { return }
        files[path]?.writtenBytes = totalBytesWritten
        publishProgress()
    }

    nonisolated func urlSession(
        _ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL
    ) {
        guard !downloadFailed, let path = pathByTaskID[downloadTask.taskIdentifier],
              let file = files[path] else { return }
        let dest = file.destination
        let fm = FileManager.default
        // An error page (401 gated, 404) must not be saved as the file, and
        // what this attempt already saved must not pass for a model (a
        // folder with a config.json is one to ModelDiscovery).
        if let http = downloadTask.response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            let status = http.statusCode
            // The file CDN (not huggingface.co) refusing a resumed download:
            // its signed link expired during a pause. Once, from scratch.
            // Or busy (429) / a server hiccup (5xx) anywhere: also once.
            if let host = http.url?.host, host != "huggingface.co" && host != Kaggle.host || status == 429 || status >= 500,
               !file.restarted {
                files[path]?.restarted = true
                files[path]?.resumeData = nil
                files[path]?.writtenBytes = 0
                MainActor.assumeIsolated { self.startTask(forPath: path) }
                return
            }
            MainActor.assumeIsolated { self.failDownload(self.refusal(status: status)) }
            return
        }
        // `let`, not `var` -- assigned exactly once on every path below, so
        // it's an immutable value by the time the Task below captures it.
        // Strict concurrency checking flags a genuinely mutable var here as
        // an unchecked data race even though this control flow never
        // actually mutates it after the fact.
        let saveError: String?
        do {
            try fm.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? fm.removeItem(at: dest)
            try fm.moveItem(at: location, to: dest)
            // No checksum available from the tree listing without another
            // API round trip per file, but the expected size is already in
            // hand -- cheap enough to catch a truncated/corrupt save (e.g.
            // a resumed download that didn't actually splice back together
            // right) instead of silently marking it done.
            let actualSize = (try? fm.attributesOfItem(atPath: dest.path)[.size] as? NSNumber)?.int64Value ?? -1
            if file.expectedBytes > 0 && actualSize != file.expectedBytes {
                saveError = "\(dest.lastPathComponent): expected \(file.expectedBytes) bytes, got \(actualSize)"
            } else {
                files[path]?.isDone = true
                saveError = nil
                MainActor.assumeIsolated { self.recordRevision(path) }
            }
        } catch {
            saveError = "Failed to save \(dest.lastPathComponent): \(error.localizedDescription)"
        }
        if let saveError {
            MainActor.assumeIsolated { self.failDownload(saveError) }
            return
        }
        Task { @MainActor in self.finishIfComplete() }
    }

    /// Notes a finished file's Hub revision in the folder's manifest.
    private func recordRevision(_ path: String) {
        guard let root = currentDestRoot, let revision = files[path]?.revision else { return }
        let url = root.appendingPathComponent(Self.manifestName)
        var manifest = (try? JSONDecoder().decode([String: String].self, from: Data(contentsOf: url))) ?? [:]
        manifest[path] = revision
        if let data = try? JSONEncoder().encode(manifest) { try? data.write(to: url, options: .atomic) }
    }

    /// Every file in place: the marker, and the download is over.
    private func finishIfComplete() {
        guard !downloadFailed, !files.isEmpty, files.values.allSatisfy(\.isDone), downloadingID != nil else { return }
        let marked = currentDestRoot.map {
            FileManager.default.createFile(atPath: $0.appendingPathComponent(Self.completionMarkerName).path, contents: nil)
        } ?? true
        downloadingID = nil
        // Unmarked, a relaunch won't count it as downloaded (DownloadQueue
        // says so too): a failure here as well, and no drafter for it.
        let unmarked = marked ? nil : NSLocalizedString("The model downloaded, but its folder couldn't be marked complete.", comment: "")
        downloadEnded.send((currentModelID, unmarked))
        if let unmarked {
            downloadError = unmarked
            downloadStatusText = ""
        } else {
            if let destRoot = currentDestRoot { onModelDownloaded?(destRoot.path) }
            UsageTelemetry.shared.record(.modelDownload)   // a count: not which model
            downloadStatusText = NSLocalizedString("Done", comment: "")
        }
        downloadSpeedBytesPerSec = 0
        downloadETASeconds = nil
        onAllDone?()
        onAllDone = nil
    }

    /// The rel="next" URL of a Link header.
    nonisolated static func nextPage(_ link: String?) -> URL? {
        guard let link else { return nil }
        for part in link.split(separator: ",") where part.contains("rel=\"next\"") {
            if let open = part.firstIndex(of: "<"), let close = part.firstIndex(of: ">"), open < close {
                return URL(string: String(part[part.index(after: open)..<close]))
            }
        }
        return nil
    }

    /// Why Hugging Face refused a repo's files, in words.
    nonisolated static func accessMessage(status: Int, repo: String) -> String {
        switch status {
        case 401, 403:
            return String(format: NSLocalizedString(
                "Hugging Face refused %@ (HTTP %d): it's gated or private, or doesn't exist. If it's gated, accept its license on huggingface.co/%@ and check the token in Settings → Models.",
                comment: "gated download refused"), repo, status, repo)
        case 404:
            return String(format: NSLocalizedString("%@ wasn't found on Hugging Face.", comment: ""), repo)
        default:
            return String(format: NSLocalizedString("Hugging Face answered HTTP %d for %@.", comment: ""), status, repo)
        }
    }

    /// The token is for huggingface.co: a redirect to its file CDN (signed
    /// URLs) must not carry it.
    nonisolated func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void
    ) {
        // URLSession drops Authorization on every redirect -- also to
        // huggingface.co's own /api/resolve-cache/ that small files of a
        // gated repo go through (401 without it): put back there, never
        // anywhere else.
        var request = request
        if request.url?.host == "huggingface.co", request.url?.scheme == "https" {
            // On the main queue (the session's delegate queue).
            MainActor.assumeIsolated { HFToken.authorize(&request) }
        } else if request.url?.host == Kaggle.host, request.url?.scheme == "https" {
            MainActor.assumeIsolated { KaggleToken.authorize(&request) }
        } else {
            request.setValue(nil, forHTTPHeaderField: "Authorization")
        }
        completionHandler(request)
    }

    nonisolated func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let error, (error as NSError).code != NSURLErrorCancelled, !downloadFailed,
              let path = pathByTaskID[task.taskIdentifier], let file = files[path] else { return }
        // A dropped connection: once more, from where it stopped.
        if !file.restarted, let resume = (error as NSError).userInfo[NSURLSessionDownloadTaskResumeData] as? Data {
            files[path]?.restarted = true
            files[path]?.resumeData = resume
            MainActor.assumeIsolated { self.startTask(forPath: path) }
            return
        }
        // Otherwise the download is over, not stuck below 100% for good.
        MainActor.assumeIsolated { self.failDownload(error.localizedDescription) }
    }

    /// Ends the whole download with `message`; what this attempt saved is
    /// removed (a folder with a config.json would pass for a model).
    private func failDownload(_ message: String) {
        downloadFailed = true
        let written = files.values.filter { $0.isDone && !$0.preexisting }.map(\.destination)
            + files.values.compactMap { $0.fetcher?.partial }
        let root = currentDestRoot
        stopDownload()   // clears downloadError: set after
        for url in written { try? FileManager.default.removeItem(at: url) }
        if let root, (try? FileManager.default.contentsOfDirectory(atPath: root.path))?.isEmpty == true {
            try? FileManager.default.removeItem(at: root)
        }
        downloadError = message
        downloadEnded.send((currentModelID, message))
        // The picker drops the unfinished folder.
        NotificationCenter.default.post(name: .modelsDidChange, object: nil)
    }
}

extension HFModelBrowser {
    /// "12 MB/s · 4m 10s left", "Paused", or the status text: the
    /// running download's line, in the browser and the menu bar.
    var downloadStatusLine: String {
        guard !isPaused else { return NSLocalizedString("Paused", comment: "") }
        guard downloadSpeedBytesPerSec > 0 else { return downloadStatusText }
        let speed = Self.byteFormatter.string(fromByteCount: Int64(downloadSpeedBytesPerSec)) + "/s"
        guard let eta = downloadETASeconds else { return speed }
        return String(format: NSLocalizedString("%@ · %@ left", comment: "download speed, time left"), speed, Self.formatETA(eta))
    }

    private static let byteFormatter: ByteCountFormatter = {
        let f = ByteCountFormatter()
        f.countStyle = .binary
        return f
    }()

    private static func formatETA(_ seconds: Double) -> String {
        let s = Int(seconds.rounded())
        if s < 60 { return "\(s)s" }
        let m = s / 60
        if m < 60 { return "\(m)m \(s % 60)s" }
        let h = m / 60
        return "\(h)h \(m % 60)m"
    }

    /// The running download's size, once its file list is in.
    var downloadTotalBytes: Int64? { totalBytesExpected > 0 ? totalBytesExpected : nil }
}
